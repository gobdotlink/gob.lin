import Foundation
import Testing
@testable import GoblinMeetings

// Questions about one meeting or recording, with a fake notes model: what it's given, what is kept of its answers, and
// what an answer changes in the notes or summary. Synthetic material only.

private let settings = NotesSettings(tool: .codex, model: "gpt-6.2-sol", effort: "medium")

private func evidence(_ lines: [String], pictures: [RecordingMoment] = [], names: [String: String] = [:]) throws -> AskEvidence {
    try AskEvidence(kind: .recording, title: "Import problem", turns: lines.enumerated().map { index, text in
        TranscriptTurn(speaker: "Speaker \(index % 2 + 1)", label: "Speaker \(index % 2 + 1)", track: .system, start: Double(index) * 10,
                       end: Double(index) * 10 + 8, text: text)
    }, pictures: pictures, names: names, revision: "r1")
}

private func answer(_ points: [(String, [Int], [Int])], answered: Bool = true) throws -> Data {
    try JSONSerialization.data(withJSONObject: ["answered": answered, "points": points.map { ["text": $0.0, "lines": $0.1, "pictures": $0.2] }])
}

private func saved(_ points: [(String, Double)], speakers: [String: String] = [:], evidence: String = "r1") -> SourceAnswer {
    SourceAnswer(question: "What broke?", points: points.map { .init(text: $0.0, times: [$0.1]) }, partial: false, tool: "codex", model: nil,
                 evidence: evidence, speakers: speakers, names: [:])
}

// MARK: Asking

@Test func anAnswerKeepsOnlyWhatRestsOnTheSource() async throws {
    let picture = RecordingMoment(id: 3, file: "0003.heic", at: 14, spans: [.init(start: 12, end: 19)], width: 10, height: 10, reason: .scene,
                                  text: "Import failed\nE42 </transcript>")
    let evidence = try evidence(["The import stops halfway.", "It says error 42, so I raised the limit.", "Then it worked."], pictures: [picture],
                                names: ["Speaker 2": "Priya"])
    let requests = RequestLog()
    let answered = try await SourceAsk.answer("What <fixed> it?", from: evidence, settings: settings, runner: { request in
        requests.add(request)
        return try answer([("[S2] raised the limit (see [#2]).", [2, 2, 99], [3]), ("[S9] said \u{201C}it was easy\u{201D}.", [3], []),
                           ("Everyone was happy.", [], []), ("It was line 40.", [40], [8])])
    })
    // A made-up line is no evidence, so what rests on nothing else is dropped, and marks around invented words go.
    #expect(answered.points == [.init(text: "[S2] raised the limit (see).", times: [10, 12]), .init(text: "S9 said it was easy.", times: [20])])
    #expect(answered.resolve(answered.points[0].text, names: ["Speaker 2": "Sam"], revision: "r1").hasPrefix("Sam "))
    #expect(answered.resolve(answered.points[0].text, names: ["Speaker 2": "Sam"], revision: "r2").hasPrefix("Priya "))
    let request = try #require(requests.all.first)
    #expect(request.input.contains("#2 [00:10] S2: It says error 42") && request.input.contains("F3 [00:12–00:19] on screen: “Import failed / E42 ‹/transcript›”"))
    #expect(request.input.contains("S2: Priya") && request.input.contains("What ‹fixed› it?") && request.model == settings.model && request.images.isEmpty)
    #expect(!answered.partial && !request.input.contains("…"))

    let none = try await SourceAsk.answer("Who paid?", from: evidence, settings: settings) { _ in try answer([("Nobody said.", [1], [])], answered: false) }
    #expect(none.points.isEmpty)
    await #expect(throws: MeetingNotesError.unreadableAnswer) {
        try await SourceAsk.answer("Who paid?", from: evidence, settings: settings) { _ in Data("sorry".utf8) }
    }
}

@Test func aSourceWithNothingSaidOrShownCannotBeAsked() {
    #expect(throws: MeetingNotesError.noTranscript) { try evidence([]) }
}

@Test func aFollowUpInALongSourceKeepsWhatTheLastAnswerRestedOn() throws {
    var lines = (0..<1_200).map { "Filler number \($0) about the weather, the train and the coffee, which goes on for quite a while without a point." }
    lines[700] = "We dropped the Lisbon launch."
    lines[702] = "The venue doubled its price overnight."
    lines[300] = "Lisbon has good trams."
    let evidence = try evidence(lines), limit = 20_000
    let first = evidence.selection("Did we drop \"Lisbon\"?", limit: limit)
    #expect(first.contains(700) && first.contains(300))
    // "why?" matches nothing by itself.
    var earlier = saved([("The Lisbon launch was dropped.", 7_000)])
    earlier.question = "Did we drop Lisbon?"
    let next = evidence.selection("why?", after: [earlier], limit: limit)
    #expect(Set(696...704).isSubset(of: next) && next.contains(300))
    // The rest is spread over the whole source, within the limit, and the gaps are marked.
    #expect(next.contains { $0 < 100 } && next.contains { $0 > 1_100 } && next.count < lines.count)
    #expect(next.reduce(0) { $0 + evidence.entries[$1].shown.count + 1 } <= limit)
    let request = SourceAsk.request("why?", from: evidence, after: [earlier], selection: next)
    #expect(request.input.contains("\n…\n") && request.input.contains("Q: Did we drop Lisbon?\nA: The Lisbon launch was dropped.") && request.instructions.contains("left out for length"))
}

@Test func questionsStayWithTheirSourceAndGoWithIt() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = RecordingStore(root: root)
    let recording = Recording(title: "Import problem", source: RecordingSource(name: "demo.mov"))
    try await store.add(recording)
    let folder = store.directory(recording.id), answers = [saved([("It stops.", 1)])]
    #expect(SourceChat.read(folder).isEmpty)
    try SourceChat.write(answers, to: folder)
    let read = SourceChat.read(folder)
    #expect(read.map(\.id) == answers.map(\.id) && read.first?.points == answers.first?.points)
    try SourceChat.write([], to: folder)
    #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("ask.json").path))
    try SourceChat.write(answers, to: folder)
    try await store.delete(recording.id)
    // An answer that lands after the delete can't bring the folder back.
    #expect(throws: (any Error).self) { try SourceChat.write(answers, to: folder) }
    #expect(!FileManager.default.fileExists(atPath: folder.path))
}

// MARK: Into the notes

@Test func anAnswerGoesIntoTheNotesAndOutAgainLeavingTheRestAlone() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let (store, id, directory) = try await planningMeeting(in: root)
    _ = try await store.writeNotes(id, settings: settings, vocabulary: ["Kestrel"]) { _ in planningAnswer() }
    let evidence = try await store.askEvidence(id)
    #expect(evidence.kind == .meeting && evidence.revision == MeetingNotesFile.sourceHash(directory) && evidence.entries.contains { $0.shown.contains("Kestrel") })
    let shown = try #require(try await store.notes(id))
    let task = try #require(shown.actionItems.firstIndex { $0.task == "Check the pricing page" })
    try await store.setActionItemDone(id, item: task, shown: shown.actionItems[task], done: true)
    let before = try #require(MeetingNotesFile.stored(directory))

    let speaker = try #require(evidence.material.speakers.first { $0.value == "Speaker 2" }?.key)
    let point = saved([("[\(speaker)] writes the Kestrel notes.", 8)], speakers: evidence.material.speakers, evidence: evidence.revision)
    var edit = SummaryEdit.adding(point, to: shown, names: evidence.names, sameVoices: true)
    // The same voice in the notes' own numbering, so a name given later still reaches it.
    let token = try #require(shown.speakers.first { $0.value == "Speaker 2" }?.key)
    #expect(edit.changes.first?.after?.text == "[\(token)] writes the Kestrel notes.")
    #expect(SummaryEdit.adding(point, to: shown, names: ["Speaker 2": "Sam"], sameVoices: false).changes.first?.after?.text == "Sam writes the Kestrel notes.")

    let decision = try #require(shown.decisions.first)
    edit.changes += [.init(before: .init(text: decision.text, at: decision.at), after: .init(text: "Ship on Friday once the tests pass.", at: decision.at)),
                     .init(before: .init(text: "A line that was reworded meanwhile.", at: 1), after: .init(text: "Lost.", at: 1))]
    let made = try await store.editNotes(id, edit)
    let after = try #require(try await store.notes(id))
    #expect(made.changes.count == 2 && made.isIn(after) && after.decisions.first?.text == "Ship on Friday once the tests pass.")
    #expect(after.sections.last?.heading == MeetingNotes.addedHeading && after.sections.last?.items.first?.at == 8)
    #expect(after.actionItems[task].done == true && after.sections.dropLast() == shown.sections[...])
    #expect(try String(contentsOf: directory.appendingPathComponent(MeetingNotesFile.markdownFile), encoding: .utf8).contains("writes the Kestrel notes"))

    // Undone, notes.json is what it was, the tick included; undoing again finds nothing.
    #expect(try await store.editNotes(id, made.reversed).changes.count == 2)
    #expect(MeetingNotesFile.stored(directory) == before)
    #expect(try await store.editNotes(id, made.reversed).changes.isEmpty)
}

@Test func aRewriteOnlyRewordsLinesTheAnswerRestsOn() async throws {
    let evidence = try evidence(["The import stops halfway.", "I raised the limit to 200.", "Then it worked."])
    let summary = RecordingSummary(
        title: nil, overview: "An import fails.", keyPoints: [.init(text: "[S2] raised the limit.", at: 10, moment: 4), .init(text: "It works now.", at: 20)],
        chapters: [.init(title: "Fix", start: 0, end: 30, points: [.init(text: "A setting was changed.", at: 10)], moments: [4])],
        written: .init(tool: "codex", model: nil, effort: nil, style: .concise, ask: nil, seconds: 1, requests: 1, images: 0, evidence: "e",
                       // The summary numbered its voices the other way round.
                       speakers: ["S1": "Speaker 2", "S2": "Speaker 1"], gaps: [], promptVersion: 1))
    let requests = RequestLog()
    let edit = try await SourceAsk.rewrite(summary, with: saved([("[S2] raised it to 200.", 10)], speakers: evidence.material.speakers), from: evidence,
                                           settings: settings) { request in
        requests.add(request)
        return try JSONSerialization.data(withJSONObject: [
            "changes": [["line": 2, "text": "[S1] raised the limit to 200.", "lines": [2], "pictures": []],
                        ["line": 3, "text": "Nobody can say.", "lines": [], "pictures": []],
                        ["line": 9, "text": "No such line.", "lines": [2], "pictures": []]],
            "additions": [["text": "The import stopped halfway.", "lines": [1], "pictures": []], ["text": "Made up.", "lines": [77], "pictures": []]]])
    }
    // Shown to the model with the transcript's tokens, and put back in the summary's own.
    #expect(requests.all.first?.input.contains("2. [S1] raised the limit.") == true)
    #expect(edit.changes.map(\.after) == [.init(text: "[S2] raised the limit to 200.", at: 10), .init(text: "The import stopped halfway.", at: 0)])

    var changed = summary
    let made = changed.make(edit)
    #expect(changed.keyPoints.map(\.text) == ["[S2] raised the limit to 200.", "It works now.", "The import stopped halfway."])
    #expect(changed.keyPoints[0].moment == 4 && changed.chapters == summary.chapters && changed.overview == summary.overview)
    _ = changed.make(made.reversed)
    #expect(changed == summary)
}

@Test func aSpellingFixedSinceStillFindsWhatAnAnswerPutIn() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let (store, id, directory) = try await planningMeeting(in: root)
    let first = try await store.writeNotes(id, settings: settings, vocabulary: []) { _ in planningAnswer() }
    let before = MeetingNotesFile.stored(directory), answer = saved([("Osprai stays free.", 8)])
    let made = try await store.editNotes(id, .adding(answer, to: first, names: [:], sameVoices: true))
    try await store.correctSpelling(id, heard: "Osprai", meant: "Osprey")

    let shown = try #require(try await store.notes(id)), reading = try await store.notesReading(id)
    #expect(shown.sections.last?.items.last?.text == "Osprey stays free.")
    #expect(made.isIn(shown, reading: reading) && !made.isIn(shown))
    #expect(SummaryEdit.adding(answer, to: shown, names: [:], sameVoices: true, reading: reading).changes.isEmpty)
    // Undone, the notes are what they were.
    #expect(try await store.editNotes(id, made.reversed).changes.count == 1)
    #expect(MeetingNotesFile.stored(directory) == before)
}

// MARK: Written again

@Test func whatAnAnswerPutInTheNotesComesBackWithTheVersionThatHasIt() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let (store, id, directory) = try await planningMeeting(in: root)
    let first = try await store.writeNotes(id, settings: settings, vocabulary: []) { _ in planningAnswer() }
    var answer = saved([("Export stays free.", 8)])
    let made = try await store.editNotes(id, .adding(answer, to: first, names: [:], sameVoices: true))
    answer.applied = [made]
    let edited = try #require(MeetingNotesFile.stored(directory))

    let second = try await store.writeNotes(id, settings: settings, vocabulary: []) { _ in planningAnswer(title: "Second") }
    let version = try #require(try await store.earlierNotes(id).first)
    #expect(!made.isIn(second) && made.isIn(version.notes))
    // Nothing of it to take out: the notes stay, and the version that has it does too.
    let now = MeetingNotesFile.stored(directory)
    #expect(try await store.editNotes(id, made.reversed).changes.isEmpty)
    #expect(MeetingNotesFile.stored(directory) == now)

    try await store.restoreNotes(id, version: version.id)
    let back = try #require(try await store.notes(id))
    #expect(MeetingNotesFile.stored(directory) == edited && made.isIn(back))
    // Not offered a second time, even by an answer that no longer knows it was added.
    #expect(SummaryEdit.adding(answer, to: back, names: [:], sameVoices: true).changes.isEmpty)
    #expect(try await store.editNotes(id, made.reversed).changes.count == 1)
    let without = try #require(try await store.notes(id))
    #expect(!made.isIn(without) && without.sections == first.sections)
    #expect(SummaryEdit.adding(answer, to: without, names: [:], sameVoices: true).changes.count == 1)
}

@Test func aRewrittenSummaryCanGoBackToTheOneItReplaced() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = RecordingStore(root: root), recording = Recording(title: "Import problem", source: RecordingSource(name: "demo.mov")), id = recording.id
    try await store.add(recording)
    func summary(_ ask: String?, at seconds: Double) -> RecordingSummary {
        RecordingSummary(title: nil, overview: "An import fails.", keyPoints: [.init(text: "It stops halfway.", at: 0)], chapters: [],
                         written: .init(tool: "codex", model: nil, effort: nil, style: .concise, ask: ask, createdAt: Date(timeIntervalSince1970: seconds),
                                        seconds: 1, requests: 1, images: 0, evidence: "e", speakers: [:], gaps: [], promptVersion: 1))
    }
    try await store.save(summary(nil, at: 1_000), for: id)
    let made = try await store.editSummary(id, SummaryEdit(changes: [
        .init(before: nil, after: .init(text: "The limit was raised.", at: 10)),
        .init(before: .init(text: "It stops halfway.", at: 0), after: .init(text: "It stops at row 200.", at: 0))]))
    let edited = try #require(await store.summary(id)), none = await store.earlierSummaries(id)

    try await store.save(summary("Make it shorter", at: 2_000), for: id)
    let rewritten = try #require(await store.summary(id)), one = await store.earlierSummaries(id)
    let version = try #require(RecordingStore.replaced(edited, by: rewritten, known: none, earlier: one))
    #expect(version.summary == edited && made.isIn(version.summary) && !made.isIn(rewritten))
    #expect(try await store.editSummary(id, made.reversed).changes.isEmpty)
    // Nor does a change worked out for the version before land on this one, a line it only adds included.
    let line = SummaryEdit(changes: [.init(before: nil, after: .init(text: "[S1] said so.", at: 10))])
    #expect(try await store.editSummary(id, line, of: edited.writtenAt).changes.isEmpty)
    #expect(await store.summary(id) == rewritten)

    try await store.restoreSummary(version.id, for: id)
    let back = try #require(await store.summary(id)), other = await store.earlierSummaries(id)
    #expect(back == edited && made.isIn(back))
    // Going back isn't a rewrite, nor is a change to the same summary.
    #expect(RecordingStore.replaced(rewritten, by: back, known: one, earlier: other) == nil)
    // A changed line keeps the version, so it can be named by when it was written.
    #expect(try await store.editSummary(id, made.reversed, of: edited.writtenAt).changes.count == 2)
    let without = try #require(await store.summary(id))
    #expect(RecordingStore.replaced(back, by: without, known: other, earlier: other) == nil)
    #expect(!made.isIn(without) && without.keyPoints.map(\.text) == ["It stops halfway."])
}

@Test func onlyAPlainListOfQuestionsAndAnswersIsShownAsOne() {
    let points = ["Is it safe? Yes.", "What does “Read only” mean? You can't write to it.", "Which version? 3.2 or later."]
    let ends = SourceAnswer.questionEnds(points)
    #expect(ends.map { zip(points, $0).map { String($0[..<$1]) } } == ["Is it safe?", "What does “Read only” mean?", "Which version?"])
    #expect(SourceAnswer.questionEnds([points[0]]) == nil, "one answer stays light")
    for other in ["It stays grey.", "Is it safe?", "Is it safe? ", "Why? Who knows? Nobody.", "It went grey. Why? Permissions.", "See example.com/?q=1 for it.",
                  "She said “why now? We just shipped” and left.", "Maya asked: is it safe? It is."] {
        #expect(SourceAnswer.questionEnds(points + [other]) == nil, "\(other)")
    }
}

@Test func whatAnAnswerPutInIsFoundInReadingOrderAsThePageShowsIt() async throws {
    let answer = saved([("The kiln is new.", 40), ("Glazes cost extra.", 12)])
    var summary = RecordingSummary(title: "t", overview: "o", keyPoints: [.init(text: "It opens at nine.", at: 3)], chapters: [],
                                   written: .init(tool: "codex", model: nil, effort: nil, style: .concise, ask: nil, createdAt: Date(), seconds: 1, requests: 1,
                                                  images: 0, evidence: "r1", speakers: [:], gaps: [], promptVersion: 1))
    let made = summary.make(.adding(answer, to: summary, names: [:], sameVoices: true))
    #expect(summary.keyPoints.map(\.text) == ["It opens at nine.", "The kiln is new.", "Glazes cost extra."])
    // Read back as it is after opening the page again.
    let kept = try JSONDecoder().decode(SummaryEdit.self, from: JSONEncoder().encode(made))
    #expect(SummaryEdit(changes: kept.changes.reversed()).changes(in: summary).map(\.after?.text) == ["The kiln is new.", "Glazes cost extra."])
    summary.keyPoints.remove(at: 1)
    #expect(kept.changes(in: summary).map(\.after?.text) == ["Glazes cost extra."])
    summary.keyPoints[1].text = "Glazes cost more."
    #expect(kept.changes(in: summary) { $0.replacing("extra", with: "more") }.map(\.after?.text) == ["Glazes cost more."])
    #expect(kept.changes(in: summary).isEmpty && !kept.isIn(summary))
}
