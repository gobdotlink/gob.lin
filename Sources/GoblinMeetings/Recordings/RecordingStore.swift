import CryptoKit
import Foundation

/// The recordings on disk, one folder each, named by ID. All file access goes through this actor. It never writes to,
/// moves or deletes a file outside its root: a person's own file is only ever read.
public actor RecordingStore {
    static let recordFile = "recording.json"
    static let transcriptFile = "transcript.json"
    static let speakersFile = "speakers.json"
    static let notVoicesFile = "not-voices.json"
    static let voicesFile = "voices.json"
    static let momentsFile = "moments.json"
    static let summaryFile = "summary.json"
    static let framesFolder = "frames"
    static let earlierFolder = "summaries"
    static let earlierLimit = 10
    /// Only the downloaded file expires. The recording and everything made from it stay.
    public static let fetchedMediaRetention: TimeInterval = 48 * 3600

    public static var defaultRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("gob.lin/Recordings", isDirectory: true)
    }

    public nonisolated let root: URL
    public nonisolated let exportLedger: LibraryExportLedger?
    /// Remember voices, as meetings have it; nil leaves voiceprints and People alone.
    private nonisolated let voices: MeetingVoiceOptions?
    /// Remembering voices was said yes to for recordings too. The yes for meetings covers no recording.
    private nonisolated let remembersVoices: @Sendable () -> Bool
    /// People and who they are in each recording, as last read, since a search asks about every recording. Only in memory.
    private var known: (stamp: [MeetingQuery.Stamp], people: [Person])?
    private var heard: [UUID: (stamp: [MeetingQuery.Stamp], hints: RecordingVoiceHints)] = [:]
    /// What summaries that didn't finish got answered, for a few recordings. Only in memory.
    private var unfinished: [UUID: RecordingSummaryKept] = [:]

    public init(root: URL = RecordingStore.defaultRoot, voices: MeetingVoiceOptions? = nil,
                remembersVoices: @escaping @Sendable () -> Bool = { false }, exportLedger: LibraryExportLedger? = nil) {
        self.root = root.standardizedFileURL
        self.exportLedger = exportLedger
        self.voices = voices
        self.remembersVoices = remembersVoices
    }

    /// What makes and matches voiceprints, while both say yes.
    nonisolated var remembering: MeetingVoiceOptions? { voices.flatMap { $0.enabled() && remembersVoices() ? $0 : nil } }

    // MARK: Reading

    /// Newest first. A folder whose record can't be read is left out, and left alone.
    public func list() -> [Recording] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return folders.compactMap { UUID(uuidString: $0.lastPathComponent).flatMap { try? recording($0) } }
            .sorted { ($0.addedAt, $0.id.uuidString) > ($1.addedAt, $1.id.uuidString) }
    }

    public func recording(_ id: UUID) throws -> Recording {
        guard let recording = read(Recording.self, Self.recordFile, id) else { throw RecordingError.notFound }
        return recording
    }

    public nonisolated func directory(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    public nonisolated func framesDirectory(_ id: UUID) -> URL { directory(id).appendingPathComponent(Self.framesFolder, isDirectory: true) }
    public nonisolated func imageURL(_ moment: RecordingMoment, of id: UUID) -> URL { framesDirectory(id).appendingPathComponent(moment.file) }

    /// The transcript with its voices' names (`speakerNames`), and what the person said isn't one shown as that.
    public func transcript(_ id: UUID) -> RecordingTranscript? {
        guard var transcript = read(RecordingTranscript.self, Self.transcriptFile, id) else { return nil }
        let names = speakerNames(id), notVoices = notVoices(id)
        for index in transcript.turns.indices {
            let label = transcript.turns[index].label ?? transcript.turns[index].speaker, shown = names[label] ?? label
            transcript.turns[index].label = label
            transcript.turns[index].speaker = notVoices.contains(label) ? RecordingTranscript.notVoice(shown) : shown
        }
        return transcript
    }

    /// What was said and by which label, for search. Read outside the actor, so several go at once: a save replaces the
    /// whole file, so this has the one before or the one after.
    nonisolated func spoken(_ id: UUID) -> SpokenRecording? { read(SpokenRecording.self, Self.transcriptFile, id) }

    /// Voice label → the name it's shown by: the one the person gave it, or whose voice it is for sure.
    public func speakerNames(_ id: UUID) -> [String: String] { namesAndGuesses(id).names }
    /// `speakerNames`, and which of them nobody gave.
    func namesAndGuesses(_ id: UUID) -> (names: [String: String], guesses: [String: String]) {
        let guesses = voicesHeard(id).recognized
        return (givenNames(id).filter { $0.key != $0.value }.merging(guesses) { $1 }, guesses)
    }
    /// Whether voices still go by the names they were recognized under. Asked right before those leave this Mac: someone can
    /// have been forgotten, or the yes taken back, since. A name confirmed meanwhile holds.
    func stillNames(_ id: UUID, _ guesses: [String: String]) -> Bool { Self.hold(guesses, in: speakerNames(id)) }
    static func hold(_ guesses: [String: String], in names: [String: String]) -> Bool { guesses.allSatisfy { names[$0.key] == $0.value } }
    /// Voice label → the name the person gave it. One that names itself had its name taken away, and gets no other by itself.
    public func givenNames(_ id: UUID) -> [String: String] { read([String: String].self, Self.speakersFile, id) ?? [:] }
    /// Labels the person said aren't a voice, such as an outro's music. A name given since wins.
    public func notVoices(_ id: UUID) -> Set<String> {
        let names = givenNames(id)
        return Set(read([String].self, Self.notVoicesFile, id) ?? []).filter { MeetingTimeline.isUnnamed(names[$0] ?? $0) }
    }
    public func moments(_ id: UUID) -> [RecordingMoment] { (read([RecordingMoment].self, Self.momentsFile, id) ?? []).sorted { ($0.at, $0.id) < ($1.at, $1.id) } }
    public func summary(_ id: UUID) -> RecordingSummary? { read(RecordingSummary.self, Self.summaryFile, id) }

    /// Whether saved words can count for the Hoard, without loading or matching any voices.
    public func hoardHasWords(_ id: UUID) -> Bool {
        read(RecordingTranscript.self, Self.transcriptFile, id)?.turns.contains {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } == true
    }

    /// Cheap local stamp for achievement evidence; no transcript, image or recognized text is read.
    public func hoardEvidenceStamp(_ id: UUID) -> String {
        [Self.transcriptFile, Self.momentsFile].map { file in
            let values = try? directory(id).appendingPathComponent(file).resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return "\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0):\(values?.fileSize ?? 0)"
        }.joined(separator: ":")
    }

    /// Changes when the transcript's words or the pictures change; naming a voice doesn't count.
    public func evidenceRevision(_ id: UUID) -> String {
        var hash = SHA256()
        for file in [Self.transcriptFile, Self.momentsFile] {
            if let data = try? Data(contentsOf: directory(id).appendingPathComponent(file)) { hash.update(data: data) }
        }
        return hash.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// What a summary is written from, with its revision, read in one go so nothing changes in between.
    func evidence(_ id: UUID) throws -> RecordingSummaryWriter.Evidence {
        let (names, guesses) = namesAndGuesses(id)
        return .init(recording: try recording(id), transcript: transcript(id), names: names, moments: moments(id), frames: framesDirectory(id),
                     media: try? mediaURL(id), revision: evidenceRevision(id), guesses: guesses)
    }

    /// Bytes gob.lin itself keeps for a recording.
    public func bytes(_ id: UUID) -> Int {
        let files = FileManager.default.enumerator(at: directory(id), includingPropertiesForKeys: [.fileSizeKey])
        return (files?.allObjects as? [URL] ?? []).reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    // MARK: The media itself

    /// Where the media can be read now. Throws `mediaMissing` or `mediaChanged` for a file that moved out of reach or
    /// was replaced, and for fetched media that isn't there.
    public func mediaURL(_ id: UUID) throws -> URL { try mediaURL(id, sampled: nil) }

    /// `sampled` is a reference just made, used instead of reading the file again when it's the one found.
    private func mediaURL(_ id: UUID, sampled: RecordingSource.File?) throws -> URL {
        var recording = try recording(id)
        if let link = recording.source.link {
            guard let name = link.mediaFile, let url = Self.owned(name, in: directory(id)), FileManager.default.fileExists(atPath: url.path) else {
                throw RecordingError.mediaMissing(recording.title)
            }
            return url
        }
        guard let file = recording.source.file else { throw RecordingError.mediaMissing(recording.source.name) }
        var stale = false
        let url = Self.locate(file, stale: &stale)
        guard let now = sampled?.path == url.path ? sampled : (try? Self.reference(url)) else { throw RecordingError.mediaMissing(recording.source.name) }
        guard now.bytes == file.bytes, abs(now.modified.timeIntervalSince(file.modified)) < 2,
              file.sampleDigest == nil || file.sampleDigest == now.sampleDigest else {
            throw RecordingError.mediaChanged(recording.source.name)
        }
        if stale || now.path != file.path {
            recording.source.file = now
            recording.source.name = url.lastPathComponent
            try? write(recording, Self.recordFile, id)
        }
        return url
    }

    /// The bookmark follows a file that was renamed or moved; the path finds one saved again in place, which gets a new
    /// identity on disk.
    private static func locate(_ file: RecordingSource.File, stale: inout Bool) -> URL {
        let resolved = (try? URL(resolvingBookmarkData: file.bookmark, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &stale))
            .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        return (resolved ?? URL(fileURLWithPath: file.path)).standardizedFileURL
    }

    /// Still so for this one, some time after a list said it.
    public func hasMediaHere(_ id: UUID) -> Bool { (try? recording(id)).map { hasMediaHere($0) } ?? false }

    /// The media can be read without fetching any of it: it's not on a server, nor only in iCloud or another cloud drive.
    private func hasMediaHere(_ recording: Recording) -> Bool {
        if let file = recording.source.file {
            var stale = false, info = stat()
            let url = Self.locate(file, stale: &stale)
            guard stat(url.path, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0,
                  (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true else { return false }
        }
        return (try? mediaURL(recording.id)) != nil
    }

    /// A reference to a person's file. Throws for a folder or something that can't be read.
    public static func reference(_ url: URL) throws -> RecordingSource.File {
        let url = url.standardizedFileURL
        let name = url.lastPathComponent
        guard url.isFileURL, let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
              values.isRegularFile == true else { throw RecordingError.notAFile(name) }
        guard FileManager.default.isReadableFile(atPath: url.path), let bookmark = try? url.bookmarkData() else { throw RecordingError.unreadable(name) }
        var file = RecordingSource.File(bookmark: bookmark, path: url.path, bytes: values.fileSize ?? 0, modified: values.contentModificationDate ?? .distantPast)
        // Catch a different take of the same length without rereading an entire movie.
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let block = 64 * 1024
        var hash = SHA256()
        for offset in [0, max(0, (file.bytes - block) / 2), max(0, file.bytes - block)] {
            try handle.seek(toOffset: UInt64(offset))
            hash.update(data: try handle.read(upToCount: block) ?? Data())
        }
        file.sampleDigest = Data(hash.finalize())
        return file
    }

    /// Reconnect a moved file. Older records only have size, modification time and duration.
    public func reconnect(_ id: UUID, to url: URL, duration: Double) throws {
        var recording = try recording(id)
        let file = try Self.reference(url)
        guard let old = recording.source.file, old.bytes == file.bytes,
              old.sampleDigest.map({ $0 == file.sampleDigest }) ?? (abs(old.modified.timeIntervalSince(file.modified)) < 2),
              recording.media.map({ abs($0.duration - duration) < 0.5 }) ?? true else { throw RecordingError.differentFile(url.lastPathComponent) }
        recording.source.file = file
        recording.source.name = url.lastPathComponent
        try write(recording, Self.recordFile, id)
    }

    // MARK: Adding and changing

    /// The recording already made from this file or link, unchanged since.
    public func existing(_ source: RecordingSource) -> Recording? {
        list().first { recording in
            if let link = source.link { return recording.source.link?.identity == link.identity }
            guard let file = source.file, let known = recording.source.file, known.bytes == file.bytes,
                  known.sampleDigest == nil || known.sampleDigest == file.sampleDigest,
                  abs(known.modified.timeIntervalSince(file.modified)) < 2 else { return false }
            // The same path, or a file that moved: what the bookmark now resolves to.
            return known.path == file.path || (try? mediaURL(recording.id, sampled: file))?.path == file.path
        }
    }

    public func add(_ recording: Recording) throws {
        try FileManager.default.createDirectory(at: directory(recording.id), withIntermediateDirectories: true)
        try write(recording, Self.recordFile, recording.id)
        exportLedger?.noteRecordingChanged(recording.id)
    }

    /// Changes a recording's record. Throws `notFound` once it was deleted, so late work can't bring it back.
    @discardableResult
    public func update(_ id: UUID, _ change: @Sendable (inout Recording) -> Void) throws -> Recording {
        var recording = try recording(id)
        change(&recording)
        recording.id = id
        try write(recording, Self.recordFile, id)
        exportLedger?.noteRecordingChanged(id)
        return recording
    }

    public func rename(_ id: UUID, to title: String) throws {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        try update(id) { $0.title = title; $0.titled = true }
    }

    /// The person's own choice of format, or none. No summary changes it after.
    public func setFormat(_ format: RecordingFormat?, of id: UUID) throws {
        try update(id) { recording in
            var categories = recording.categories ?? RecordingCategories()
            (categories.format, categories.formatEdited) = (format, true)
            recording.categories = categories
        }
    }

    /// Adds or removes one topic for the person. No summary changes the topics after.
    public func setTopic(_ topic: String, _ on: Bool, of id: UUID) throws {
        guard let topic = RecordingCategories.topic(topic, known: RecordingCategories.standardTopics + list().flatMap { $0.categories?.topics ?? [] })
        else { return }
        try update(id) { recording in
            var categories = recording.categories ?? RecordingCategories()
            if !on { categories.topics.removeAll { $0 == topic } } else if !categories.topics.contains(topic) { categories.topics.append(topic) }
            categories.topicsEdited = true
            recording.categories = categories
        }
    }

    /// Names a voice; its own label takes the name away for good, and an empty name leaves it undecided again.
    public func nameSpeaker(_ id: UUID, label: String, _ name: String) throws { try nameSpeakers(id, [label: name]) }

    /// Names several voices at once, label → name, as when two of them are the same person. People learns from it while
    /// voices in recordings are remembered.
    public func nameSpeakers(_ id: UUID, _ given: [String: String]) throws {
        _ = try recording(id)
        var names = givenNames(id)
        for (label, name) in given {
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            names[label] = name.isEmpty ? nil : name
        }
        try write(names, Self.speakersFile, id)
        exportLedger?.noteRecordingChanged(id)
        try learnVoices(id)
    }

    /// Says labels aren't a voice, or takes that back. For this recording only: the transcript stays as it was, and People
    /// hears nothing of it.
    public func markNotVoices(_ id: UUID, _ labels: [String], _ on: Bool) throws {
        _ = try recording(id)
        let marked = Set(read([String].self, Self.notVoicesFile, id) ?? [])
        try write((on ? marked.union(labels) : marked.subtracting(labels)).sorted(), Self.notVoicesFile, id)
        exportLedger?.noteRecordingChanged(id)
    }

    /// Replaces the transcript at once. The one before stays whole until then. Names, and what isn't a voice, stay only
    /// when the voices were told apart the same way, since "Speaker 2" of another pass can be someone else.
    public func save(_ transcript: RecordingTranscript, for id: UUID) throws {
        let current = try recording(id)
        if let before = read(RecordingTranscript.self, Self.transcriptFile, id), before.labels != transcript.labels {
            for file in [Self.speakersFile, Self.notVoicesFile] { try? FileManager.default.removeItem(at: directory(id).appendingPathComponent(file)) }
            try? voices?.people.forget(meetingID: VoiceSample.meetingID(ofRecording: id))
        }
        // The voiceprints were the old transcript's voices.
        try? FileManager.default.removeItem(at: directory(id).appendingPathComponent(Self.voicesFile))
        try write(transcript, Self.transcriptFile, id)
        if !current.isUnfinished { exportLedger?.noteRecordingChanged(id) }
    }

    /// Replaces the pictures a scan found with a new scan's, whose images are in `folder`. Pictures the person kept,
    /// and ones a summary shows, stay as they are; the rest get IDs after every ID used so far.
    public func replaceMoments(_ found: [RecordingMoment], imagesIn folder: URL, for id: UUID) throws {
        let current = try recording(id)
        let cited = Set((summary(id).map(Self.cited) ?? []) + earlierSummaries(id).flatMap { Self.cited($0.summary) })
        let old = moments(id)
        let kept = old.filter { $0.reason == .marked || cited.contains($0.id) }
        let added = try index(found, from: folder, beside: kept, of: id, after: old.map(\.id).max() ?? 0)
        let keep = Set((kept + added).map(\.file))
        for moment in old where !keep.contains(moment.file) { try? FileManager.default.removeItem(at: imageURL(moment, of: id)) }
        if !current.isUnfinished { exportLedger?.noteRecordingChanged(id) }
    }

    /// Adds pictures beside the ones there: one the person kept, or ones a summary looked up. Returns them with their
    /// own IDs, in the order given.
    @discardableResult
    public func addMoments(_ found: [RecordingMoment], imagesIn folder: URL, for id: UUID) throws -> [RecordingMoment] {
        let current = try recording(id)
        let old = moments(id)
        let added = try index(found, from: folder, beside: old, of: id, after: old.map(\.id).max() ?? 0)
        if !current.isUnfinished { exportLedger?.noteRecordingChanged(id) }
        return added
    }

    /// Changes one picture's text, such as after reading it again.
    public func setText(_ text: String, ofMoment momentID: Int, in id: UUID) throws {
        var all = moments(id)
        guard let index = all.firstIndex(where: { $0.id == momentID }) else { return }
        all[index].text = text
        try write(all.sorted { $0.id < $1.id }, Self.momentsFile, id)
        exportLedger?.noteRecordingChanged(id)
    }

    /// Moves new pictures' images in and saves them beside `kept`. When either fails, the images moved so far go again,
    /// and what was saved before still stands: `last` is past every ID in it.
    private func index(_ found: [RecordingMoment], from folder: URL, beside kept: [RecordingMoment], of id: UUID, after last: Int) throws -> [RecordingMoment] {
        try FileManager.default.createDirectory(at: framesDirectory(id), withIntermediateDirectories: true)
        var added: [RecordingMoment] = []
        do {
            for var moment in found {
                let source = folder.appendingPathComponent(moment.file)
                moment.id = last + added.count + 1
                // Not named by ID: another process can be giving out the same one, and neither may touch the other's image.
                moment.file = "\(UUID().uuidString).heic"
                try FileManager.default.moveItem(at: source, to: imageURL(moment, of: id))
                added.append(moment)
            }
            try write((kept + added).sorted { $0.id < $1.id }, Self.momentsFile, id)
        } catch {
            for moment in added { try? FileManager.default.removeItem(at: imageURL(moment, of: id)) }
            throw error
        }
        return added
    }

    // MARK: Voices

    /// Voices in recordings are remembered, this one has some, and their voiceprints aren't made yet, or are `outdated`.
    public func needsVoiceprints(_ id: UUID) -> Bool { transcriptForVoices(id) != nil }

    /// The transcript to make them from.
    func transcriptForVoices(_ id: UUID) -> RecordingTranscript? {
        guard remembering != nil, !hasVoiceprints(id) || isOutdated(id),
              let transcript = read(RecordingTranscript.self, Self.transcriptFile, id), !transcript.voices.isEmpty else { return nil }
        return transcript
    }

    private func hasVoiceprints(_ id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: directory(id).appendingPathComponent(Self.voicesFile).path)
    }

    /// People learned a voice here from its longest stretches, before it learned from all through a recording.
    private func isOutdated(_ id: UUID) -> Bool {
        guard let people = remembering?.people, let made = read([MeetingVoice].self, Self.voicesFile, id) else { return false }
        let old = Set(made.filter { $0.spread == nil }.map(\.label))
        return !old.isEmpty && people.people().contains { $0.samples.contains { $0.recordingID == id && old.contains($0.label) } }
    }

    /// Recordings whose voices People should learn again, once, with their media here. What it learned before holds until
    /// then, and stays when the media is gone.
    public func outdated() -> [UUID] {
        list().filter { !$0.isUnfinished && isOutdated($0.id) && hasMediaHere($0) }.map(\.id)
    }

    /// Recordings with names someone gave that People hasn't learned from, though their media is here: transcribed before
    /// their voices were remembered, and not opened since. A voice kept out of People doesn't count.
    public func unlearned() -> [UUID] {
        guard let people = remembering?.people, let declined = try? people.declined() else { return [] }
        return list().filter { recording in
            let place = VoiceSample.meetingID(ofRecording: recording.id)
            return !recording.isUnfinished
                && givenNames(recording.id).contains { PeopleStore.isLearned($0.value) && !declined.contains(PeopleStore.key(place, $0.key)) }
                && !hasVoiceprints(recording.id) && needsVoiceprints(recording.id) && hasMediaHere(recording)
        }.map(\.id)
    }

    /// Someone is being forgotten: recordings that name them and haven't been learned from mustn't bring them back.
    public func leaveOut(_ person: Person) throws {
        guard let voices else { return }
        // A recording can also call the person at this Mac "You", which People learns as them.
        let names = [person.name] + person.samples.compactMap(\.learnedAs) + (person.isMe ? [MeetingPostProcessor.microphoneLabel] : [])
        try voices.people.decline(list().flatMap { recording -> [String] in
            guard !hasVoiceprints(recording.id) else { return [] }
            return givenNames(recording.id).filter { given in names.contains { PeopleStore.sameName($0, given.value) } }
                .map { PeopleStore.key(VoiceSample.meetingID(ofRecording: recording.id), $0.key) }
        })
    }

    /// Keeps voiceprints made from `transcript`, and People learns from the voices already named. Dropped when remembering
    /// was turned off or the recording was transcribed again meanwhile.
    func save(_ made: [MeetingVoice], from transcript: RecordingTranscript, for id: UUID) throws {
        guard transcriptForVoices(id)?.createdAt == transcript.createdAt else { return }
        try write(made, Self.voicesFile, id)
        try learnVoices(id)
    }

    /// What this recording's names say about voices, in place of what they said before.
    private func learnVoices(_ id: UUID) throws {
        guard let remembering, let made = read([MeetingVoice].self, Self.voicesFile, id) else { return }
        // Not its title, which can change: People shows the recording's own.
        try remembering.people.learn(meetingID: VoiceSample.meetingID(ofRecording: id), title: "Recording", startedAt: try recording(id).addedAt,
                                     inPerson: false, voices: made, names: givenNames(id), me: nil)
    }

    /// Who this recording's voices are, going by People as it is now and never saved: only a name a person gives is.
    /// Nobody, without the yes for recordings.
    private func voicesHeard(_ id: UUID) -> RecordingVoiceHints {
        guard let store = remembering?.people else {
            (known, heard) = (nil, [:])
            return RecordingVoiceHints()
        }
        let saved = MeetingQuery.Stamp.of([store.url.lastPathComponent], in: store.url.deletingLastPathComponent())
        if known?.stamp != saved { (known, heard) = ((saved, store.people()), [:]) }
        let stamp = MeetingQuery.Stamp.of([Self.voicesFile, Self.speakersFile, Self.notVoicesFile], in: directory(id))
        if let before = heard[id], before.stamp == stamp { return before.hints }
        var hints = RecordingVoiceHints()
        if var people = known?.people, let made = read([MeetingVoice].self, Self.voicesFile, id) {
            // This recording's own samples would only match themselves.
            for index in people.indices { people[index].samples.removeAll { $0.recordingID == id } }
            let notVoices = notVoices(id)
            hints = RecordingVoiceHints(made.filter { !notVoices.contains($0.label) },
                                        given: givenNames(id).filter { !notVoices.contains($0.key) }, people: people)
        }
        heard[id] = (stamp, hints)
        return hints
    }

    /// Who the voices are or sound like, and names to pick from. People's names are there to pick from whenever Remember
    /// voices is on; comparing voices takes the yes for recordings.
    public func voiceHints(_ id: UUID) -> RecordingVoiceHints {
        var people: [Person] = [], hints = voicesHeard(id)
        if let voices, voices.enabled() {
            people = voices.people.people()
            hints.canRemember = true
            hints.remembered = remembering != nil
        }
        let given = list().filter { $0.id != id }.flatMap { givenNames($0.id).values }.filter(PeopleStore.isPersonName).sorted()
        for name in people.map(\.name) + given where !hints.people.contains(where: { PeopleStore.sameName($0, name) }) { hints.people.append(name) }
        return hints
    }

    /// Remembering voices was turned off: deletes every recording's voiceprints and what they taught People. Names stay.
    /// Every file is tried even when one fails.
    public func forgetVoices() throws {
        let stuck = list().filter { recording in
            hasVoiceprints(recording.id)
                && (try? FileManager.default.removeItem(at: directory(recording.id).appendingPathComponent(Self.voicesFile))) == nil
        }
        // With Remember voices off altogether, all of People goes, from there.
        let people = Result { if let voices, voices.enabled() { try voices.people.forgetRecordings() } }
        if !stuck.isEmpty { throw MeetingStoreError.voicesNotForgotten(stuck.map(\.title)) }
        try people.get()
    }

    // MARK: Summaries

    /// Saves a summary; the one before it goes to the earlier versions.
    public func save(_ summary: RecordingSummary, for id: UUID) throws {
        _ = try recording(id)
        if let before = self.summary(id) {
            let folder = directory(id).appendingPathComponent(Self.earlierFolder, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let kept = UUID().uuidString
            try write(before, "\(Self.earlierFolder)/\(kept).json", id)
            // The one just put away always stays: it can be an old one someone went back to.
            for old in earlierSummaries(id).filter({ $0.id != kept }).dropFirst(Self.earlierLimit - 1) {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent("\(old.id).json"))
            }
        }
        try write(summary, Self.summaryFile, id)
        exportLedger?.noteRecordingChanged(id)
    }

    /// Saves what the writer wrote and the pictures it looked up, whose images are in `folder`, in one go. It's marked
    /// as written from what's here now only when nothing but those pictures changed since `evidence`.
    func publish(_ written: RecordingSummaryWriter.Written, imagesIn folder: URL, for id: UUID) throws -> RecordingSummary {
        var summary = written.summary
        let unchanged = evidenceRevision(id) == summary.written.evidence
        let added = try addMoments(written.added, imagesIn: folder, for: id)
        summary.renumber(Dictionary(zip(written.added.map(\.id), added.map(\.id)), uniquingKeysWith: { first, _ in first }))
        if unchanged { summary.written.evidence = evidenceRevision(id) }
        try save(summary, for: id)
        return summary
    }

    /// Taken out, so no two runs share it.
    func takeUnfinished(_ id: UUID) -> RecordingSummaryKept? { unfinished.removeValue(forKey: id) }

    /// Nothing is kept for a recording deleted meanwhile.
    func keepUnfinished(_ kept: RecordingSummaryKept?, for id: UUID) {
        guard let kept, !kept.answers.isEmpty, (try? recording(id)) != nil else { return }
        unfinished[id] = kept
        if unfinished.count > 3, let other = unfinished.keys.first(where: { $0 != id }) { unfinished[other] = nil }
    }

    public struct EarlierSummary: Sendable, Identifiable, Equatable {
        public let id: String
        public let summary: RecordingSummary
    }

    /// The version `now` was written in place of, to go back to; nil when `now` was itself among the `known` earlier ones,
    /// and so was gone back to instead. `earlier` are the ones there are now.
    public static func replaced(_ before: RecordingSummary, by now: RecordingSummary, known: [EarlierSummary], earlier: [EarlierSummary]) -> EarlierSummary? {
        guard before.written != now.written, !known.contains(where: { $0.summary.written == now.written }) else { return nil }
        return earlier.first { $0.summary.written == before.written }
    }

    /// Newest first.
    public func earlierSummaries(_ id: UUID) -> [EarlierSummary] {
        let folder = directory(id).appendingPathComponent(Self.earlierFolder, isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { url in
            read(RecordingSummary.self, "\(Self.earlierFolder)/\(url.lastPathComponent)", id)
                .map { EarlierSummary(id: url.deletingPathExtension().lastPathComponent, summary: $0) }
        }
        .sorted { $0.summary.written.createdAt > $1.summary.written.createdAt }
    }

    /// Goes back to an earlier version; the current one takes its place among them.
    public func restoreSummary(_ earlier: String, for id: UUID) throws {
        guard let found = earlierSummaries(id).first(where: { $0.id == earlier }) else { throw RecordingError.notFound }
        try save(found.summary, for: id)
        // Writing again after going back starts over.
        unfinished[id] = nil
        try? FileManager.default.removeItem(at: directory(id).appendingPathComponent("\(Self.earlierFolder)/\(earlier).json"))
    }

    /// Changes the summary in place, such as taking a picture out of a chapter.
    public func editSummary(_ id: UUID, _ change: @Sendable (inout RecordingSummary) -> Void) throws {
        guard var summary = summary(id) else { return }
        change(&summary)
        try write(summary, Self.summaryFile, id)
        exportLedger?.noteRecordingChanged(id)
    }

    static func cited(_ summary: RecordingSummary) -> [Int] {
        summary.keyPoints.compactMap(\.moment) + summary.chapters.flatMap { $0.moments + $0.points.compactMap(\.moment) }
    }

    // MARK: Removing

    /// Deletes what gob.lin keeps for a recording. The person's own file isn't in the folder, so it can't go with it.
    public func delete(_ id: UUID) throws {
        let folder = directory(id)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        // What it taught about voices goes first, as for a meeting: once the folder is gone nothing points back to it.
        try voices?.people.forget(meetingID: VoiceSample.meetingID(ofRecording: id))
        try FileManager.default.removeItem(at: folder)
        heard[id] = nil
        exportLedger?.noteRecordingDeleted(id)
        unfinished[id] = nil
    }

    /// Deletes media fetched from a link, keeping everything made from it. Media that can't be deleted keeps its
    /// reference, so it can go another time.
    public func deleteFetchedMedia(_ id: UUID) throws {
        guard let name = try recording(id).source.link?.mediaFile else { return }
        if let url = Self.owned(name, in: directory(id)) {
            do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile {}
        }
        try update(id) { $0.source.link?.mediaFile = nil }
    }

    /// Check work and download dates on the store actor. The caller also knows what's open or queued.
    public func expireFetchedMedia(excluding inUse: Set<UUID>, now: Date = Date()) -> Bool {
        var changed = false
        for recording in list() where !inUse.contains(recording.id) && !recording.summary.isOpen {
            if expireFetchedMedia(recording, now: now) { changed = true }
        }
        return changed
    }

    private func expireFetchedMedia(_ recording: Recording, now: Date) -> Bool {
        guard !recording.isUnfinished, let link = recording.source.link, link.mediaFile != nil,
              now.timeIntervalSince(link.fetchedAt ?? recording.addedAt) >= Self.fetchedMediaRetention else { return false }
        return (try? deleteFetchedMedia(recording.id)) != nil
    }

    /// Once at launch: work a quit cut short waits again, and expired downloads go. Returns why voiceprints
    /// that should be gone couldn't be deleted.
    @discardableResult
    public func recover(now: Date = Date()) -> (any Error)? {
        // What work still wrote after its recording was deleted, when a quit came before that could go too.
        for folder in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where UUID(uuidString: folder.lastPathComponent) != nil && !FileManager.default.fileExists(atPath: folder.appendingPathComponent(Self.recordFile).path) {
            try? FileManager.default.removeItem(at: folder)
        }
        // Remembering voices was turned off, but a quit came before every voiceprint was gone.
        var failure: (any Error)?
        if voices != nil, remembering == nil { do { try forgetVoices() } catch { failure = error } }
        for recording in list() {
            if RecordingStage.allCases.contains(where: { recording[$0].status == .running }) {
                _ = try? update(recording.id) { recording in
                    for stage in RecordingStage.allCases where recording[stage].status == .running {
                        // A summary sends things out, so it never starts again by itself.
                        recording[stage] = stage == .summary ? RecordingWork(.failed, message: "I was still writing this when gob.lin quit.") : RecordingWork(.waiting)
                    }
                }
            }
            _ = expireFetchedMedia(recording, now: now)
            // Anything half written: downloads, scans and summaries that never finished.
            for folder in [scratch(recording.id), summaryScratch(recording.id)] { try? FileManager.default.removeItem(at: folder) }
        }
        return failure
    }

    /// A folder for work in progress, inside the recording's own so finishing is a rename on one disk, and deleting the
    /// recording takes it along. Emptied at launch.
    public nonisolated func scratch(_ id: UUID) -> URL { directory(id).appendingPathComponent("working", isDirectory: true) }

    /// The same for summaries, which can be written while the worker is on another stage. Each run has a folder in it.
    nonisolated func summaryScratch(_ id: UUID) -> URL { directory(id).appendingPathComponent("summarizing", isDirectory: true) }

    // MARK: Export

    /// The recording as Markdown: front matter, the summary, then the transcript.
    public func markdown(_ id: UUID, summary includesSummary: Bool = true, transcript includesTranscript: Bool = true) throws -> String {
        let recording = try recording(id)
        let transcript = transcript(id), notVoices = notVoices(id)
        let summary = includesSummary ? summary(id).map { RecordingSummaryMarkdown.export($0, moments: moments(id), names: speakerNames(id)) } : nil
        let turns = includesTranscript ? transcript?.turns ?? [] : []
        if !includesTranscript { return ["# \(RecordingSummaryMarkdown.plain(recording.title))", summary].compactMap { $0 }.joined(separator: "\n\n") + "\n" }
        // Without speech, what was on screen is what there is to read, as on the page.
        let shown = turns.isEmpty ? RecordingPlainText.shown(moments(id)).map { "- [\(WordAssembly.timestamp($0.at))] \(RecordingSummaryMarkdown.plain($0.text))" } : []
        let notes = [summary, shown.isEmpty ? nil : "## On screen\n\n" + shown.joined(separator: "\n")].compactMap { $0 }.joined(separator: "\n\n")
        return MeetingMarkdown.export(title: recording.title, date: recording.addedAt, duration: recording.media?.duration ?? 0,
                                      app: recording.source.link?.page.absoluteString ?? recording.source.name, participants: [],
                                      speakers: transcript.map { transcript in
                                          transcript.showsSpeakers ? transcript.labels.filter { !notVoices.contains($0) }.map { speakerNames(id)[$0] ?? $0 } : []
                                      } ?? [], turns: turns, notes: notes)
    }

    // MARK: Files

    /// Only the downloaded file, never a sibling like the transcript or the frames folder.
    private static func owned(_ name: String, in directory: URL) -> URL? {
        guard name.hasPrefix("media."), !name.contains("/") else { return nil }
        return directory.appendingPathComponent(name)
    }

    /// Dates keep their fractions of a second: files dropped together are told apart, and listed, by them.
    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder.pretty
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }
    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    private nonisolated func read<Value: Decodable>(_ type: Value.Type, _ file: String, _ id: UUID) -> Value? {
        (try? Data(contentsOf: directory(id).appendingPathComponent(file))).flatMap { try? Self.decoder.decode(type, from: $0) }
    }

    private func write(_ value: some Encodable, _ file: String, _ id: UUID) throws {
        guard FileManager.default.fileExists(atPath: directory(id).path) else { throw RecordingError.notFound }
        do { try Self.encoder.encode(value).write(to: directory(id).appendingPathComponent(file), options: .atomic) }
        catch CocoaError.fileWriteOutOfSpace { throw RecordingError.noSpace }
    }
}
