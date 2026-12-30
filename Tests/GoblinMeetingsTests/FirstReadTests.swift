import Foundation
import Testing
@testable import GoblinMeetings

// The first list and the first search read every meeting: without the words' times, several at once, and plain English
// split into words without the system. None of it may show in what they find.

private func words(_ text: String, _ found: [SearchScorer.Word]?) -> [String]? { found?.map { "\(text[$0.range])|\($0.normalized)|\($0.stem)" } }

@Test(arguments: [
    "So we shipped the deploys on Friday, didn't we? (Sam's idea - not mine!)", "It's 5 or 12 people; the rest said: \"no\".\nThen we left",
    "well-known co-founders", "rock 'n' roll y'all", "don't", "what", "Dov'e l'amico dell'uomo che parla con tutti", "  -- ' . ,  ", "one ' two '' three", "",
    String(repeating: "and then we talked about pricing, ", count: 3_000), String(repeating: "a", count: 20_000),
])
func plainEnglishSplitsAsTheSystemDoes(_ text: String) {
    #expect(SearchScorer.plainWords(text) != nil)
    #expect(words(text, SearchScorer.plainWords(text)) == words(text, SearchScorer.systemWords(text)))
}

@Test(arguments: [
    "see you at 5pm on the third floor", "it's 5pm", "isn't it?", "ma'am?", "do it?", "why?", "about 3.14 or so", "1,000 people", "at 10:30 sharp", "e.g. the roadmap", "the end.Then we left",
    "a:b", "one;two", "5'6 tall", "snake_case names", "a@b.com wrote", "see https://example.com/a-b?c=d", "50% of $20 & more", "tabs\tand\r\nlines",
    "it’s “curly”", "café résumé naïve", "cafe\u{301} re\u{301}sume\u{301}", "İstanbul ﬁne", "ship it 👍 👨‍👩‍👧", "日本語を話します", "ฉันรักภาษาไทย", "한국어 회의", "the 日本 office ไทย team",
    "zero\u{200B}width and\u{A0}no-break", "soft\u{AD}hyphen", "\0",
])
func anythingElseIsLeftToTheSystem(_ text: String) {
    #expect(SearchScorer.plainWords(text) == nil)
    #expect(words(text, SearchScorer.words(text)) == words(text, SearchScorer.systemWords(text)))
}

private func write(_ json: String, _ directory: URL) throws {
    try Data(json.utf8).write(to: directory.appendingPathComponent(MeetingStorage.transcriptFile), options: .atomic)
}

private func transcript(_ text: String, words: String = #""words": [{"text": "Hi", "start": 0, "end": 1}]"#) -> String {
    #"[{"id": "\#(UUID().uuidString)", "speaker": "Ava", "track": "system", "start": 0, "end": 1, "text": "\#(text)", \#(words)}]"#
}

@Test func aTranscriptWithoutItsWordTimesCannotBeSaved() {
    #expect(!(SpokenTurn.self is any Encodable.Type))
}

@Test(arguments: ["[", "", "{}", transcript("kestrel").replacingOccurrences(of: "\"text\": \"kestrel\"", with: "\"txet\": \"kestrel\""),
                  transcript("kestrel", words: #""spoken": 1"#), transcript("kestrel", words: #""words": null"#), String(transcript("kestrel").dropLast(20))])
func aDamagedTranscriptIsStillDamaged(_ json: String) async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try write(json, try Fixtures.meeting(in: root, name: "2027-01-15 080000 Zoom Meeting"))
    let row = try #require(await MeetingStore(root: root).list().first)
    #expect(row.state == .failed && row.failure == MeetingStore.unreadableTranscript)
    #expect(try await MeetingQuery(root: root).search(.init(query: "kestrel")).hasPrefix("Nothing"))
}

@Test func onlyTheWordTimesDamagedStillReadsAndOpeningItOffersTryAgain() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try write(transcript("kestrel", words: #""words": [{"text": "kestrel", "stbrt": 0, "end": 1}]"#), try Fixtures.meeting(in: root, name: "2027-01-15 080000 Zoom Meeting"))
    #expect(try await MeetingQuery(root: root).search(.init(query: "kestrel")).contains("**kestrel**"))
    let store = MeetingStore(root: root)
    let id = try #require(await store.list().first { $0.state == .ready }).id
    #expect(try await store.detail(id).summary.failure == MeetingStore.unreadableTranscript)
    #expect(await store.list().map(\.state) == [.failed])
}

@Test func manyMeetingsReadAtOnceAreEachTheirOwn() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    for day in 10..<40 {
        let directory = try Fixtures.meeting(in: root, name: "2027-01-\(day) 080000 Zoom Meeting", title: "Meeting \(day)",
                                             startedAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(day % 7) * 86_400), seconds: 1)
        try write(day % 5 == 0 ? "[" : transcript("kestrel number \(day)"), directory)
    }
    let store = MeetingStore(root: root), list = await store.list()
    var alone: [MeetingSummary] = []
    for row in list {
        var summary = try await MeetingStore(root: root).summary(row.id)
        summary.directory = row.directory // the same folder, spelled as it was asked for
        alone.append(summary)
    }
    #expect(list.count == 30 && list == alone)
    #expect(list == list.sorted { ($0.startedAt, $0.id) > ($1.startedAt, $1.id) })
    #expect(await Set(store.known.keys) == Set(list.map(\.id)))
    #expect(await store.list() == list)

    var options = MeetingQuery.SearchOptions(query: "kestrel")
    options.limit = 50
    let query = MeetingQuery(root: root), found = try await query.search(options)
    let expected = list.filter { $0.state == .ready }.map { "   meeting_id: \($0.id)" }
    #expect(found.components(separatedBy: "\n").filter { $0.hasPrefix("   meeting_id") } == expected)
    // Gone or changed since: seen, as without anything read ahead.
    try FileManager.default.removeItem(at: root.appendingPathComponent(list[0].id))
    let changed = try #require(list.last { $0.state == .ready })
    try write(transcript("osprey"), changed.directory)
    #expect(try await query.search(options).contains("in \(expected.count - (list[0].state == .ready ? 2 : 1)) meetings match"))
    #expect(try await query.search(.init(query: "osprey")).contains(changed.id))
}

@Test func aCancelledSearchStopsAndTheNextOneFindsEverything() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    for day in 10..<22 { try write(transcript("kestrel"), try Fixtures.meeting(in: root, name: "2027-01-\(day) 080000 Zoom Meeting", seconds: 1)) }
    let query = MeetingQuery(root: root)
    let cancelled = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await query.search(.init(query: "kestrel"))
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    #expect(try await query.search(.init(query: "kestrel")).hasPrefix("12 passages in 12 meetings"))
}

@Test func meetingsReadBeforeAnythingIsAskedLetACallGoFirst() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    for number in 100..<200 { try write(transcript("kestrel"), try Fixtures.meeting(in: root, name: "2027-01-15 080000 Meeting \(number)", seconds: 1)) }
    // A few tries, as a busy Mac can keep this test waiting until everything is read.
    for _ in 0..<20 {
        let query = MeetingQuery(root: root)
        async let warming: Void = query.warm()
        var read = 0
        while read == 0 { read = await query.cache.count }
        await warming
        #expect(await query.cache.count == 100)
        if read < 100 { return }
    }
    Issue.record("Every call waited for all the meetings to be read.")
}

@Test func whatChangesWhileMeetingsAreReadAheadIsSeen() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    var folders: [URL] = []
    for number in 100..<160 {
        folders.append(try Fixtures.meeting(in: root, name: "2027-01-15 080000 Meeting \(number)", seconds: 1))
        try write(transcript("kestrel \(number)"), folders[number - 100])
    }
    let query = MeetingQuery(root: root)
    async let warming: Void = query.warm()
    for round in 0..<10 {
        try FileManager.default.removeItem(at: folders.remove(at: round * 3))
        try write(transcript("osprey number \(round)"), folders[round * 4])
        folders.append(try Fixtures.meeting(in: root, name: "2027-01-16 080000 Added \(round)", seconds: 1))
        try write(transcript("kestrel added"), folders[folders.count - 1])
        let fresh = MeetingQuery(root: root)
        #expect(await query.listMeetings(.init()) == fresh.listMeetings(.init()))
        for word in ["kestrel", "osprey"] { #expect(try await query.search(.init(query: word)) == fresh.search(.init(query: word))) }
    }
    await warming
    #expect(await query.listMeetings(.init()) == MeetingQuery(root: root).listMeetings(.init()))
    #expect(await Set(query.cache.keys) == Set(folders.map(\.lastPathComponent)))
}

// Recordings: the same, read beside the store while it saves.

private func recordingTurn(_ index: Int, _ text: String, _ label: String? = nil) -> TranscriptTurn {
    TranscriptTurn(speaker: "Speaker \(index % 3 + 1)", label: label, track: .system, start: Double(index), end: Double(index) + 0.5, text: text,
                   words: text.split(separator: " ").map { TranscriptWord(text: String($0), start: Double(index), end: Double(index) + 0.1) })
}

private func newRecording(_ store: RecordingStore, _ title: String, _ turns: [TranscriptTurn]) async throws -> UUID {
    let recording = Recording(title: title, source: RecordingSource(name: "\(title).mp4"))
    try await store.add(recording)
    try await store.save(RecordingTranscript(turns: turns, engine: "scripted", hasWordTimes: true), for: recording.id)
    return recording.id
}

private func library(_ root: URL, _ store: RecordingStore) -> LibrarySearch {
    LibrarySearch(meetings: MeetingStore(root: root.appendingPathComponent("Meetings")), recordings: store)
}

/// Changes a saved transcript.json by its keys.
private func edit(_ id: UUID, _ store: RecordingStore, _ change: (inout [String: Any]) -> Void) throws {
    let file = store.directory(id).appendingPathComponent(RecordingStore.transcriptFile)
    var saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    change(&saved)
    try JSONSerialization.data(withJSONObject: saved).write(to: file, options: .atomic)
}

@Test func aRecordingWithoutItsWordTimesSaysTheSameAndCannotBeSaved() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = RecordingStore(root: root.appendingPathComponent("Recordings"))
    let said = ["", "kestrel e\u{301}clair", "日本語を話します 👨‍👩‍👧", "\u{0}\"\\\n\u{202E}"]
    let id = try await newRecording(store, "Odd", said.enumerated().map { recordingTurn($0.offset, $0.element, $0.offset == 1 ? "Speaker 9" : nil) })
    // An older version knew nothing of some of it, and a newer one adds more.
    let older = try await newRecording(store, "Older", said.enumerated().map { recordingTurn($0.offset, $0.element) })
    try edit(older, store) { saved in
        saved["missingNote"] = nil
        saved["speakersNote"] = nil
        saved["added"] = [1]
    }
    let empty = try await newRecording(store, "Empty", [])
    for id in [id, older, empty] {
        let full = try #require(await store.transcript(id)), spoken = try #require(store.spoken(id))
        #expect(spoken.turns.map(\.text) == full.turns.map(\.text) && spoken.turns.map { $0.label ?? $0.speaker } == full.turns.map(\.label))
        #expect(spoken.turns.map(\.start) == full.turns.map(\.start) && spoken.turns.map(\.end) == full.turns.map(\.end))
    }
    #expect(!(SpokenRecording.self is any Encodable.Type))
}

@Test func aDamagedRecordingIsStillDamagedAndOneWithOnlyItsWordTimesDamagedIsFound() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = RecordingStore(root: root.appendingPathComponent("Recordings")), library = library(root, store)
    func turns(_ change: @escaping (inout [String: Any]) -> Void) -> (inout [String: Any]) -> Void {
        { saved in saved["turns"] = (saved["turns"] as? [[String: Any]] ?? []).map { turn in var turn = turn; change(&turn); return turn } }
    }
    let damages: [(inout [String: Any]) -> Void] = [{ $0["engine"] = nil }, { $0["createdAt"] = "today" }, { $0["missingNote"] = 1 }, { $0["turns"] = nil },
                                                   turns { $0["words"] = nil }, turns { $0["words"] = "none" }, turns { $0["text"] = 5 }, turns { $0["id"] = "x" }]
    for (index, damage) in damages.enumerated() {
        let id = try await newRecording(store, "Damaged \(index)", [recordingTurn(0, "the kestrel")])
        try edit(id, store, damage)
        #expect(await store.transcript(id) == nil && store.spoken(id) == nil)
    }
    let cut = try await newRecording(store, "Cut", [recordingTurn(0, "the kestrel")])
    let file = store.directory(cut).appendingPathComponent(RecordingStore.transcriptFile)
    try Data(contentsOf: file).dropLast(20).write(to: file)
    await library.refresh(meetings: false)
    #expect(await library.search("kestrel").isEmpty)

    // As a meeting's: its words are whole, so they're found.
    let times = try await newRecording(store, "Times", [recordingTurn(0, "the kestrel")])
    try edit(times, store, turns { $0["words"] = [["text": "the", "stbrt": 0]] })
    await library.refresh(meetings: false)
    #expect(await library.search("kestrel").map(\.id) == [.recording(times)])
}

@Test func recordingsChangedWhileTheyAreReadAreWholeAndUpToDateAfter() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = RecordingStore(root: root.appendingPathComponent("Recordings")), library = library(root, store)
    @Sendable func turns(_ version: String) -> [TranscriptTurn] { (0..<60).map { recordingTurn($0, "kestrel \(version) " + String(repeating: "and so on ", count: 20)) } }
    var ids: [UUID] = []
    for index in 0..<12 { ids.append(try await newRecording(store, "Recording \(index)", turns("first"))) }
    let stays = Set(ids.dropFirst().map(LibraryItemID.recording)), all = ids
    let changing = Task {
        for round in 0..<15 {
            for (index, id) in all.enumerated().dropFirst() {
                switch (index + round) % 4 {
                case 0: try await store.save(RecordingTranscript(turns: turns("round\(round)"), engine: "scripted", hasWordTimes: true), for: id)
                case 1: try await store.nameSpeaker(id, label: "Speaker 1", "Person \(round)")
                case 2: try await store.rename(id, to: "Renamed \(round)")
                default: try await store.markNotVoices(id, ["Speaker 2"], round % 2 == 0)
                }
            }
            if round == 4 { try await store.delete(all[0]) }
            if round % 5 == 0 { _ = try await newRecording(store, "Imported \(round)", turns("imported")) }
        }
    }
    for _ in 0..<8 {
        await library.refresh(meetings: false)
        let found = await library.search("kestrel")
        #expect(found.allSatisfy { $0.placeCount == 60 } && stays.isSubset(of: found.map(\.id)))
    }
    try await changing.value
    await library.refresh(meetings: false)
    let fresh = GoblinMeetingsTests.library(root, store)
    await fresh.refresh(meetings: false)
    for query in ["kestrel", "round14", "round11", "first", "imported", "Person 14", "Renamed 12"] {
        let found = await library.search(query), expected = await fresh.search(query)
        #expect(found == expected, "\(query)")
    }
    let left = await library.search("kestrel").map(\.id)
    #expect(left.count == 14 && !left.contains(.recording(ids[0])))
}
