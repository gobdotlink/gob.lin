import Foundation

/// A meeting as a `.goblinmeeting` file, which someone else with gob.lin opens to have it in their own Library.
///
/// It holds the transcript and notes as the person sharing reads them, names and spelling fixes applied, and nothing else
/// from the meeting's folder: no audio, screens, typed notes, marks or voiceprints. Nobody in it is "You", which on the
/// other Mac would be the person opening it. A file can come from anyone, so everything in one is checked on the way in.
struct SharedMeeting: Codable {
    static let format = "gob.lin meeting"
    /// Raise it for a file an older gob.lin would misread. A key it can do without needs no new version.
    static let version = 1
    /// A day of talking is a few megabytes.
    static let maximumBytes = 8 * 1_048_576
    static let longest: TimeInterval = 7 * 86_400

    struct Turn: Codable {
        /// "Speaker 2"; `names` has who that is.
        var speaker: String
        var start: Double
        var end: Double
        var spoken: Double?
        var text: String
    }

    struct Header: Decodable {
        var format: String
        var version: Int
    }

    var format = SharedMeeting.format
    var version = SharedMeeting.version
    var title: String
    var kind: MeetingKind
    var source: String
    var startedAt: Date
    var endedAt: Date
    var language: String?
    var participants: [String]
    var names: [String: String]
    var turns: [Turn]
    var notes: MeetingNotes?
    /// The transcript was made again after the notes were written, so what they say of it may be out of date.
    var notesAreStale: Bool?

    /// What a voice is called in a file, and what the app calls one without a name: "Speaker 2".
    static func isLabel(_ text: String) -> Bool {
        guard text.hasPrefix("Speaker "), let number = Int(text.dropFirst(8)), (1...99_999).contains(number) else { return false }
        return text == "Speaker \(number)"
    }

    // MARK: Making one

    /// `notesNames` is label → name as the notes read it, and `me` the name of the person sharing.
    init(detail: MeetingDetail, language: String?, notes: MeetingNotes?, notesNames: [String: String], notesAreStale: Bool, me: String) throws {
        guard !detail.turns.isEmpty else { throw MeetingShareError.noTranscript }
        let you = MeetingPostProcessor.microphoneLabel
        func shown(_ name: String) -> String { name == you ? me : name }
        // Each voice gets a label of its own, so the names travel as names and can be changed over there, also when two
        // voices have the same one. A voice without a name keeps its number.
        let numbered = Set(detail.turns.map(\.speaker).filter(Self.isLabel))
        var labels: [String: String] = [:], number = 0
        func label(_ voice: String, shown name: String) -> String {
            if let label = labels[voice] { return label }
            var label = name
            if !Self.isLabel(name) || voice.hasPrefix(Self.staleVoice) {
                repeat { number += 1; label = "Speaker \(number)" } while numbered.contains(label)
            }
            labels[voice] = label
            return label
        }
        func name(_ label: String, _ name: String, in names: inout [String: String]) {
            if name != you, !Self.isLabel(name) { names[label] = name }
        }

        let summary = detail.summary
        title = summary.title
        kind = summary.kind
        source = summary.source
        startedAt = summary.startedAt
        endedAt = summary.startedAt.addingTimeInterval(summary.duration)
        self.language = language
        participants = detail.participants.all.map { $0.caseInsensitiveCompare(detail.participants.me ?? "") == .orderedSame ? me : $0 }
        var names: [String: String] = [:]
        turns = detail.turns.map { turn in
            // A paragraph that joins two voices given one name says neither: it goes to the first of them.
            let voice = turn.label ?? detail.speakerNames.filter { $0.value == turn.speaker }.keys.min() ?? turn.speaker
            let label = label(voice, shown: turn.speaker)
            name(label, shown(turn.speaker), in: &names)
            return Turn(speaker: label, start: turn.start, end: turn.end, spoken: turn.spoken, text: turn.text)
        }
        if var notes = notes.map(Self.portable) {
            // Processing again may have numbered the voices anew, so stale notes keep theirs apart, with the names they had.
            var then: [String: String] = [:]
            notes.speakers = notes.speakers.sorted { $0.key < $1.key }.reduce(into: [:]) { speakers, speaker in
                let written = notesNames[speaker.value] ?? speaker.value
                let label = label((notesAreStale ? Self.staleVoice : "") + speaker.value, shown: written)
                if notesAreStale { then[label] = shown(written) } else { name(label, shown(written), in: &names) }
                speakers[speaker.key] = label
            }
            for index in notes.actionItems.indices {
                if notes.actionItems[index].owner?.caseInsensitiveCompare(you) == .orderedSame { notes.actionItems[index].owner = me }
            }
            if notesAreStale { notes.written.names = then }
            self.notes = notes
            self.notesAreStale = notesAreStale
        }
        self.names = names
    }

    private static let staleVoice = "stale "

    /// Notes without what is only the business of the person who has them: their fixes, which the text already has, their
    /// marks and screens, what they asked for, and a template of their own, which can quote another meeting. A template
    /// steers the next rewrite, so only this gob.lin's own instructions are ever in one.
    private static func portable(_ notes: MeetingNotes) -> MeetingNotes {
        var notes = notes
        (notes.fixes, notes.marks, notes.screens) = ([], [], nil)
        for index in notes.sections.indices { notes.sections[index].screens = nil }
        (notes.written.ask, notes.written.names, notes.written.transcriptHash) = (nil, nil, "")
        let template = notes.written.template
        notes.written.template = NotesTemplate.builtIns.first { template.builtIn && $0.id == template.id }
            ?? NotesTemplate(id: "shared", name: "Custom", instructions: NotesTemplate.auto.instructions)
        return notes
    }

    func data() throws -> Data { try JSONEncoder.pretty.encode(self) }

    // MARK: Opening one

    init(reading data: Data) throws {
        guard data.count <= Self.maximumBytes, let header = try? JSONDecoder.meeting.decode(Header.self, from: data),
              header.format == Self.format else { throw SharedMeetingError.unreadable }
        guard header.version <= Self.version else { throw SharedMeetingError.newer }
        guard header.version == Self.version, let read = try? JSONDecoder.meeting.decode(SharedMeeting.self, from: data),
              read.isSound else { throw SharedMeetingError.unreadable }
        self = read
        title = Self.line(title, longest: 300)
        source = Self.line(source, longest: 80)
        participants = participants.prefix(500).compactMap(Self.someone)
        names = Self.names(names)
        turns = turns.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }.map { _, turn in
            var turn = turn
            turn.spoken = turn.spoken.map { min(max(0, $0), turn.end - turn.start) }
            return turn
        }
        endedAt = max(endedAt, startedAt.addingTimeInterval(turns.map(\.end).max() ?? 0))
        notes = notes.map(Self.checked)
    }

    /// Whether the voices, times and dates are ones a meeting can have.
    private var isSound: Bool {
        let years = Date(timeIntervalSince1970: 0)...Date(timeIntervalSince1970: 4_102_444_800)
        return years.contains(startedAt) && (0...Self.longest).contains(endedAt.timeIntervalSince(startedAt)) && !turns.isEmpty
            && turns.allSatisfy { Self.isLabel($0.speaker) && $0.start >= 0 && $0.end >= $0.start && $0.end <= Self.longest }
            && (notes?.speakers.values.allSatisfy(Self.isLabel) ?? true)
    }

    private static func checked(_ shared: MeetingNotes) -> MeetingNotes {
        var notes = portable(shared)
        // These can be numbers too: the ones voices had when the notes were written.
        notes.written.names = shared.written.names?.filter { isLabel($0.key) }.compactMapValues(someone)
        notes.written.model = notes.written.model.map { line($0, longest: 80) }
        // A time no meeting has can't be shown, or even turned into minutes.
        func time(_ at: Double?) -> Double? { at.flatMap { (0...longest).contains($0) ? $0 : nil } }
        for index in notes.decisions.indices { notes.decisions[index].at = time(notes.decisions[index].at) }
        for index in notes.actionItems.indices {
            notes.actionItems[index].at = time(notes.actionItems[index].at)
            notes.actionItems[index].owner = notes.actionItems[index].owner.flatMap(someone)
        }
        for section in notes.sections.indices {
            for item in notes.sections[section].items.indices { notes.sections[section].items[item].at = time(notes.sections[section].items[item].at) }
        }
        return notes
    }

    private static func names(_ names: [String: String]) -> [String: String] {
        names.reduce(into: [:]) { if isLabel($1.key), let name = someone($1.value), !MeetingTimeline.isUnnamed(name) { $0[$1.key] = name } }
    }

    /// A name on one line; nil for none, and for "You", who is the person opening the file.
    private static func someone(_ name: String) -> String? {
        let name = line(name, longest: 120)
        return name.isEmpty || name.caseInsensitiveCompare(MeetingPostProcessor.microphoneLabel) == .orderedSame ? nil : name
    }

    private static func line(_ text: String, longest: Int) -> String {
        String(text.components(separatedBy: .newlines.union(.controlCharacters)).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces).prefix(longest))
    }

    /// Writes the files of a finished meeting that was recorded somewhere else.
    func write(to directory: URL, hash: String) throws {
        func save(_ value: some Encodable, _ file: String) throws {
            try JSONEncoder.pretty.encode(value).write(to: directory.appendingPathComponent(file), options: .atomic)
        }
        var session = MeetingSessionInfo(title: title, source: source, target: "", startedAt: startedAt)
        (session.kind, session.endedAt, session.language) = (kind, endedAt, language)
        try save(session, MeetingStorage.sessionFile)
        if !participants.isEmpty { try save(MeetingParticipants(all: participants, me: nil), MeetingStorage.participantsFile) }
        var metadata = MeetingMetadata()
        (metadata.title, metadata.audioDeletedAt, metadata.sharedHash) = (title, Date(), hash)
        try metadata.write(directory)
        try save(names, MeetingStorage.speakersFile)
        // On a call the microphone's track is this Mac's person and whoever is beside them, which nobody in this meeting is.
        try save(turns.map { TranscriptTurn(speaker: $0.speaker, label: $0.speaker, track: kind == .inPerson ? .microphone : .system,
                                            start: $0.start, end: $0.end, text: $0.text, spoken: $0.spoken) }, MeetingStorage.attributedFile)
        if var notes {
            notes.written.transcriptHash = notesAreStale == true ? "" : MeetingNotesFile.sourceHash(directory)
            try MeetingNotesFile.write(notes, to: directory)
        }
        // transcript.json and transcript.md follow, as after any edit.
        try MeetingPostProcessor.render(directory: directory)
    }
}

public enum SharedMeetingError: Error, LocalizedError, Equatable {
    case unreadable, newer

    public var errorDescription: String? {
        switch self {
        case .unreadable: "The file is damaged or isn't a gob.lin meeting. Ask for it to be sent again."
        case .newer: "It was made by a newer gob.lin. Update gob.lin, then open it again."
        }
    }
}

extension MeetingStore {
    /// The meeting as a file for someone else with gob.lin. `me` is as in `shareDocument`.
    public func sharedMeeting(_ id: String, me: String? = nil) throws -> MeetingShareCopy {
        let detail = try detail(id), directory = try directory(for: id)
        let (notes, names, stale) = Self.notesToShare(directory, detail)
        let shared = try SharedMeeting(detail: detail, language: Self.session(directory)?.language, notes: notes, notesNames: names, notesAreStale: stale,
                                       me: Self.sharerName(me, detail))
        return MeetingShareCopy(fileName: MeetingStorage.safeName(shared.title) + "." + MeetingShareCopy.meetingExtension, data: try shared.data())
    }

    /// Adds the meeting in a file someone shared, and returns its ID. Opening the same file again gives the meeting it
    /// already made.
    public func openSharedMeeting(_ file: URL) throws -> String {
        let values = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, values.fileSize ?? 0 <= SharedMeeting.maximumBytes else { throw SharedMeetingError.unreadable }
        let data = try Data(contentsOf: file)
        let shared = try SharedMeeting(reading: data)
        let hash = MeetingNotesFile.hash(data)
        if let already = list().first(where: { MeetingMetadata.read($0.directory).sharedHash == hash }) { return already.id }
        // Made whole in a folder the Library doesn't list, so a quit partway leaves no half meeting there. What an earlier
        // one left goes now.
        let manager = FileManager.default, draft = root.appendingPathComponent(".opening-shared", isDirectory: true)
        try? manager.removeItem(at: draft)
        defer { try? manager.removeItem(at: draft) }
        try manager.createDirectory(at: draft, withIntermediateDirectories: true)
        try shared.write(to: draft, hash: hash)
        let directory = try MeetingStorage.newDirectory(title: shared.title, date: shared.startedAt, in: root) { try manager.moveItem(at: draft, to: $0) }
        exportLedger?.noteMeetingChanged(directory.lastPathComponent, directory: directory)
        return directory.lastPathComponent
    }
}
