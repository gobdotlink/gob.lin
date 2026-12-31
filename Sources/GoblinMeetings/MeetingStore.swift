import Foundation
import Synchronization

public enum MeetingState: String, Codable, Sendable {
    /// Capture is running (this process said so, or the folder's audio was written in the last few seconds).
    case recording
    /// Capture stopped without finishing (a crash or force quit); `repairUnfinished` recovers it.
    case interrupted
    /// Finished recording, transcript not written yet, or a processing run was cut short (a quit or crash) and
    /// `repairUnfinished` runs it again.
    case processing
    case ready
    /// Post-processing threw, or transcript.json can't be read; `failure` says why and `process` can retry.
    case failed
}

/// One row of the meetings list.
public struct MeetingSummary: Codable, Sendable, Identifiable, Hashable {
    /// The folder name.
    public var id: String
    public var title: String
    /// The call app or audio source the recording was started for ("Zoom", "simulation").
    public var source: String
    /// The system-audio target's description.
    public var target: String
    public var startedAt: Date
    public var endedAt: Date?
    public var duration: TimeInterval
    public var participants: [String]
    /// Displayed speaker names, most talk first.
    public var speakers: [String]
    public var state: MeetingState
    /// The recording was cut short and recovered.
    public var wasInterrupted: Bool
    public var hasAudio: Bool
    public var starred: Bool
    public var failure: String?
    public var directory: URL
    /// Why recording stopped ("stopped", "call ended", "sleep", "lid closed", "quit"), from session.json.
    public var stopReason: String? = nil
    /// A call, or a conversation in the room recorded from the mic alone. Sessions from before in-person
    /// recording existed are calls.
    public var kind: MeetingKind = .call
    /// What it was recorded from, as lists say it: "Zoom", "In person".
    public var sourceName: String { kind == .inPerson ? "In person" : source.isEmpty ? "Call" : source }
    /// How many shared screens were kept (`MeetingScreens`); nil or 0 when nobody shared.
    public var screens: Int? = nil
    /// The meeting came from another device and was never recorded on this one. Its recording stayed there, so there
    /// is nothing here to play or to process again; `hasAudio` is false for another reason than deleted audio.
    public var recordedElsewhere = false
    /// Someone sent it in a file (`SharedMeeting`), which doesn't say which voices came through the call and which were in
    /// the room, nor whether the person here was there.
    public var isShared = false
}

public struct MeetingDetail: Codable, Sendable {
    public var summary: MeetingSummary
    public var turns: [TranscriptTurn]
    public var participants: MeetingParticipants
    public var microphoneAudio: URL?
    public var systemAudio: URL?
    public var report: PostProcessReport?
    /// speakers.json: diarized label → name.
    public var speakerNames: [String: String]
    /// marks.jsonl, oldest first.
    public var marks: [MeetingMark] = []
    /// typed-notes.md: what the person typed in the Sidekick during the call, or nil when nothing.
    public var typedNotes: String? = nil
    /// Shown names that Remember voices filled in from People, rather than a person.
    public var namedFromVoice: Set<String> = []
    /// Shown name of an unnamed voice → who it sounds like, closest first: someone in People, or another voice of this
    /// meeting the diarizer may have split off.
    public var voiceSuggestions: [String: [SpeakerSuggestion]] = [:]
}

public enum MeetingStoreError: Error, LocalizedError, Equatable {
    case notFound(String)
    case busy(String)
    case noTranscript(String)
    case speakerNotFound(String)
    case destinationNotEmpty(String)
    /// Remember voices was turned off, but these voiceprints couldn't be deleted (meeting titles, or "People").
    case voicesNotForgotten([String])
    /// A spelling correction with nothing on one side, too long a side, or the same words on both.
    case invalidCorrection
    /// No earlier version of the notes to go back to.
    case noEarlierNotes
    /// No shared screen with this number in the meeting.
    case screenNotFound(Int)
    /// The meeting came from another device: there's no recording here to process.
    case notRecordedHere(String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let id): "No meeting named \(id)."
        case .busy(let id): "\(id) is still recording or processing."
        case .noTranscript(let id): "\(id) has no transcript yet."
        case .speakerNotFound(let name): "No speaker called \(name) in this meeting."
        case .destinationNotEmpty(let path): "\(path) already exists and is not empty."
        case .voicesNotForgotten(let places): "Some voiceprints couldn't be deleted: \(places.joined(separator: ", "))."
        case .invalidCorrection: "Type what was heard and how it should be spelled, up to \(MeetingCorrections.maximumLength) characters each."
        case .noEarlierNotes: "There's no earlier version of these notes."
        case .screenNotFound(let screen): "This meeting has no shared screen \(screen)."
        case .notRecordedHere(let id): "\(id) was recorded on another device, so there's nothing to process here."
        }
    }
}

/// What a person changed after recording, plus what the store learned. Kept apart from session.json,
/// which the recorder owns and rewrites when it stops.
struct MeetingMetadata: Codable, Sendable, Equatable {
    var title: String?
    var starred = false
    var interrupted = false
    var failure: String?
    var audioDeletedAt: Date?
    /// Set when a processing run starts and cleared when it ends, so a run the app never finished is run again.
    var pending = false
    /// The meeting's name in iCloud, the same on every device, given when Sync Meetings first sees it. The folder's
    /// name can't be one: it can hold any text.
    var syncID: UUID?
    /// SHA-256 of the file someone shared this meeting in, so opening the file again finds it (see `SharedMeeting`).
    var sharedHash: String?

    init() {}

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        starred = try container.decodeIfPresent(Bool.self, forKey: .starred) ?? false
        interrupted = try container.decodeIfPresent(Bool.self, forKey: .interrupted) ?? false
        failure = try container.decodeIfPresent(String.self, forKey: .failure)
        audioDeletedAt = try container.decodeIfPresent(Date.self, forKey: .audioDeletedAt)
        pending = try container.decodeIfPresent(Bool.self, forKey: .pending) ?? false
        syncID = try container.decodeIfPresent(UUID.self, forKey: .syncID)
        sharedHash = try container.decodeIfPresent(String.self, forKey: .sharedHash)
    }

    static func read(_ directory: URL) -> MeetingMetadata {
        read(try? Data(contentsOf: directory.appendingPathComponent(MeetingStorage.metadataFile)))
    }

    /// `data` is meeting.json's; nil when there is none.
    static func read(_ data: Data?) -> MeetingMetadata {
        data.flatMap { try? JSONDecoder.meeting.decode(MeetingMetadata.self, from: $0) } ?? MeetingMetadata()
    }

    /// As `read`, but throws when meeting.json is there and damaged, which `read` takes for one that says nothing.
    static func readIntact(_ directory: URL) throws -> MeetingMetadata {
        let url = directory.appendingPathComponent(MeetingStorage.metadataFile)
        guard FileManager.default.fileExists(atPath: url.path) else { return MeetingMetadata() }
        return try JSONDecoder.meeting.decode(MeetingMetadata.self, from: Data(contentsOf: url))
    }

    func write(_ directory: URL) throws {
        try JSONEncoder.pretty.encode(self).write(to: directory.appendingPathComponent(MeetingStorage.metadataFile), options: .atomic)
    }
}

/// The meetings on disk: list, detail, edits, retention, crash repair and fixture export.
/// All file access goes through this actor; recording itself is `MeetingSession`'s.
///
/// The app should call `setRecording(id, true)` when a session starts and `process(id)` after it
/// stops (which clears the flag), and `repairUnfinished()` at launch. `MeetingAudioCleanup` calls `applyRetention()`.
public actor MeetingStore {
    /// A folder without an end time whose files changed this recently is taken to be recording in another process.
    static let liveWriteWindow: TimeInterval = 10

    public nonisolated let root: URL
    public nonisolated let exportLedger: LibraryExportLedger?
    let options: MeetingPostProcessOptions
    private(set) var recording: Set<String> = []
    /// What Sync Meetings knows of iCloud's copy, read from the meetings folder when first needed. See `MeetingsSync`.
    var syncLedger: MeetingSyncLedger?
    /// People's records came from iCloud while Remember voices was off, and were left out, since the last fetch of
    /// everything ended.
    var peopleSkipped = false
    private(set) var processing: Set<String> = []
    /// Counts `recheckVoices` passes: only the newest goes on.
    private var rechecks = 0
    /// What each meeting's files said when last read, by folder name, for as long as those files stay the same. Only
    /// meetings the last `list()` found, or read since, are in it.
    private(set) var known: [String: Known] = [:]

    struct Known {
        /// A nil speaker list means the transcript did not decode. Never keep the transcript itself.
        var transcript: (stamp: MeetingFolderFiles.Stamp, speakers: [String]?)?
        /// The finished row, with every file it was made from.
        var row: (seen: [(file: String, stamp: MeetingFolderFiles.Stamp?)], summary: MeetingSummary)?
    }

    struct TranscriptStamp: Equatable {
        var modified: Date?
        var size: Int?
    }

    /// What a meeting whose transcript.json won't decode says.
    static let unreadableTranscript = "The transcript file is damaged. Try Again rebuilds it."

    public init(root: URL = MeetingStorage.root, options: MeetingPostProcessOptions = MeetingPostProcessOptions(),
                exportLedger: LibraryExportLedger? = nil) {
        self.root = root.standardizedFileURL
        self.options = options
        self.exportLedger = exportLedger
    }

    // MARK: Reading

    /// Every meeting folder under the root, newest first.
    public func list() -> [MeetingSummary] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                                    options: [.skipsHiddenFiles])) ?? []
        let meetings = summaries(folders)
        let found = Set(meetings.map(\.id))
        if known.keys.contains(where: { !found.contains($0) }) { known = known.filter { found.contains($0.key) } }
        return meetings.sorted { ($0.startedAt, $0.id) > ($1.startedAt, $1.id) }
    }

    /// The meetings among these folders, in no particular order. A few are read at once, each only from its own folder;
    /// this waits for all of them, so nothing here changes meanwhile.
    private func summaries(_ folders: [URL]) -> [MeetingSummary] {
        let lanes = min(MeetingQuery.readsAtOnce, folders.count)
        let known = known, doing = folders.map { busy($0.lastPathComponent) }
        let read = Mutex<[(summary: MeetingSummary, known: Known)]>([])
        DispatchQueue.concurrentPerform(iterations: lanes) { lane in
            for index in stride(from: lane, to: folders.count, by: lanes) {
                autoreleasepool {
                    let folder = folders[index]
                    guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true, Self.isMeetingFolder(folder) else { return }
                    var known = known[folder.lastPathComponent] ?? Known()
                    let summary = Self.summary(at: folder, busy: doing[index], &known)
                    read.withLock { $0.append((summary, known)) }
                }
            }
        }
        return read.withLock { $0 }.map { summary, known in
            self.known[summary.id] = known
            return summary
        }
    }

    public func summary(_ id: String) throws -> MeetingSummary {
        summary(at: try directory(for: id))
    }

    public func detail(_ id: String) throws -> MeetingDetail {
        let directory = try directory(for: id)
        var summary = summary(at: directory)
        let turns = (try? Data(contentsOf: directory.appendingPathComponent(MeetingStorage.transcriptFile)))
            .flatMap { try? JSONDecoder.meeting.decode([TranscriptTurn].self, from: $0) }
        if turns == nil, summary.state == .ready {
            // Only its words' times are damaged, which the list doesn't read. Now it knows, and offers Try Again.
            known[id]?.transcript?.speakers = nil
            known[id]?.row = nil
            summary = self.summary(at: directory)
        }
        let report = (try? Data(contentsOf: directory.appendingPathComponent(MeetingStorage.reportFile)))
            .flatMap { try? JSONDecoder.meeting.decode(PostProcessReport.self, from: $0) }
        func audio(_ track: MeetingTrack) -> URL? {
            let url = directory.appendingPathComponent(MeetingStorage.audioFile(track))
            return Self.audioBytes(url) > 44 ? url : nil
        }
        let names = MeetingPostProcessor.speakerNames(directory)
        let voices = MeetingVoices.read(directory)
        let given = MeetingPostProcessor.givenNames(directory)
        let people = options.voices?.people.people() ?? []
        return MeetingDetail(summary: summary, turns: turns ?? [], participants: MeetingParticipants.read(directory),
                             microphoneAudio: audio(.microphone), systemAudio: audio(.system), report: report,
                             speakerNames: names, marks: MeetingMark.read(directory), typedNotes: MeetingTypedNotes.read(from: directory),
                             namedFromVoice: voices.map { VoiceSuggestions.namedFromVoice($0, given: given) } ?? [],
                             voiceSuggestions: voices.map { VoiceSuggestions.suggestions($0, names: names, people: people) } ?? [:])
    }

    /// The meeting's folder. IDs are folder names; anything that could leave the root is rejected.
    public func directory(for id: String) throws -> URL {
        guard !id.isEmpty, !id.hasPrefix("."), !id.contains("/"), !id.contains("\\") else { throw MeetingStoreError.notFound(id) }
        let url = root.appendingPathComponent(id, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw MeetingStoreError.notFound(id)
        }
        return url
    }

    /// The meeting as Markdown with YAML front matter, for a notes vault.
    public func markdown(_ id: String) throws -> String {
        MeetingMarkdown.export(try detail(id))
    }

    /// The transcript as Markdown, or nil when the meeting has no lines to copy.
    public func transcriptMarkdown(_ id: String) throws -> String? {
        let detail = try detail(id)
        return detail.turns.isEmpty ? nil : MeetingMarkdown.export(detail)
    }

    /// The notes alone as Markdown, with what was typed during the call; nil without notes.
    public func notesMarkdown(_ id: String) throws -> String? {
        let directory = try directory(for: id)
        guard let notes = MeetingNotesFile.read(directory) else {
            // Only what was typed during the call: that's the notes there are, as Copy All has them.
            guard let typed = MeetingTypedNotes.read(from: directory)?.trimmingCharacters(in: .whitespacesAndNewlines), !typed.isEmpty else { return nil }
            return "## Your notes\n\n" + typed + "\n"
        }
        return MeetingNotesFile.markdown(notes, title: try detail(id).summary.title, names: MeetingNotesFile.names(for: notes, directory: directory),
                                         typedNotes: MeetingTypedNotes.read(from: directory))
    }

    /// The whole meeting as Markdown: the front matter, the notes and what was typed during the call, the shared screens,
    /// then the transcript under its own heading. Without notes or screens it's `markdown(_:)`.
    public func fullMarkdown(_ id: String) throws -> String {
        let detail = try detail(id)
        let directory = try directory(for: id)
        let written = MeetingNotesFile.read(directory)
        let notes: String? = if let written {
            MeetingNotesFile.markdown(written, title: detail.summary.title, names: MeetingNotesFile.names(for: written, directory: directory),
                                      typedNotes: detail.typedNotes)
        } else if let typed = detail.typedNotes, !typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            "## Your notes\n\n" + typed
        } else { nil }
        let screens = MeetingMarkdown.screens(MeetingScreens.load(from: directory), captions: written?.screens ?? [])
        return MeetingMarkdown.export(detail, notes: [notes, screens].compactMap { $0 }.joined(separator: "\n\n"))
    }

    // MARK: Editing

    /// Marks a meeting as being recorded by this process, so nothing repairs, processes or deletes it.
    public func setRecording(_ id: String, _ isRecording: Bool) {
        if isRecording { recording.insert(id) } else { recording.remove(id) }
    }

    /// Sets the displayed title; an empty title goes back to the recorded one. The folder keeps its name.
    public func rename(_ id: String, title: String) throws {
        let directory = try directory(for: id)
        var metadata = try MeetingMetadata.readIntact(directory)
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        metadata.title = trimmed.isEmpty ? nil : trimmed
        try metadata.write(directory)
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent(MeetingStorage.transcriptFile).path) {
            try MeetingPostProcessor.render(directory: directory)
        }
        exportLedger?.noteMeetingChanged(id, directory: directory)
    }

    /// Renames every voice currently shown as `currentName`. Renaming to a name another voice already
    /// has merges them; an empty name restores the diarized labels. Re-renders the transcript without
    /// re-running diarization.
    @discardableResult
    public func renameSpeaker(_ id: String, from currentName: String, to newName: String) throws -> [TranscriptTurn] {
        let directory = try directory(for: id)
        guard !processing.contains(id) else { throw MeetingStoreError.busy(id) }
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(MeetingStorage.attributedFile).path)
                || FileManager.default.fileExists(atPath: directory.appendingPathComponent(MeetingStorage.transcriptFile).path) else {
            throw MeetingStoreError.noTranscript(id)
        }
        // Writes attributed.json from an older transcript if needed, so labels are known. Otherwise only a pending relabel
        // is finished: the transcript is rendered once, below, with the new name.
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent(MeetingStorage.attributedFile).path) {
            try MeetingPostProcessor.finishRelabel(directory)
        } else {
            try MeetingPostProcessor.render(directory: directory)
        }
        let base = try JSONDecoder.meeting.decode([TranscriptTurn].self,
                                                  from: Data(contentsOf: directory.appendingPathComponent(MeetingStorage.attributedFile)))
        var names = MeetingPostProcessor.givenNames(directory)
        let voices = MeetingVoices.read(directory)
        let guesses = voices?.guesses(beside: names) ?? [:]
        var labels = Set(base.compactMap(\.label)).filter { (names[$0] ?? guesses[$0] ?? $0) == currentName }
        // A check of saved meetings may have named this voice since the page was read: it's still the one meant.
        if labels.isEmpty, guesses[currentName] != nil { labels = [currentName] }
        guard !labels.isEmpty else { throw MeetingStoreError.speakerNotFound(currentName) }
        // A check under way started from the names as they were; the page starts the next.
        rechecks += 1
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        for label in labels {
            // Taking off a name I gave leaves the label naming itself, so I don't give it again.
            let unnamed = voices?.matches[label]?.named == true ? label : nil
            names[label] = name.isEmpty || name == label ? unnamed : name
        }
        // Another voice put under a guess: that name is the person's word now.
        for (label, guess) in guesses where guess == name && !labels.contains(label) { names[label] = guess }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(names).write(to: directory.appendingPathComponent(MeetingStorage.speakersFile), options: .atomic)
        Self.forgetClearedNames(directory)
        // People follows the names as soon as they're saved, before anything derived from them can fail.
        return try learnThenRender(directory)
    }

    /// speakers.json as it stands, without the names only filled in: diarized label → name. Pair with `setSpeakerNames`
    /// to undo a rename or merge.
    public func speakerNames(_ id: String) throws -> [String: String] {
        let directory = try directory(for: id)
        guard !processing.contains(id) else { throw MeetingStoreError.busy(id) }
        // Names a cut-off run left in relabel.json belong to the attribution there, so they're the current ones.
        try MeetingPostProcessor.finishRelabel(directory)
        return MeetingPostProcessor.givenNames(directory)
    }

    /// Replaces every speaker name at once and re-renders the transcript; the undo for `renameSpeaker`.
    @discardableResult
    public func setSpeakerNames(_ id: String, _ names: [String: String]) throws -> [TranscriptTurn] {
        let directory = try directory(for: id)
        guard !processing.contains(id) else { throw MeetingStoreError.busy(id) }
        rechecks += 1
        let kept = names.filter { !$0.value.trimmingCharacters(in: .whitespaces).isEmpty }
        // First, so a pending relabel can't overwrite these names afterwards.
        try MeetingPostProcessor.finishRelabel(directory)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(kept).write(to: directory.appendingPathComponent(MeetingStorage.speakersFile), options: .atomic)
        Self.forgetClearedNames(directory)
        return try learnThenRender(directory)
    }

    /// Undoes one change of names, from `before` to `after`: the labels it changed go back, and a name given to another
    /// voice since (a guess confirmed) stays.
    @discardableResult
    public func undoSpeakerNames(_ id: String, before: [String: String], after: [String: String]) throws -> [TranscriptTurn] {
        var names = try speakerNames(id)
        for label in Set(before.keys).union(after.keys) where before[label] != after[label] { names[label] = before[label] }
        return try setSpeakerNames(id, names)
    }

    // MARK: Voices

    /// The person says a voice I named from People is right: it stops reading as a guess, and People learns from one
    /// that was only filled in.
    public func confirmVoice(_ id: String, name: String) throws {
        let directory = try directory(for: id)
        guard var voices = MeetingVoices.read(directory) else { return }
        var names = MeetingPostProcessor.givenNames(directory)
        let filled = voices.guesses(beside: names).filter { $0.value == name }
        // Only the guesses of this very name: a voice merged in under another guess keeps its own.
        let guessed = voices.matches.filter { label, match in match.named && match.name == name && names[label] == name }.map(\.key)
        guard !(guessed.isEmpty && filled.isEmpty) else { return }
        if !filled.isEmpty {
            names.merge(filled) { _, new in new }
            try MeetingPostProcessor.writeSpeakerNames(names, to: directory)
        }
        for label in guessed + filled.keys { voices.matches[label] = nil }
        try voices.write(directory)
        try relearn(directory)
        exportLedger?.noteMeetingChanged(id, directory: directory)
    }

    /// People learns the meeting's names as they now stand, from its voiceprints; nothing without Remember voices.
    /// After names are saved: People follows them first, then the transcript. The transcript is written even when People
    /// can't be (a damaged people.json), so names and transcript always agree; People's failure is still reported.
    private func learnThenRender(_ directory: URL) throws -> [TranscriptTurn] {
        var learning: (any Error)?
        do { try relearn(directory) } catch { learning = error }
        let turns = try MeetingPostProcessor.render(directory: directory)
        exportLedger?.noteMeetingChanged(directory.lastPathComponent, directory: directory)
        if let learning { throw learning }
        return turns
    }

    private func relearn(_ directory: URL) throws {
        guard let voices = options.voices, voices.enabled(), let saved = MeetingVoices.read(directory) else { return }
        let session = Self.session(directory)
        let id = directory.lastPathComponent
        try voices.people.learn(meetingID: id, title: MeetingMetadata.read(directory).title ?? session?.title ?? MeetingStorage.title(fromFolderName: id),
                                 startedAt: session?.startedAt ?? Date(), inPerson: session?.kind == .inPerson, voices: saved.voices,
                                 names: MeetingPostProcessor.givenNames(directory), me: MeetingParticipants.read(directory).me)
    }

    /// Remember voices just turned on: voiceprints for every finished meeting that still has its audio, People learning
    /// from the voices already named, then names and suggestions for the rest. Returns how many voices it named.
    @discardableResult
    public func learnVoices(log: @escaping @Sendable (String) -> Void = { _ in }) async throws -> Int {
        guard let voiceOptions = options.voices else { return 0 }
        let meetings = list().filter { $0.state == .ready && !recording.contains($0.id) && !processing.contains($0.id) }
        // Named voices first, oldest meeting first, so every meeting can be matched against all of them.
        var prepared: [(MeetingSummary, TranscriptStamp)] = []
        for meeting in meetings.reversed() {
            try Task.checkCancellation()
            let directory = meeting.directory
            // A meeting processed before attributed.json existed is migrated first; without attribution there are no
            // voices to make, and an empty voices.json would stand in for them from then on.
            if !FileManager.default.fileExists(atPath: directory.appendingPathComponent(MeetingStorage.attributedFile).path) {
                guard (try? MeetingPostProcessor.render(directory: directory)) != nil,
                      FileManager.default.fileExists(atPath: directory.appendingPathComponent(MeetingStorage.attributedFile).path) else { continue }
            }
            // Voiceprints belong to the attribution they were made from; one that changes meanwhile (the CLI processing
            // the meeting again) makes them stale, and then the meeting is left for its own processing.
            let attribution = Self.attributionStamp(directory)
            var saved = MeetingVoices.read(directory)
            if saved == nil, meeting.hasAudio {
                let voices: [MeetingVoice]
                do {
                    voices = try await VoiceStretches.voices(inMeeting: directory, embed: voiceOptions.embed,
                                                             dictationSpans: options.dictationSpans)
                } catch is DecodingError {
                    // One meeting's damaged attribution only leaves that meeting out; Try Again on it rebuilds it.
                    log("\(meeting.id): its attribution won't read, so its voices were skipped")
                    continue
                }
                // Turned off while that was embedding: keep nothing, and leave the rest to forgetting.
                try Task.checkCancellation()
                guard voiceOptions.enabled() else { return 0 }
                guard isCurrent(meeting.id, attribution) else { continue }
                saved = MeetingVoices(voices: voices)
                try saved?.write(directory)
            }
            guard let saved else { continue }
            prepared.append((meeting, attribution))
            try voiceOptions.people.learn(meetingID: meeting.id, title: meeting.title, startedAt: meeting.startedAt,
                                          inPerson: meeting.kind == .inPerson, voices: saved.voices,
                                          names: MeetingPostProcessor.givenNames(directory), me: MeetingParticipants.read(directory).me)
        }
        var named = 0
        for (meeting, attribution) in prepared {
            try Task.checkCancellation()
            guard voiceOptions.enabled() else { return named }
            guard isCurrent(meeting.id, attribution) else { continue }
            let directory = meeting.directory
            // Read again: a name given meanwhile may have filled some in.
            guard let saved = MeetingVoices.read(directory) else { continue }
            var names = MeetingPostProcessor.givenNames(directory)
            let people = voiceOptions.people.people().map { person in
                var person = person
                person.samples.removeAll { $0.meetingID == meeting.id }
                return person
            }
            // A guess stays one, shown or not: this would save its name.
            let open = saved.voices.filter { VoiceMatching.waitsForName($0.label, names: names) && saved.matches[$0.label]?.filled != true }
            let matches = VoiceMatching.bestPerLane(VoiceMatching.match(open, people: people, participants: MeetingParticipants.read(directory),
                                                                        inPerson: meeting.kind == .inPerson), names: names)
            var updated = saved
            // Names given from a voice before keep their mark, for an Undo too.
            let standing = saved.matches.filter(\.value.named)
            updated.matches = standing.merging(matches) { _, new in new }
            try updated.write(directory)
            let newlyNamed = matches.filter(\.value.named)
            guard !newlyNamed.isEmpty else { continue }
            let before = names
            for (label, match) in newlyNamed {
                MeetingPostProcessor.nameVoice(shownAs: label, match.name, names: &names, before: before, labels: saved.voices.map(\.label))
            }
            try MeetingPostProcessor.writeSpeakerNames(names, to: directory)
            _ = try learnThenRender(directory)
            named += newlyNamed.count
        }
        log("learned voices from \(prepared.count) meetings; named \(named) voices")
        return named
    }

    /// Someone named, renamed or un-named a voice in `id`, or changed People (nil): every saved meeting's voices without
    /// a name are matched again from their voiceprints, so it works once the audio is gone. One name can fill in several
    /// meetings, as guesses (`MeetingVoices.Match.filled`), and one People no longer bears out goes. `id` itself only
    /// gets suggestions: the person is on its page, and a voice they just un-named mustn't be named again. A newer check
    /// takes over from this one. Returns how many meetings changed, and how many took each new name.
    @discardableResult
    public func recheckVoices(after id: String? = nil) async -> (changed: Int, named: [String: Int]) {
        var changed = 0, named: [String: Int] = [:]
        guard let voiceOptions = options.voices else { return (changed, named) }
        rechecks += 1
        let check = rechecks
        var people = PeopleReader(voiceOptions.people)
        for meeting in list() where meeting.state == .ready {
            // Other work on the store gets its turn between meetings, and may have started on this one.
            await Task.yield()
            guard check == rechecks, voiceOptions.enabled() else { break }
            // A damaged meeting or People file says so where it's edited; here it only leaves the names as they are.
            guard !recording.contains(meeting.id), !processing.contains(meeting.id),
                  let new = try? fillIn(meeting, from: &people, onlySuggest: meeting.id == id) else { continue }
            changed += 1
            for name in new { named[name, default: 0] += 1 }
        }
        return (changed, named)
    }

    /// One meeting's part of `recheckVoices`. Returns the names it shows for the first time, or nil when nothing changed.
    private func fillIn(_ meeting: MeetingSummary, from people: inout PeopleReader, onlySuggest: Bool) throws -> Set<String>? {
        let directory = meeting.directory
        guard let saved = MeetingVoices.read(directory) else { return nil }
        let names = MeetingPostProcessor.givenNames(directory)
        let before = saved.guesses(beside: names)
        // A guess merged into a voice without a name waits as it is, for an Undo.
        let open = saved.voices.filter {
            VoiceMatching.waitsForName($0.label, names: names) && !(names[$0.label] != nil && saved.matches[$0.label]?.filled == true)
        }
        guard !open.isEmpty else { return nil }
        let others = try people.saved().map { person in
            var person = person
            person.samples.removeAll { $0.meetingID == meeting.id }
            return person
        }
        // The list as saved: reading a raw log again takes seconds, and it's only a hint here.
        var matches = VoiceMatching.bestPerLane(VoiceMatching.match(open, people: others, participants: MeetingParticipants.saved(directory) ?? MeetingParticipants(),
                                                                    inPerson: meeting.kind == .inPerson), names: names)
        // A guess never joins two voices, or a voice to a name someone gave: that's only suggested.
        var taken = Set(names.values)
        for (label, match) in matches.sorted(by: { $0.value.similarity > $1.value.similarity }) where match.named {
            let merged = names[label] != nil || names.values.contains(label)
            if merged || (onlySuggest && before[label] != match.name) || !taken.insert(match.name).inserted {
                matches[label]?.named = false
            } else {
                matches[label]?.filled = true
            }
        }
        var updated = saved
        let openLabels = Set(open.map(\.label))
        // A voice with a name keeps its match, so undoing a rename finds the guess it was.
        updated.matches = saved.matches.filter { !openLabels.contains($0.key) }.merging(matches) { _, new in new }
        guard updated != saved else { return nil }
        try updated.write(directory)
        let now = updated.guesses(beside: names)
        if now != before {
            try MeetingPostProcessor.render(directory: directory)
            exportLedger?.noteMeetingChanged(meeting.id, directory: directory)
        }
        return Set(now.values).subtracting(names.values).subtracting(before.values)
    }

    /// attributed.json's size and modification time: which attribution a meeting's voiceprints were made from.
    static func attributionStamp(_ directory: URL) -> TranscriptStamp {
        let values = try? directory.appendingPathComponent(MeetingStorage.attributedFile)
            .resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        return TranscriptStamp(modified: values?.contentModificationDate, size: values?.fileSize)
    }

    /// The meeting isn't being processed and still has the attribution `stamp` was taken from.
    private func isCurrent(_ id: String, _ stamp: TranscriptStamp) -> Bool {
        guard !processing.contains(id), !recording.contains(id), let directory = try? directory(for: id) else { return false }
        return Self.attributionStamp(directory) == stamp
    }

    /// Whether any voiceprint is on disk: People, or a meeting's voices.json.
    public func hasVoiceprints() -> Bool {
        if let people = options.voices?.people, FileManager.default.fileExists(atPath: people.url.path) { return true }
        return list().contains { FileManager.default.fileExists(atPath: $0.directory.appendingPathComponent(MeetingStorage.voicesFile).path) }
    }

    /// Remember voices turned off: every voiceprint goes, from People and from each meeting. Names already given stay;
    /// those only filled in go.
    public func forgetVoices() throws {
        // Every file is tried even when one fails, so a single stuck folder doesn't leave the rest behind.
        var failures: [String] = []
        for meeting in list() {
            let url = meeting.directory.appendingPathComponent(MeetingStorage.voicesFile)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let guessed = MeetingVoices.read(meeting.directory)?.guesses(beside: MeetingPostProcessor.givenNames(meeting.directory)).isEmpty == false
            do {
                try FileManager.default.removeItem(at: url)
                // The names that stood only on the voiceprints go with them.
                if guessed {
                    try MeetingPostProcessor.render(directory: meeting.directory)
                    exportLedger?.noteMeetingChanged(meeting.id, directory: meeting.directory)
                }
            } catch { failures.append(meeting.title) }
        }
        do { try options.voices?.people.removeAll() } catch { failures.append("People") }
        if !failures.isEmpty { throw MeetingStoreError.voicesNotForgotten(failures) }
    }

    /// Bytes of audio kept across every meeting, for the storage line in Settings. The echo-cancelled microphone a
    /// meeting keeps until it's processed is audio too.
    public func audioBytes() -> Int {
        list().reduce(0) { total, meeting in
            total + Self.audioBytes(CleanedMicrophone.url(in: meeting.directory))
                + MeetingTrack.allCases.reduce(0) { $0 + Self.audioBytes(meeting.directory.appendingPathComponent(MeetingStorage.audioFile($1))) }
        }
    }

    /// Bytes of shared-screen images kept across every meeting, for the storage lines beside the audio's.
    public func screenBytes() -> Int {
        list().reduce(0) { total, meeting in
            let folder = MeetingScreens.folderURL(in: meeting.directory)
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            return total + files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        }
    }

    /// Keep Audio Forever: a starred meeting's audio stays for as long as it's starred, whatever Keep audio says.
    public func setStarred(_ id: String, _ starred: Bool) throws {
        let directory = try directory(for: id)
        var metadata = try MeetingMetadata.readIntact(directory)
        metadata.starred = starred
        try metadata.write(directory)
    }

    /// Deletes the meeting here and, once iCloud has it, on every device.
    public func delete(_ id: String) throws {
        let directory = try directory(for: id)
        try ensureIdle(id, directory)
        // What the meeting taught about voices goes first: once the folder is gone nothing points back to it.
        try options.voices?.people.forget(meetingID: id)
        let syncID = MeetingMetadata.read(directory).syncID
        try FileManager.default.removeItem(at: directory)
        noteDeleted(folder: id, syncID: syncID)
        exportLedger?.noteMeetingDeleted(id)
    }

    /// Deletes one shared screen: its image and its entry in screens.json. Returns both, for `restoreScreen` to undo it.
    @discardableResult
    public func deleteScreen(_ id: String, screen: Int) throws -> (MeetingScreen, Data) {
        let directory = try directory(for: id)
        try ensureIdle(id, directory)
        var screens = MeetingScreens.load(from: directory)
        guard let index = screens.firstIndex(where: { $0.id == screen }) else { throw MeetingStoreError.screenNotFound(screen) }
        let removed = screens.remove(at: index)
        let url = MeetingScreens.imageURL(removed, in: directory)
        let image = try Data(contentsOf: url)
        try MeetingScreens.save(screens, to: directory)
        // ponytail: the index is what lists a screen, so once it's saved the screen is gone; an image left behind is only
        // bytes, counted in the storage line.
        try? FileManager.default.removeItem(at: url)
        exportLedger?.noteMeetingChanged(id, directory: directory)
        return (removed, image)
    }

    /// Puts back a screen `deleteScreen` removed, image and entry.
    public func restoreScreen(_ id: String, screen: MeetingScreen, image: Data) throws {
        let directory = try directory(for: id)
        try ensureIdle(id, directory)
        try FileManager.default.createDirectory(at: MeetingScreens.folderURL(in: directory), withIntermediateDirectories: true)
        try image.write(to: MeetingScreens.imageURL(screen, in: directory), options: .atomic)
        try MeetingScreens.save(MeetingScreens.load(from: directory).filter { $0.id != screen.id } + [screen], to: directory)
        exportLedger?.noteMeetingChanged(id, directory: directory)
    }

    /// Deletes both tracks' audio, keeping the transcript, the shared screens and everything else.
    public func deleteAudio(_ id: String) throws {
        let directory = try directory(for: id)
        try ensureIdle(id, directory)
        try deleteAudio(at: directory)
    }

    /// Deletes the audio of meetings that ended longer ago than `keep` says, unless they're starred or `keepAudio` (the
    /// developer flag) is set. Skips anything recording, processing or unrepaired. Returns the IDs whose audio went.
    /// Each meeting is judged again right before its audio goes, and the store takes other calls in between, so Keep
    /// Audio Forever, a longer time chosen or a clock set back meanwhile still counts.
    @discardableResult
    public func applyRetention(now: @autoclosure @Sendable () -> Date = Date(), keepAudio: Bool = MeetingStorage.keepAudioFlag,
                               keep: @Sendable () -> MeetingAudioRetention = { MeetingStorage.audioRetention }) async -> [String] {
        await removeSpentCleanedMicrophones(now: now(), keep: keep)
        var deleted: [String] = []
        for meeting in audioToDelete(under: keep(), now: now(), keepAudio: keepAudio) {
            await Task.yield()
            guard !Task.isCancelled else { break }
            // Nothing between this check and the deletion lets another call in.
            guard let current = try? summary(meeting.id), Self.audioIsDue(current, under: keep(), now: now()) else { continue }
            if (try? deleteAudio(at: current.directory)) != nil { deleted.append(current.id) }
        }
        return deleted
    }

    /// The meetings `applyRetention` would delete the audio of under `keep`, for asking before a shorter time is chosen.
    public func audioToDelete(under keep: MeetingAudioRetention, now: Date = Date(),
                              keepAudio: Bool = MeetingStorage.keepAudioFlag) -> [MeetingSummary] {
        guard !keepAudio, keep != .forever else { return [] }
        return list().filter { Self.audioIsDue($0, under: keep, now: now) }
    }

    /// When the next audio is due to go under `keep`, or nil while there's none that will.
    public func nextAudioDeletion(under keep: MeetingAudioRetention, keepAudio: Bool = MeetingStorage.keepAudioFlag) -> Date? {
        guard !keepAudio, keep != .forever else { return nil }
        return list().filter(Self.canLoseAudio).compactMap { $0.audioKeptUntil(under: keep) }.min()
    }

    private static func audioIsDue(_ meeting: MeetingSummary, under keep: MeetingAudioRetention, now: Date) -> Bool {
        guard canLoseAudio(meeting), let until = meeting.audioKeptUntil(under: keep) else { return false }
        return now > until
    }

    /// Finished one way or the other, with audio here. meeting.json is read again: the command line tool may have just
    /// started processing, and one that's there but can't be read might say the audio is kept, so that audio stays.
    private static func canLoseAudio(_ meeting: MeetingSummary) -> Bool {
        guard meeting.hasAudio, [.ready, .failed].contains(meeting.state),
              let metadata = try? MeetingMetadata.readIntact(meeting.directory) else { return false }
        return !metadata.pending && !metadata.starred
    }

    /// The echo-cancelled microphone is only there to save processing a wait, so it never stays longer than that takes:
    /// it goes from a finished meeting (a crash can come between the transcript and its deletion), from one whose
    /// microphone track is gone, and from any older than Keep audio says, a week at most, kept forever or not. Each is
    /// judged again right before its file goes, as the recordings are.
    private func removeSpentCleanedMicrophones(now: Date, keep: @Sendable () -> MeetingAudioRetention) async {
        for listed in list() where FileManager.default.fileExists(atPath: CleanedMicrophone.url(in: listed.directory).path) {
            await Task.yield()
            guard !Task.isCancelled else { return }
            guard let meeting = try? summary(listed.id), !processing.contains(meeting.id), meeting.state != .recording else { continue }
            let microphone = meeting.directory.appendingPathComponent(MeetingStorage.audioFile(.microphone))
            let week = MeetingAudioRetention.week.duration!, limit = min(keep().duration ?? week, week)
            if [.ready, .interrupted].contains(meeting.state) || !FileManager.default.fileExists(atPath: microphone.path)
                || now.timeIntervalSince(max(meeting.endedAt ?? meeting.startedAt, meeting.startedAt)) > limit {
                try? CleanedMicrophone.remove(from: meeting.directory)
            }
        }
    }

    // MARK: Processing and repair

    /// Runs post-processing (diarization, echo and dictation removal, transcript) and records failure.
    /// `preset` swaps in Nemotron with that preset; nil keeps the store's options. `transcribeLater` stands in for the
    /// options' for this run, such as one that remembers what this call's live transcript heard. `speakerPass` is what the
    /// speaker model already heard of it.
    @discardableResult
    public func process(_ id: String, preset: String? = nil, log: @escaping @Sendable (String) -> Void = { _ in },
                        transcribeLater: MeetingLateTranscriber? = nil, speakerPass: EarlySpeakerPass? = nil) async throws -> [TranscriptTurn] {
        let directory = try directory(for: id)
        recording.remove(id)
        // Still being written, by this app or another process: processing now would read half a recording.
        if Self.session(directory)?.endedAt == nil, Self.recentlyWritten(directory) { throw MeetingStoreError.busy(id) }
        // A meeting that arrived from another device has no lines or audio of its own: a run would write an empty
        // transcript over the one it came with, and that would then sync back to every device.
        guard Self.wasRecordedHere(directory) else { throw MeetingStoreError.notRecordedHere(id) }
        guard processing.insert(id).inserted else { throw MeetingStoreError.busy(id) }
        defer { processing.remove(id) }
        var started = MeetingMetadata.read(directory)
        started.pending = true
        // A retry is no longer failed: if it's cut off, the meeting stays pending and the next launch runs it again.
        started.failure = nil
        try? started.write(directory)
        var options = self.options
        if let preset, preset != options.preset {
            let previous = options
            options = MeetingPostProcessOptions(preset: preset, dictationSpans: options.dictationSpans)
            options.transcribeLater = previous.transcribeLater
            options.voices = previous.voices
            options.echoCanceller = previous.echoCanceller
            options.cancelsEcho = previous.cancelsEcho
        }
        if let transcribeLater { options.transcribeLater = transcribeLater }
        if let speakerPass, speakerPass.preset == options.preset { options.diarizer = speakerPass.continuing(options.diarizer) }
        // What processing did goes in the meeting's events.log too, after the recording's own lines, so one file
        // says how the whole meeting went.
        let logged: @Sendable (String) -> Void = { message in
            MeetingStorage.appendEvent("processing: \(message)", to: directory)
            log(message)
        }
        let began = Date()
        logged("started (\(options.preset))")
        do {
            let turns = try await MeetingPostProcessor.run(directory: directory, options: options, log: logged)
            var metadata = MeetingMetadata.read(directory)
            metadata.failure = nil
            metadata.pending = false
            try metadata.write(directory)
            exportLedger?.noteMeetingChanged(id, directory: directory)
            // It has done its work; one that won't go is tried again with the retention at launch.
            try? CleanedMicrophone.remove(from: directory)
            logged(String(format: "done in %.1f s", Date().timeIntervalSince(began)))
            return turns
        } catch {
            // Stopped on quit: still pending, so the next launch runs it again rather than calling it failed.
            if error is CancellationError || Task.isCancelled { logged("stopped by quit; it runs again at launch"); throw error }
            logged("failed: \(error.localizedDescription)")
            var metadata = MeetingMetadata.read(directory)
            metadata.failure = error.localizedDescription
            metadata.pending = false
            try? metadata.write(directory)
            throw error
        }
    }

    /// At launch: finishes every recording that stopped without Stop (patches WAV header sizes from the
    /// file length, sets the end time from the last timing entry, marks it interrupted) and processes
    /// meetings left without a transcript. Returns the IDs it touched. Recovers what was transcribed
    /// live, plus what a quit left in deferred.jsonl; speech still queued when the app was killed is
    /// transcribed from the audio by the same pass.
    @discardableResult
    public func repairUnfinished(log: @escaping @Sendable (String) -> Void = { _ in }) async -> [String] {
        var touched: [String] = []
        for meeting in list() {
            // Quitting: what's left stays pending for the next launch.
            if Task.isCancelled { break }
            switch meeting.state {
            case .interrupted:
                do {
                    try finishInterrupted(meeting.directory)
                    log("\(meeting.id): repaired an unfinished recording")
                } catch {
                    log("\(meeting.id): repair failed: \(error.localizedDescription)")
                    continue
                }
            case .processing where !processing.contains(meeting.id):
                break
            default:
                continue
            }
            touched.append(meeting.id)
            do { try await process(meeting.id, log: log) } catch { log("\(meeting.id): processing failed: \(error.localizedDescription)") }
        }
        return touched
    }

    func finishInterrupted(_ directory: URL) throws {
        let sessionURL = directory.appendingPathComponent(MeetingStorage.sessionFile)
        let name = directory.lastPathComponent
        // Never finished either, so of no use; one that won't go fails its check, and mustn't hold up the recording.
        try? CleanedMicrophone.remove(from: directory)
        var info = (try? JSONDecoder.meeting.decode(MeetingSessionInfo.self, from: Data(contentsOf: sessionURL)))
            ?? MeetingSessionInfo(title: MeetingStorage.title(fromFolderName: name), source: "", target: "",
                                  startedAt: MeetingStorage.date(fromFolderName: name) ?? Self.creationDate(directory))
        var end = 0.0
        for track in MeetingTrack.allCases {
            let url = directory.appendingPathComponent(MeetingStorage.audioFile(track))
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let samples = try WAVFile.repairHeader(url)
            let trackEnd = Self.lastTiming(directory.appendingPathComponent(MeetingStorage.timingFile(track)))
                .map { $0.host + Double(max(0, samples - $0.sample)) / MeetingAudio.sampleRate }
                ?? Double(samples) / MeetingAudio.sampleRate
            end = max(end, trackEnd)
            var stats = (track == .microphone ? info.microphone : info.system) ?? TrackStats()
            stats.samples = samples
            if track == .microphone { info.microphone = stats } else { info.system = stats }
        }
        info.endedAt = info.startedAt.addingTimeInterval(end)
        try JSONEncoder.pretty.encode(info).write(to: sessionURL, options: .atomic)
        var metadata = MeetingMetadata.read(directory)
        metadata.interrupted = true
        try metadata.write(directory)
    }

    // MARK: Fixtures

    /// Copies what a benchmark needs to replay post-processing into `destination` (created; must be
    /// new or empty): both WAVs and timing files, live and echo-cancelled segments, session, transcript and its labels,
    /// speakers.json, participants, mute changes, dictation spans and the shared screens. The raw accessibility log is not
    /// copied, only the participant names parsed from it. Returns the files written.
    @discardableResult
    public func exportFixture(_ id: String, to destination: URL) async throws -> [String] {
        let directory = try directory(for: id)
        guard !recording.contains(id), !processing.contains(id) else { throw MeetingStoreError.busy(id) }
        let manager = FileManager.default
        // A relabel a run left half done is finished first, so the fixture's attribution and names are a pair.
        if manager.fileExists(atPath: directory.appendingPathComponent(MeetingStorage.relabelFile).path) {
            try MeetingPostProcessor.render(directory: directory)
        }
        if manager.fileExists(atPath: destination.path) {
            guard (try manager.contentsOfDirectory(atPath: destination.path)).isEmpty else {
                throw MeetingStoreError.destinationNotEmpty(destination.path)
            }
        }
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        var files = MeetingTrack.allCases.flatMap { [MeetingStorage.audioFile($0), MeetingStorage.timingFile($0)] }
        files += [MeetingStorage.segmentsFile, MeetingStorage.echoCancelledSegmentsFile, MeetingStorage.sessionFile,
                  MeetingStorage.transcriptFile, MeetingStorage.attributedFile, MeetingStorage.speakersFile, MeetingStorage.muteFile,
                  MeetingStorage.diarizationFile, MeetingStorage.microphoneDiarizationFile, MeetingStorage.reportFile,
                  MeetingStorage.deferredFile, MeetingScreens.indexFile, MeetingScreens.folder]
        var written: [String] = []
        for file in files where manager.fileExists(atPath: directory.appendingPathComponent(file).path) {
            try manager.copyItem(at: directory.appendingPathComponent(file), to: destination.appendingPathComponent(file))
            written.append(file)
        }
        try JSONEncoder.pretty.encode(MeetingParticipants.read(directory))
            .write(to: destination.appendingPathComponent(MeetingStorage.participantsFile))
        written.append(MeetingStorage.participantsFile)
        var dictations = MeetingPostProcessor.readDictations(directory)
        if dictations == nil, let session = try? JSONDecoder.meeting.decode(
            MeetingSessionInfo.self, from: Data(contentsOf: directory.appendingPathComponent(MeetingStorage.sessionFile))) {
            dictations = await options.dictationSpans(session)
        }
        try JSONEncoder.pretty.encode((dictations ?? []).map { [$0.lowerBound, $0.upperBound] })
            .write(to: destination.appendingPathComponent(MeetingStorage.dictationsFile))
        written.append(MeetingStorage.dictationsFile)
        return written.sorted()
    }

    // MARK: Internals

    /// Once someone names voices again, the note about names a re-run cleared has been seen to.
    static func forgetClearedNames(_ directory: URL) {
        let url = directory.appendingPathComponent(MeetingStorage.reportFile)
        guard var report = (try? Data(contentsOf: url)).flatMap({ try? JSONDecoder.meeting.decode(PostProcessReport.self, from: $0) }),
              report.namesCleared != nil else { return }
        report.namesCleared = nil
        try? JSONEncoder.pretty.encode(report).write(to: url, options: .atomic)
    }

    func ensureIdle(_ id: String, _ directory: URL) throws {
        if recording.contains(id) || processing.contains(id) { throw MeetingStoreError.busy(id) }
        let session = Self.session(directory)
        if session?.endedAt == nil, Self.recentlyWritten(directory) { throw MeetingStoreError.busy(id) }
    }

    private func deleteAudio(at directory: URL) throws {
        // First, so it never outlives the tracks it was made from.
        try CleanedMicrophone.remove(from: directory)
        for track in MeetingTrack.allCases {
            let url = directory.appendingPathComponent(MeetingStorage.audioFile(track))
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
        var metadata = MeetingMetadata.read(directory)
        metadata.audioDeletedAt = Date()
        try metadata.write(directory)
    }

    /// The meeting's row, made again only when a file it was made from changed. One that's recording, processing,
    /// interrupted or being written is made every time: its state also depends on the clock and on what this process
    /// is doing.
    private func summary(at directory: URL) -> MeetingSummary {
        let id = directory.lastPathComponent
        return Self.summary(at: directory, busy: busy(id), &known[id, default: Known()])
    }

    /// What this process is doing with the meeting.
    private func busy(_ id: String) -> MeetingState? {
        recording.contains(id) ? .recording : processing.contains(id) ? .processing : nil
    }

    private static func summary(at directory: URL, busy: MeetingState?, _ known: inout Known) -> MeetingSummary {
        let id = directory.lastPathComponent
        if busy == nil, let row = known.row, MeetingFolderFiles.unchanged(row.seen, in: directory) {
            var summary = row.summary
            // As asked for this time: the same folder can be spelled more than one way.
            summary.id = id
            summary.directory = directory
            return summary
        }
        let files = MeetingFolderFiles(directory)
        let summary = summary(id, files, busy: busy, &known)
        let keeps = busy == nil && files.isKeepable && [.ready, .failed].contains(summary.state)
        known.row = keeps ? (files.seen, summary) : nil
        return summary
    }

    /// Reads the folder only through `files`, so a kept row knows everything it depends on.
    private static func summary(_ id: String, _ files: MeetingFolderFiles, busy: MeetingState?, _ known: inout Known) -> MeetingSummary {
        let session = Self.session(files.data(MeetingStorage.sessionFile))
        let metadata = MeetingMetadata.read(files.data(MeetingStorage.metadataFile))
        let hasTranscript = files.exists(MeetingStorage.transcriptFile)
        // The state and the speakers both ask: read once, even when it's damaged or can't be kept.
        lazy var transcript = transcriptSpeakers(files, &known)
        let state: MeetingState
        var failure = metadata.failure
        if let busy {
            state = busy
        } else if session?.endedAt == nil {
            state = files.recentlyWritten() ? .recording : .interrupted
        } else if metadata.failure != nil {
            state = .failed
        } else if metadata.pending || !hasTranscript {
            state = .processing
        } else if transcript == nil {
            state = .failed
            failure = Self.unreadableTranscript
        } else {
            state = .ready
        }
        let audioBytes = MeetingTrack.allCases.map { files.bytes(MeetingStorage.audioFile($0)) }
        let audioSeconds = audioBytes.map { Double(max(0, $0 - 44)) / 2 / MeetingAudio.sampleRate }.max() ?? 0
        let startedAt = session?.startedAt ?? MeetingStorage.date(fromFolderName: id) ?? files.created()
        let duration = session?.endedAt.map { $0.timeIntervalSince(startedAt) } ?? audioSeconds
        let participants = files.data(MeetingStorage.participantsFile)
            .flatMap { try? JSONDecoder().decode(MeetingParticipants.self, from: $0) }?.all ?? []
        var speakers: [String] = []
        if let data = files.data(MeetingStorage.reportFile),
           let report = try? JSONDecoder.meeting.decode(PostProcessReport.self, from: data) {
            speakers = report.speakers.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key)
        } else if hasTranscript {
            // A meeting from another device has no processing report.
            speakers = transcript ?? []
        }
        // Only the index is read; the images aren't touched.
        let screenCount = MeetingScreens.decode(files.data(MeetingScreens.indexFile)).count
        let title = MeetingTitles.display(typed: metadata.title, recorded: session?.title ?? MeetingStorage.title(fromFolderName: id),
                                          generated: MeetingNotesFile.title(read: files.data))
        return MeetingSummary(id: id, title: title,
                              source: session?.source ?? "", target: session?.target ?? "", startedAt: startedAt,
                              endedAt: session?.endedAt, duration: max(0, duration), participants: participants, speakers: speakers,
                              state: state, wasInterrupted: metadata.interrupted,
                              hasAudio: audioBytes.contains { $0 > 44 },
                              starred: metadata.starred, failure: failure, directory: files.directory,
                              stopReason: session?.stopReason, kind: session?.kind ?? .call,
                              screens: screenCount > 0 ? screenCount : nil, recordedElsewhere: !Self.wasRecordedHere(files.exists),
                              isShared: metadata.sharedHash != nil)
    }

    /// Whether the folder holds anything a recording wrote: its live lines, or a track's audio. A meeting that arrived
    /// from another device has neither, and one whose audio was deleted here keeps its lines.
    public static func wasRecordedHere(_ directory: URL) -> Bool {
        wasRecordedHere { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }

    private static func wasRecordedHere(_ exists: (String) -> Bool) -> Bool {
        ([MeetingStorage.segmentsFile] + MeetingTrack.allCases.map(MeetingStorage.audioFile)).contains(where: exists)
    }

    /// Decodes transcript.json once per version of the file, however often the rest of the folder changes.
    private static func transcriptSpeakers(_ files: MeetingFolderFiles, _ known: inout Known) -> [String]? {
        let stamp = files.stamp(MeetingStorage.transcriptFile)
        if let checked = known.transcript, checked.stamp == stamp { return checked.speakers }
        let turns = files.data(MeetingStorage.transcriptFile).flatMap { try? JSONDecoder.meeting.decode([SpokenTurn].self, from: $0) }
        let speakers = turns.map { turns in
            var seen = Set<String>()
            return turns.compactMap { seen.insert($0.speaker).inserted ? $0.speaker : nil }
        }
        known.transcript = files.isKeepable ? stamp.map { ($0, speakers) } : nil
        return speakers
    }

    /// Whether `list()` would have any meeting. Stops at the first and opens no file, so it can be asked at launch.
    public static func hasMeetings(in root: URL) -> Bool {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                                    options: [.skipsHiddenFiles])) ?? []
        return folders.contains { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true && isMeetingFolder($0) }
    }

    static func isMeetingFolder(_ directory: URL) -> Bool {
        [MeetingStorage.sessionFile, MeetingStorage.segmentsFile, MeetingStorage.audioFile(.system), MeetingStorage.audioFile(.microphone)]
            .contains { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }

    static func session(_ directory: URL) -> MeetingSessionInfo? {
        session(try? Data(contentsOf: directory.appendingPathComponent(MeetingStorage.sessionFile)))
    }

    private static func session(_ data: Data?) -> MeetingSessionInfo? {
        data.flatMap { try? JSONDecoder.meeting.decode(MeetingSessionInfo.self, from: $0) }
    }

    static func audioBytes(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
    }

    static func recentlyWritten(_ directory: URL, now: Date = Date()) -> Bool {
        let files = [MeetingStorage.audioFile(.system), MeetingStorage.audioFile(.microphone), MeetingStorage.segmentsFile,
                     MeetingStorage.sessionFile, MeetingStorage.eventsFile]
        return files.contains { file in
            guard let modified = (try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(file).path))?[.modificationDate]
                    as? Date else { return false }
            return now.timeIntervalSince(modified) < liveWriteWindow
        }
    }

    static func creationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
    }

    /// The last `{"sample": n, "host": seconds}` line of a timing file that parses.
    static func lastTiming(_ url: URL) -> (sample: Int, host: Double)? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        struct Entry: Decodable { let sample: Int; let host: Double }
        for line in text.split(separator: "\n").reversed() {
            if let entry = try? JSONDecoder().decode(Entry.self, from: Data(line.utf8)) { return (entry.sample, entry.host) }
        }
        return nil
    }
}

extension WAVFile {
    /// Rewrites the header sizes of a WAV whose writer never finished, from the file's length, and
    /// drops a trailing half sample. Returns the sample count.
    @discardableResult
    static func repairHeader(_ url: URL) throws -> Int {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let length = Int(try handle.seekToEnd())
        guard length >= 44 else {
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: header(dataBytes: 0))
            return 0
        }
        let dataBytes = (length - 44) / 2 * 2
        if dataBytes + 44 != length { try handle.truncate(atOffset: UInt64(dataBytes + 44)) }
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: header(dataBytes: dataBytes))
        try handle.synchronize()
        return dataBytes / 2
    }
}
