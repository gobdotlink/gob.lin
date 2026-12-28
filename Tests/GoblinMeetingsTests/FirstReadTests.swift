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
