import Foundation
import Testing
@testable import GoblinMeetings

/// A finished meeting with every file its list row is made from, titled from its notes.
private func fullMeeting(in root: URL, name: String = "2027-01-15 080000 Zoom Meeting") throws -> URL {
    let directory = try Fixtures.meeting(in: root, name: name, title: "Zoom Meeting")
    try write([turn("Zoe"), turn("Ava")], MeetingStorage.transcriptFile, directory)
    try write(MeetingParticipants(all: ["Zoe", "Ava"]), MeetingStorage.participantsFile, directory)
    try Data(report(["Zoe": 4, "Ava": 9]).utf8).write(to: directory.appendingPathComponent(MeetingStorage.reportFile))
    try MeetingScreens.save([screen(1)], to: directory)
    try write(notes("Kestral pricing", fixes: [fix("Kestral", "Kestrel")]), MeetingNotesFile.notesFile, directory)
    try write([fix("pricing", "Pricing")], MeetingCorrections.file, directory)
    var metadata = MeetingMetadata()
    metadata.starred = true
    try metadata.write(directory)
    return directory
}

private func write(_ value: some Encodable, _ file: String, _ directory: URL) throws {
    try JSONEncoder.pretty.encode(value).write(to: directory.appendingPathComponent(file), options: .atomic)
}

private func turn(_ speaker: String) -> TranscriptTurn { TranscriptTurn(speaker: speaker, track: .system, start: 0, end: 1, text: "Hi") }

private func screen(_ id: Int) -> MeetingScreen {
    MeetingScreen(id: id, file: MeetingScreen.fileName(for: id), spans: [], sharer: nil, source: nil, width: 1, height: 1)
}

private func fix(_ heard: String, _ meant: String) -> MeetingNotes.SpellingFix { .init(heard: heard, meant: meant, count: 1, kind: .applied) }

private func notes(_ title: String?, fixes: [MeetingNotes.SpellingFix]) -> MeetingNotes {
    MeetingNotes(title: title, summary: "Kestral", decisions: [], actionItems: [], sections: [], marks: [], fixes: fixes, speakers: [:],
                 written: .init(tool: nil, model: nil, effort: nil, template: .auto, style: .concise, createdAt: Date(timeIntervalSince1970: 0),
                                seconds: 0, transcriptHash: "", promptVersion: 1))
}

private func report(_ speakers: [String: Double]) -> String {
    let speakers = speakers.map { "\"\($0.key)\": \($0.value)" }.joined(separator: ", ")
    return #"{"preset": "offline", "systemSeconds": 1, "diarizeSeconds": 1, "modelLoadSeconds": 1, "echoSegmentsDropped": 0, "#
        + #""dictationSegmentsDropped": 0, "mutedSegmentsDropped": 0, "turns": 2, "speakers": {\#(speakers)}}"#
}

/// The list of a store that has read nothing yet: what the folders say now.
private func fresh(_ root: URL) async -> [MeetingSummary] { await MeetingStore(root: root).list() }

/// Another program's edit of one file, and what it does to the row.
struct OutsideEdit: Sendable, CustomTestStringConvertible {
    var file: String
    var edit: @Sendable (URL) throws -> Void
    var shows: @Sendable (MeetingSummary) -> Bool
    var testDescription: String { file }

    static let all: [OutsideEdit] = [
        .init(file: MeetingStorage.sessionFile, edit: { directory in
            var session = try #require(MeetingStore.session(directory))
            session.source = "Webex"
            try write(session, MeetingStorage.sessionFile, directory)
        }, shows: { $0.source == "Webex" }),
        .init(file: MeetingStorage.metadataFile, edit: { directory in
            var metadata = MeetingMetadata.read(directory)
            metadata.title = "Typed"
            try metadata.write(directory)
        }, shows: { $0.title == "Typed" && $0.starred }),
        .init(file: MeetingStorage.transcriptFile, edit: { try Data("[".utf8).write(to: $0.appendingPathComponent(MeetingStorage.transcriptFile)) },
              shows: { $0.state == .failed && $0.failure == MeetingStore.unreadableTranscript }),
        .init(file: MeetingStorage.reportFile, edit: {
            try Data(report(["Zoe": 2, "Ben": 7]).utf8).write(to: $0.appendingPathComponent(MeetingStorage.reportFile))
        }, shows: { $0.speakers == ["Ben", "Zoe"] }),
        .init(file: MeetingStorage.participantsFile, edit: { try write(MeetingParticipants(all: ["Ben"]), MeetingStorage.participantsFile, $0) },
              shows: { $0.participants == ["Ben"] }),
        .init(file: MeetingScreens.indexFile, edit: { try MeetingScreens.save([screen(1), screen(2)], to: $0) }, shows: { $0.screens == 2 }),
        .init(file: MeetingNotesFile.notesFile, edit: { try write(notes("Roadmap", fixes: []), MeetingNotesFile.notesFile, $0) },
              shows: { $0.title == "Roadmap" }),
        .init(file: MeetingCorrections.file, edit: { try write([fix("Kestral", "Castrol")], MeetingCorrections.file, $0) },
              shows: { $0.title == "Castrol pricing" }),
        .init(file: "both audio files", edit: { directory in
            for track in MeetingTrack.allCases {
                try FileManager.default.removeItem(at: directory.appendingPathComponent(MeetingStorage.audioFile(track)))
            }
        }, shows: { !$0.hasAudio && !$0.recordedElsewhere }),
        .init(file: MeetingStorage.segmentsFile, edit: { directory in
            for file in [MeetingStorage.segmentsFile] + MeetingTrack.allCases.map(MeetingStorage.audioFile) {
                try FileManager.default.removeItem(at: directory.appendingPathComponent(file))
            }
        }, shows: { $0.recordedElsewhere }),
    ]
}

@Test(arguments: OutsideEdit.all)
func aFileChangedOutsideTheStoreShowsInTheNextList(_ outside: OutsideEdit) async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try fullMeeting(in: root)
    let store = MeetingStore(root: root)
    let before = try #require(await store.list().first)
    #expect(before.title == "Kestrel Pricing" && before.speakers == ["Ava", "Zoe"] && before.state == .ready && !outside.shows(before))
    #expect(await store.known[before.id]?.row != nil)
    #expect(await store.list() == [before])

    try outside.edit(directory)
    let after = await store.list()
    #expect(outside.shows(try #require(after.first)))
    #expect(after == (await fresh(root)))
}

/// Whatever is in the folder, not a list kept here. A file whose loss alone leaves the row as it was (one audio track,
/// the live lines) is only checked to do that.
@Test func theListMatchesTheFolderWithEachFileTakenAwayAndPutBack() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try fullMeeting(in: root)
    let store = MeetingStore(root: root)
    let before = await store.list()
    var mattered: Set<String> = []
    for file in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
        let url = directory.appendingPathComponent(file), away = root.appendingPathComponent(file)
        try FileManager.default.moveItem(at: url, to: away)
        let without = await store.list()
        #expect(without == (await fresh(root)), "\(file) gone")
        if without != before { mattered.insert(file) }
        try FileManager.default.moveItem(at: away, to: url)
        #expect(await store.list() == before, "\(file) back")
    }
    #expect(mattered.isSuperset(of: [MeetingStorage.sessionFile, MeetingStorage.metadataFile, MeetingStorage.transcriptFile, MeetingStorage.reportFile,
                                     MeetingStorage.participantsFile, MeetingScreens.indexFile, MeetingNotesFile.notesFile, MeetingCorrections.file]))
}

@Test func anEditThatKeepsSizeAndDateIsSeen() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try fullMeeting(in: root)
    let url = directory.appendingPathComponent(MeetingStorage.participantsFile)
    let store = MeetingStore(root: root)
    #expect(await store.list().first?.participants == ["Zoe", "Ava"])
    // To the nanosecond, which a `Date` can round: only the change time and the inode are left to tell by.
    func look(_ url: URL) throws -> stat {
        var info = stat()
        try #require(lstat(url.path, &info) == 0)
        return info
    }
    func putDateBack(_ url: URL, from info: stat) throws {
        try #require(utimensat(AT_FDCWD, url.path, [info.st_atimespec, info.st_mtimespec], 0) == 0)
    }
    func sameSizeAndDate(_ a: stat, _ b: stat) -> Bool {
        a.st_size == b.st_size && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
    }
    let first = try look(url)
    let original = try String(contentsOf: url, encoding: .utf8)

    // In place, then the date put back.
    let handle = try FileHandle(forWritingTo: url)
    try handle.write(contentsOf: Data(original.replacingOccurrences(of: "Zoe", with: "Zac").utf8))
    try handle.close()
    try putDateBack(url, from: first)
    let edited = try look(url)
    #expect(sameSizeAndDate(edited, first) && edited.st_ino == first.st_ino)
    #expect(await store.list().first?.participants == ["Zac", "Ava"])

    // Replaced whole by a file with an old date, as a restored backup or another device's copy is.
    let other = root.appendingPathComponent("incoming")
    try Data(original.replacingOccurrences(of: "Zoe", with: "Zed").utf8).write(to: other)
    try putDateBack(other, from: first)
    try #require(rename(other.path, url.path) == 0)
    let replaced = try look(url)
    #expect(sameSizeAndDate(replaced, first) && replaced.st_ino != first.st_ino)
    #expect(await store.list().first?.participants == ["Zed", "Ava"])
}

@Test func onlySettledFilesAreTrustedToStayTheSame() async throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func stamp(_ changed: Int64, isLink: Bool = false) -> MeetingFolderFiles.Stamp {
        .init(inode: 1, size: 1, modified: changed, changed: changed, isLink: isLink)
    }
    #expect(stamp(1_799_999_999_123_456_789).isSettled(at: now))
    // Whole seconds: another write in the same one would look the same.
    #expect(!stamp(1_799_999_999_000_000_000).isSettled(at: now))
    #expect(stamp(1_799_999_990_000_000_000).isSettled(at: now))
    #expect(!stamp(1_799_999_990_123_456_789, isLink: true).isSettled(at: now))

    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try fullMeeting(in: root)
    let files = MeetingFolderFiles(directory)
    #expect(files.data(MeetingStorage.sessionFile) != nil && files.data("missing") == nil && files.isKeepable)
    // There but unreadable: it may read next time without having changed.
    try FileManager.default.createDirectory(at: directory.appendingPathComponent("folder"), withIntermediateDirectories: true)
    #expect(files.data("folder") == nil && !files.isKeepable)
    let live = MeetingFolderFiles(directory)
    _ = live.recentlyWritten()
    #expect(!live.isKeepable)
}

@Test func recordingAndUnfinishedMeetingsAreReadEveryTime() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try fullMeeting(in: root)
    let id = directory.lastPathComponent
    let store = MeetingStore(root: root)
    #expect(await store.list().first?.state == .ready)
    await store.setRecording(id, true)
    #expect(await store.list().first?.state == .recording)
    #expect(await store.known[id]?.row == nil)
    await store.setRecording(id, false)
    #expect(await store.list().first?.state == .ready)

    // No end time: recording while its files are fresh, interrupted once they aren't. The fixture backdates them, in
    // place of waiting out `liveWriteWindow`.
    let live = try Fixtures.meeting(in: root, name: "2027-01-17 090000 Live", ended: false)
    #expect(try await store.summary(live.lastPathComponent).state == .recording)
    #expect(await store.known[live.lastPathComponent]?.row == nil)
    try Fixtures.age(live)
    #expect(try await store.summary(live.lastPathComponent).state == .interrupted)
    #expect(await store.known[live.lastPathComponent]?.row == nil)
}

@Test func aMeetingThatIsGoneIsForgotten() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let kept = try fullMeeting(in: root), gone = try fullMeeting(in: root, name: "2027-01-16 080000 Zoom Meeting")
    let store = MeetingStore(root: root)
    #expect(await store.list().count == 2)
    #expect(await Set(store.known.keys) == [kept.lastPathComponent, gone.lastPathComponent])
    let away = root.appendingPathComponent(".away")
    try FileManager.default.moveItem(at: gone, to: away)
    #expect(await store.list().map(\.id) == [kept.lastPathComponent])
    #expect(await Set(store.known.keys) == [kept.lastPathComponent])
    // Renamed in Finder: the row follows the folder.
    let renamed = root.appendingPathComponent("2027-01-16 080000 Renamed")
    try FileManager.default.moveItem(at: away, to: renamed)
    #expect(await store.list() == (await fresh(root)))
    #expect(await store.list().first?.id == renamed.lastPathComponent)
}

@Test func theTitleAloneIsCorrectedAsItIsWithTheWholeNotes() throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try fullMeeting(in: root)
    var dismissed = fix("Kestral", "Nope")
    dismissed.dismissed = true
    // Chains, fixes that feed each other, a fix inside another's result, capitals alone, digits, and letters that fold.
    let fixes = [fix("Alex", "Alex Kim"), fix("Kim", "Kimberly"), fix("Kimberly", "Kimberley"), fix("Bora", "Bora Bora"), fix("goblin", "Goblin"),
                 fix("Notion AI", "Notion"), fix("0", "zero"), fix("Strasse", "Straße"), fix("Jose", "José"), dismissed]
    let titles = [nil, "", "Alex and Kim", "Bora with goblin", "Notion AI 0 zero", "STRASSE Straße", "Jose\u{301} Jose", "$1 \\ Kestral", "🦉 Alex Kim"]
    for title in titles {
        for corrections in [[], [fix("Kestral", "Kestrel")], [fix("alex", "Alexa"), fix("0", "nought")]] {
            try write(notes(title, fixes: fixes), MeetingNotesFile.notesFile, directory)
            try MeetingCorrections.write(corrections, to: directory)
            let alone = MeetingNotesFile.title { try? Data(contentsOf: directory.appendingPathComponent($0)) }
            #expect(alone == MeetingNotesFile.read(directory)?.title)
        }
    }
}
