import Foundation
import Synchronization
import Testing
@testable import GoblinMeetings

/// Naming voices in recordings, with a fake voice model: a stretch's voiceprint is how loud it was recorded, so each
/// synthetic "voice" is a level of a constant signal.
private final class Bench: Sendable {
    let folder: URL
    let people: PeopleStore
    let store: RecordingStore
    /// Remember voices, and the separate yes for recordings.
    let remembers = Mutex(true), recordingsToo = Mutex(true)
    /// How many voices the model was given.
    let embedded = Mutex(0)

    init() throws {
        folder = try Fixtures.temporaryDirectory()
        people = PeopleStore(meetingsRoot: folder.appendingPathComponent("Meetings"))
        let on = On()
        store = RecordingStore(root: folder.appendingPathComponent("Recordings"),
                               voices: MeetingVoiceOptions(enabled: { on.bench?.remembers.withLock { $0 } ?? false }, embed: { samples in
            on.bench?.embedded.withLock { $0 += 1 }
            return Bench.print(Int((samples.reduce(0, +) / Float(max(1, samples.count)) * 10).rounded()))
        }, people: people), remembersVoices: { on.bench?.recordingsToo.withLock { $0 } ?? false })
        on.bench = self
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private final class On: @unchecked Sendable { weak var bench: Bench? }

    static func print(_ level: Int) -> [Float] {
        var vector = [Float](repeating: 0, count: VoiceprintModel.dimensions)
        vector[level] = 1
        return vector
    }

    /// A recording whose voices talk one after the other, "Speaker 1" first: how loud each is, and for how many seconds.
    func recording(_ voices: [(level: Int, seconds: Double)]) async throws -> UUID {
        let file = folder.appendingPathComponent("\(UUID().uuidString).wav")
        try Fixtures.writeWAV(voices.flatMap { [Float](repeating: Float($0.level) / 10, count: Int($0.seconds * MeetingAudio.sampleRate)) }, to: file)
        var recording = Recording(title: "Interview", source: RecordingSource(name: file.lastPathComponent, file: try RecordingStore.reference(file)))
        for stage in [RecordingStage.download, .transcript, .pictures] { recording[stage] = RecordingWork(.done) }
        try await store.add(recording)
        try await store.save(Self.transcript(voices.map(\.seconds)), for: recording.id)
        return recording.id
    }

    static func transcript(_ lengths: [Double], note: String? = nil) -> RecordingTranscript {
        var start = 0.0
        let turns = lengths.enumerated().map { index, seconds in
            defer { start += seconds }
            return TranscriptTurn(speaker: "Speaker \(index + 1)", label: "Speaker \(index + 1)", track: .system, start: start, end: start + seconds, text: "some words said")
        }
        return RecordingTranscript(turns: turns, engine: "scripted", hasWordTimes: false, speakersNote: note)
    }

    /// One at a time across tests, as in the app: decoding blocks its thread, and one test per core leaves none to finish on.
    func makeVoiceprints(_ id: UUID, pause: @escaping RecordingPause = {}) async throws {
        let making = Self.making.withLock { [store] last in
            last = Task { [before = last] in
                _ = await before?.result
                try await RecordingVoiceprints.make(id, in: store, pause: pause)
            }
            return last
        }
        try await making?.value
    }
    private static let making = Mutex<Task<Void, Error>?>(nil)

    /// As made before People learned from all through a recording.
    func makeVoiceprints(_ id: UUID, outdated: Bool) async throws {
        try await makeVoiceprints(id)
        let old = try saved(id).map { voice in var voice = voice; voice.spread = nil; return voice }
        try JSONEncoder().encode(old).write(to: file(id))
    }
    func saved(_ id: UUID) throws -> [MeetingVoice] { try JSONDecoder.meeting.decode([MeetingVoice].self, from: Data(contentsOf: file(id))) }
    private func file(_ id: UUID) -> URL { store.directory(id).appendingPathComponent(RecordingStore.voicesFile) }

    /// "Speaker 1" narrates loudly for two stretches of 25 s, then talks quietly for 100 s, ten at a time between short
    /// lines from "Speaker 2".
    func interview() async throws -> UUID {
        var turns: [(voice: Int, level: Int, seconds: Double)] = [(1, 8, 25), (2, 1, 1), (1, 8, 25), (2, 1, 1)]
        for _ in 0..<10 { turns += [(1, 2, 10), (2, 1, 1)] }
        let id = try await recording(turns.map { ($0.level, $0.seconds) })
        var transcript = Self.transcript(turns.map(\.seconds))
        for (index, turn) in turns.enumerated() {
            transcript.turns[index].speaker = "Speaker \(turn.voice)"
            transcript.turns[index].label = "Speaker \(turn.voice)"
        }
        try await store.save(transcript, for: id)
        return id
    }
    func hasVoiceprints(_ id: UUID) -> Bool { FileManager.default.fileExists(atPath: store.directory(id).appendingPathComponent(RecordingStore.voicesFile).path) }
}

@Test func namingARecordingsVoicesTeachesPeopleOnePersonForBothHalves() async throws {
    let bench = try Bench()
    // One person heard as two voices, someone else, and someone who only says a word.
    let id = try await bench.recording([(1, 10), (2, 6), (3, 5), (4, 2)])
    let revision = await bench.store.evidenceRevision(id)
    try await bench.makeVoiceprints(id)
    // Nobody said who they are yet.
    #expect(bench.people.isEmpty)
    #expect(await bench.store.voiceHints(id).suggestions.isEmpty)

    try await bench.store.nameSpeakers(id, ["Speaker 1": "Mira", "Speaker 3": " mira ", "Speaker 4": "Sam"])
    #expect(bench.people.people().map(\.name) == ["Mira"])
    #expect(bench.people.people().first?.samples.map(\.label).sorted() == ["Speaker 1", "Speaker 3"])
    #expect(bench.people.people().first?.recordingIDs == [id])
    #expect(bench.people.people().first?.meetingIDs == [])
    // The title stays here: People can go to iCloud.
    #expect(bench.people.people().first?.samples.contains { $0.meetingTitle.contains("Interview") } == false)
    // Too brief for a voiceprint, and still a voice of their own.
    #expect(await bench.store.transcript(id)?.turns.map(\.speaker) == ["Mira", "Speaker 2", "mira", "Sam"])
    #expect(await bench.store.evidenceRevision(id) == revision)

    try await bench.store.nameSpeakers(id, ["Speaker 1": "", "Speaker 3": ""])
    #expect(bench.people.isEmpty)
}

@Test func aKnownVoiceIsNamedInAnotherRecordingAndNothingIsLearnedFromThat() async throws {
    let bench = try Bench()
    let first = try await bench.recording([(1, 10), (2, 6)]), second = try await bench.recording([(5, 6), (1, 6), (1, 6)])
    try await bench.makeVoiceprints(first)
    try await bench.makeVoiceprints(second)
    try await bench.store.nameSpeakers(first, ["Speaker 1": "Mira"])

    var hints = await bench.store.voiceHints(second)
    #expect(hints.remembered && hints.people == ["Mira"])
    // Both halves of one voice are Mira, everywhere names show.
    #expect(hints.recognized == ["Speaker 2": "Mira", "Speaker 3": "Mira"])
    #expect(hints.likely.isEmpty && hints.suggestions.isEmpty)
    #expect(await bench.store.speakerNames(second) == hints.recognized)
    #expect(await bench.store.transcript(second)?.turns.map(\.speaker) == ["Speaker 1", "Mira", "Mira"])
    #expect(try await bench.store.askEvidence(second).names == hints.recognized)
    #expect(try await bench.store.evidence(second).names == hints.recognized)
    #expect(try await bench.store.markdown(second).contains("Mira"))
    // Only shown: nothing is written down or learned until someone says so.
    #expect(await bench.store.givenNames(second).isEmpty)
    #expect(bench.people.people().flatMap(\.samples).count == 1)

    try await bench.store.nameSpeakers(second, ["Speaker 2": "Mira"])
    hints = await bench.store.voiceHints(second)
    #expect(hints.recognized == ["Speaker 3": "Mira"])
    #expect(bench.people.people().first?.recordingIDs == [first, second])
    #expect(bench.people.people().flatMap(\.samples).count == 2)
}

/// Voices as alike as a real recording's were, with nobody's audio: Thomas and James clear, the rest less so.
@Test func onlyAClearMatchIsNamedAndTheRestAskOrStayUnnamed() async throws {
    let bench = try Bench()
    let id = try await bench.recording([(1, 6), (2, 6), (3, 6), (4, 6), (5, 6), (6, 6)])
    /// The rest of it is unlike anyone's, along an axis of its own.
    func vector(_ parts: [Int: Float], rest: Int) -> [Float] {
        var vector = Bench.print(0)
        vector[0] = 0
        for (level, part) in parts { vector[level] = part }
        vector[rest] = (1 - parts.values.reduce(0) { $0 + $1 * $1 }).squareRoot()
        return vector
    }
    func person(_ name: String, _ print: [Float]) -> Person {
        Person(name: name, samples: [VoiceSample(meetingID: "earlier", meetingTitle: "Earlier", label: name, track: .system, heardAt: Date(timeIntervalSince1970: 1_700_000_000),
                                                 seconds: 20, clipStart: 0, clipEnd: 5, inPerson: false, embedding: print)])
    }
    // Ana and Bea sound much alike.
    try bench.people.update { $0 = [person("Thomas", Bench.print(1)), person("James", Bench.print(2)), person("Ana", Bench.print(3)), person("Bea", vector([3: 0.98], rest: 20))] }
    let voices = [[1: 0.876], [2: 0.915], [2: 0.929], [3: 0.9], [2: 0.7], [1: 0.6]].enumerated().map { index, parts in
        MeetingVoice(label: "Speaker \(index + 1)", track: .system, seconds: 6, clipStart: 0, clipEnd: 5, embedding: vector(parts.mapValues { Float($0) }, rest: 30 + index))
    }
    try JSONEncoder().encode(voices).write(to: bench.store.directory(id).appendingPathComponent(RecordingStore.voicesFile))

    let hints = await bench.store.voiceHints(id)
    #expect(hints.recognized == ["Speaker 1": "Thomas", "Speaker 2": "James", "Speaker 3": "James"])
    // Sure it's one of two people is no surer than sounding a bit like one.
    #expect(Set(hints.likely.keys) == ["Speaker 4", "Speaker 5"] && hints.likely["Speaker 5"] == "James")
    #expect(hints.suggestions["Speaker 6"] == nil)
    #expect(await bench.store.transcript(id)?.turns.map(\.speaker) == ["Thomas", "James", "James", "Speaker 4", "Speaker 5", "Speaker 6"])
    // Forgetting someone, or the yes for recordings, takes their name off again.
    try bench.people.remove(try #require(bench.people.people().first { $0.name == "Thomas" }).id)
    #expect(await bench.store.speakerNames(id) == ["Speaker 2": "James", "Speaker 3": "James"])
    bench.recordingsToo.withLock { $0 = false }
    #expect(await bench.store.speakerNames(id).isEmpty)
}

@Test func whatThePersonSaysAboutARecognizedVoiceHolds() async throws {
    let bench = try Bench()
    let known = try await bench.recording([(1, 10)]), id = try await bench.recording([(1, 6), (2, 6), (3, 2)])
    for recording in [known, id] { try await bench.makeVoiceprints(recording) }
    try await bench.store.nameSpeakers(known, ["Speaker 1": "Mira"])
    #expect(await bench.store.speakerNames(id) == ["Speaker 1": "Mira"])
    func reopened() -> RecordingStore {
        RecordingStore(root: bench.store.root, voices: MeetingVoiceOptions(enabled: { true }, embed: { _ in [] }, people: bench.people), remembersVoices: { true })
    }

    // Someone else, and then undone: undecided, so recognized again and still not learned.
    try await bench.store.nameSpeakers(id, ["Speaker 1": "Sam"])
    #expect(await reopened().speakerNames(id) == ["Speaker 1": "Sam"])
    try await bench.store.nameSpeakers(id, ["Speaker 1": ""])
    #expect(await reopened().speakerNames(id) == ["Speaker 1": "Mira"])
    #expect(bench.people.people().flatMap(\.samples).count == 1)

    // Taken away, it stays away: when reopened, when People changes, and for a voice joined to it.
    try await bench.store.nameSpeakers(id, ["Speaker 1": "Speaker 1", "Speaker 3": "Speaker 1"])
    try bench.people.rename(try #require(bench.people.people().first).id, to: "Mira Patel")
    for store in [bench.store, reopened()] {
        #expect(await store.voiceHints(id).recognized.isEmpty)
        #expect(await store.voiceHints(id).likely.isEmpty)
        #expect(await store.transcript(id)?.turns.map(\.speaker) == ["Speaker 1", "Speaker 2", "Speaker 1"])
    }
    #expect(await bench.store.speakerNames(id)["Speaker 1"] == nil)
    #expect(bench.people.people().map(\.name) == ["Mira Patel"])
    // It can still be no voice at all.
    try await bench.store.markNotVoices(id, ["Speaker 1"], true)
    #expect(await reopened().notVoices(id) == ["Speaker 1"])
    try await bench.store.markNotVoices(id, ["Speaker 1"], false)

    // Undecided again, a voice joined to the recognized one goes by its name too, though it said too little to compare.
    try await bench.store.nameSpeakers(id, ["Speaker 1": ""])
    #expect(await bench.store.transcript(id)?.turns.map(\.speaker) == ["Mira Patel", "Speaker 2", "Mira Patel"])
}

@Test func correctingOneOfTwoVoicesWithTheSameNameLeavesTheOtherAlone() async throws {
    let bench = try Bench()
    let known = try await bench.recording([(1, 10)]), id = try await bench.recording([(1, 6), (1, 6)])
    for recording in [known, id] { try await bench.makeVoiceprints(recording) }
    try await bench.store.nameSpeakers(known, ["Speaker 1": "James"])
    func learned() -> [String] {
        bench.people.people().flatMap { person in person.samples.filter { $0.recordingID == id }.map { "\(person.name): \($0.label)" } }.sorted()
    }
    #expect(await bench.store.speakerNames(id) == ["Speaker 1": "James", "Speaker 2": "James"])

    // Both recognized: one is someone else, and one is confirmed. Each says and teaches nothing about the other.
    try await bench.store.nameSpeakers(id, ["Speaker 1": "Sam"])
    #expect(await bench.store.voiceHints(id).recognized == ["Speaker 2": "James"])
    #expect(learned() == ["Sam: Speaker 1"])
    try await bench.store.nameSpeakers(id, ["Speaker 1": ""])
    #expect(await bench.store.voiceHints(id).recognized == ["Speaker 1": "James", "Speaker 2": "James"] && learned().isEmpty)

    // One given and one recognized: taking the guess away, and undoing that, leaves the given one as it was.
    try await bench.store.nameSpeakers(id, ["Speaker 1": "James"])
    #expect(learned() == ["James: Speaker 1"])
    try await bench.store.nameSpeakers(id, ["Speaker 2": "Speaker 2"])
    #expect(await bench.store.speakerNames(id) == ["Speaker 1": "James"])
    try await bench.store.nameSpeakers(id, ["Speaker 2": ""])
    #expect(await bench.store.givenNames(id) == ["Speaker 1": "James"])
    #expect(await bench.store.speakerNames(id) == ["Speaker 1": "James", "Speaker 2": "James"])
    #expect(learned() == ["James: Speaker 1"])
}

@Test func joiningARecognizedVoiceToAnUnnamedOneOnlyAsks() async throws {
    let bench = try Bench()
    let known = try await bench.recording([(1, 10)]), id = try await bench.recording([(5, 6), (1, 6)])
    for recording in [known, id] { try await bench.makeVoiceprints(recording) }
    try await bench.store.nameSpeakers(known, ["Speaker 1": "Mira"])
    #expect(await bench.store.speakerNames(id) == ["Speaker 2": "Mira"])

    // It's the same voice as Speaker 1, who isn't clearly Mira: the name just corrected mustn't come back, for either.
    try await bench.store.nameSpeakers(id, ["Speaker 2": "Speaker 1"])
    #expect(await bench.store.transcript(id)?.turns.map(\.speaker) == ["Speaker 1", "Speaker 1"])
    #expect(await bench.store.voiceHints(id).likely == ["Speaker 1": "Mira"])
}

@Test func aRecognizedNameReachesOnlyVoicesAPersonLeftWithoutOne() async throws {
    let bench = try Bench()
    let known = try await bench.recording([(1, 10)]), id = try await bench.recording([(1, 6), (5, 6), (1, 6)])
    for recording in [known, id] { try await bench.makeVoiceprints(recording) }
    try await bench.store.nameSpeakers(known, ["Speaker 1": "Mira"])
    #expect(await bench.store.speakerNames(id) == ["Speaker 1": "Mira", "Speaker 3": "Mira"])

    // Joined to one that has since gone elsewhere, and to one that isn't a voice: neither gets the name.
    try await bench.store.nameSpeakers(id, ["Speaker 1": "Speaker 3", "Speaker 3": "Speaker 2"])
    #expect(await bench.store.voiceHints(id).recognized.isEmpty)
    try await bench.store.nameSpeakers(id, ["Speaker 1": "Speaker 2", "Speaker 3": ""])
    try await bench.store.markNotVoices(id, ["Speaker 2"], true)
    #expect(await bench.store.voiceHints(id).recognized == ["Speaker 3": "Mira"])

    // "Them" is a name when a person types it.
    try await bench.store.nameSpeakers(id, ["Speaker 1": "Them"])
    #expect(await bench.store.speakerNames(id) == ["Speaker 1": "Them", "Speaker 3": "Mira"])
}

@Test func aRecognizedNameIsSentOnlyWhileItHolds() async throws {
    let bench = try Bench(), settings = NotesSettings(tool: .codex)
    let known = try await bench.recording([(1, 10)]), id = try await bench.recording([(1, 6), (2, 6)])
    for recording in [known, id] { try await bench.makeVoiceprints(recording) }
    try await bench.store.nameSpeakers(known, ["Speaker 1": "Mira"])
    // Long enough to be summarized in parts.
    let voices = try bench.saved(id), words = String(repeating: "we keep talking about plans ", count: 10)
    let turns = (0..<900).map { index in
        TranscriptTurn(speaker: "Speaker 1", label: "Speaker 1", track: .system, start: Double(index) * 10, end: Double(index) * 10 + 9, text: words)
    }
    try await bench.store.save(RecordingTranscript(turns: turns, engine: "scripted", hasWordTimes: false), for: id)
    try JSONEncoder().encode(voices).write(to: bench.store.directory(id).appendingPathComponent(RecordingStore.voicesFile))
    let library = LibrarySearch(meetings: MeetingStore(root: bench.folder.appendingPathComponent("Meetings")), recordings: bench.store)
    let meanwhile = Mutex<@Sendable () async throws -> Void>({}), sent = Mutex(0)

    /// What was sent once `change` happened right before request number `turn`.
    func sending(_ change: @escaping @Sendable () async throws -> Void, before turn: Int, _ send: (@escaping NotesModelRunner) async throws -> Void) async throws -> Int {
        meanwhile.withLock { $0 = change }
        sent.withLock { $0 = 0 }
        do {
            try await send { request in
                if sent.withLock({ $0 }) == turn - 1 { try await meanwhile.withLock { $0 }() }
                guard await request.proceed() else { throw CancellationError() }
                sent.withLock { $0 += 1 }
                return Data(#"{"wordings":[],"matches":[],"answered":false,"points":[],"title":"","overview":"Part.","keyPoints":[],"chapters":[],"continues":[]}"#.utf8)
            }
        } catch is CancellationError {} catch RecordingError.nameChanged {}
        return sent.withLock { $0 }
    }
    let ways: [(turn: Int, whole: Int?, send: (@escaping NotesModelRunner) async throws -> Void)] = [
        (2, nil, { try await RecordingSummaryWriter.write(id, in: bench.store, settings: settings, vocabulary: [], runner: $0) }),
        (1, 1, { _ = try await SourceAsk.answer("What plans?", from: try await bench.store.askEvidence(id), settings: settings, runner: $0) }),
        (2, 2, { runner in
            await library.refresh(meetings: false)
            _ = try await LibraryMeaning.find("talking plans", in: library, settings: settings, runner: runner, reread: { await library.refresh(meetings: false) })
        }),
    ]
    let person = try #require(bench.people.people().first).id
    for (index, way) in ways.enumerated() {
        // Confirmed meanwhile, or someone else's name changed: it's still true, so it goes.
        for names in [["Speaker 1": "Mira"], ["Speaker 2": "Sam"]] {
            let all = try await sending({ try await bench.store.nameSpeakers(id, names) }, before: way.turn, way.send)
            #expect(way.whole.map { $0 == all } ?? (all > 2), "\(index)")
            try await bench.store.nameSpeakers(id, names.mapValues { _ in "" })
        }
        // Taken away, renamed in People, or the yes taken back.
        #expect(try await sending({ try await bench.store.nameSpeakers(id, ["Speaker 1": "Speaker 1"]) }, before: way.turn, way.send) == way.turn - 1, "\(index)")
        try await bench.store.nameSpeakers(id, ["Speaker 1": ""])
        #expect(try await sending({ try bench.people.rename(person, to: "Mira Patel") }, before: way.turn, way.send) == way.turn - 1, "\(index)")
        try bench.people.rename(person, to: "Mira")
        #expect(try await sending({ bench.recordingsToo.withLock { $0 = false } }, before: way.turn, way.send) == way.turn - 1, "\(index)")
        bench.recordingsToo.withLock { $0 = true }
    }

    // An answer keeps only names a person gave: a later question can send it again, once the transcript was made anew.
    try await bench.store.nameSpeakers(id, ["Speaker 2": "Sam"])
    let evidence = try await bench.store.askEvidence(id)
    let answer = try await SourceAsk.answer("What plans?", from: evidence, settings: settings) { _ in Data(#"{"answered":true,"points":[{"text":"[S1] said so.","lines":[1],"pictures":[]}]}"#.utf8) }
    #expect(evidence.names == ["Speaker 1": "Mira", "Speaker 2": "Sam"] && answer.names == ["Speaker 2": "Sam"])
    #expect(answer.resolve(answer.points[0].text, names: evidence.names, revision: evidence.revision) == "Mira said so.")

    // A question or rewrite stopped for this says so.
    let summary = try #require(await bench.store.summary(id))
    let asks: [(@escaping NotesModelRunner) async throws -> Void] = [
        { _ = try await SourceAsk.answer("What plans?", from: evidence, settings: settings, runner: $0) },
        { _ = try await SourceAsk.rewrite(summary, with: answer, from: evidence, settings: settings, runner: $0) },
    ]
    for ask in asks {
        await #expect(throws: CancellationError.self) { try await ask { _ in throw CancellationError() } }
        try await bench.store.nameSpeakers(id, ["Speaker 1": "Speaker 1"])
        await #expect(throws: RecordingError.nameChanged) {
            try await ask { request in
                guard await request.proceed() else { throw CancellationError() }
                return Data()
            }
        }
        try await bench.store.nameSpeakers(id, ["Speaker 1": ""])
    }

    // So does a summary, and one stopped for anything else doesn't.
    await #expect(throws: RecordingError.nameChanged) {
        try await RecordingSummaryWriter.write(id, in: bench.store, settings: settings, vocabulary: [], runner: { request in
            try await bench.store.nameSpeakers(id, ["Speaker 1": "Sam"])
            guard await request.proceed() else { throw CancellationError() }
            return Data()
        })
    }
    try await bench.store.nameSpeakers(id, ["Speaker 1": ""])
    await #expect(throws: CancellationError.self) {
        try await RecordingSummaryWriter.write(id, in: bench.store, settings: settings, vocabulary: [], runner: { _ in throw CancellationError() })
    }

    // The transcript is made again, and the earlier answer goes with the next question: without the name I gave.
    try await bench.store.save(Bench.transcript([6, 6]), for: id)
    let now = try await bench.store.askEvidence(id)
    _ = try await SourceAsk.answer("Why?", from: now, after: [answer], settings: settings) { request in
        #expect(request.input.contains("Speaker 1 said so.") && !request.input.contains("Mira"))
        return Data(#"{"answered":false,"points":[]}"#.utf8)
    }
    #expect(now.revision != answer.evidence)
}

@Test func searchFollowsWhoAVoiceIsRecognizedAs() async throws {
    let bench = try Bench()
    let known = try await bench.recording([(1, 10)]), id = try await bench.recording([(1, 6), (2, 6)])
    for recording in [known, id] { try await bench.makeVoiceprints(recording) }
    let search = LibrarySearch(meetings: MeetingStore(root: bench.folder.appendingPathComponent("Meetings")), recordings: bench.store)
    func found(_ name: String) async -> [LibraryItemID] {
        await search.refresh(meetings: false)
        return await search.search(name).map(\.id)
    }
    #expect(await found("Mira").isEmpty)
    // None of the second recording's own files change.
    try await bench.store.nameSpeakers(known, ["Speaker 1": "Mira"])
    #expect(await found("Mira").contains(.recording(id)))
    try bench.people.rename(try #require(bench.people.people().first).id, to: "Jonas")
    #expect(await found("Jonas") == [.recording(id)])
    let shown = await search.search("words said").filter { $0.id == .recording(id) }
    #expect(shown.first?.places.isEmpty == false)

    // A name is found by its start, also when that was somebody's whole name before.
    try bench.people.rename(try #require(bench.people.people().first).id, to: "Jonasson")
    #expect(await found("Jonas") == [.recording(id)])

    // Results kept on the page follow it too.
    try await bench.store.nameSpeakers(id, ["Speaker 1": "Sam"])
    await search.refresh(meetings: false)
    let kept = try #require(await search.remaining(shown).first)
    #expect(kept.item.people == ["Sam"] && kept.places.contains { $0.speaker == "Sam" } && !kept.places.contains { $0.speaker?.hasPrefix("Jonas") == true })
}

@Test func whatIsntAVoiceStopsAskingInItsRecordingOnlyUntilTakenBack() async throws {
    let bench = try Bench(), files = FileManager.default
    let known = try await bench.recording([(1, 10)]), other = try await bench.recording([(1, 6), (2, 6)])
    // Someone named, music that sounds like someone known, and the known voice itself.
    let id = try await bench.recording([(2, 10), (1, 6), (1, 6)])
    for recording in [known, other, id] { try await bench.makeVoiceprints(recording) }
    try await bench.store.nameSpeakers(known, ["Speaker 1": "Mira"])
    try await bench.store.nameSpeakers(id, ["Speaker 1": "Sam"])
    func file(_ name: String) throws -> Data { try Data(contentsOf: bench.store.directory(id).appendingPathComponent(name)) }
    let before = try [RecordingStore.transcriptFile, RecordingStore.speakersFile, RecordingStore.voicesFile].map(file)
    let people = bench.people.people(), revision = await bench.store.evidenceRevision(id), otherHints = await bench.store.voiceHints(other)
    #expect(await bench.store.voiceHints(id).recognized == ["Speaker 2": "Mira", "Speaker 3": "Mira"])

    try await bench.store.markNotVoices(id, ["Speaker 2"], true)
    // Read again from disk, as after a relaunch.
    let reopened = RecordingStore(root: bench.store.root)
    let transcript = try #require(await reopened.transcript(id))
    #expect(transcript.turns.map(\.speaker) == ["Sam", "Speaker 2 (not a voice)", "Speaker 3"])
    #expect(await bench.store.transcript(id)?.turns.map(\.speaker) == ["Sam", "Speaker 2 (not a voice)", "Mira"])
    #expect(transcript.turns.map(\.label) == ["Speaker 1", "Speaker 2", "Speaker 3"])
    #expect(MeetingTimeline.lanes(transcript.turns).filter(\.needsName).map(\.name) == ["Speaker 3"])
    // Never named, nor offered as someone's other half; the voice beside it still is.
    let hints = await bench.store.voiceHints(id)
    #expect(hints.recognized == ["Speaker 3": "Mira"] && hints.likely.isEmpty && hints.suggestions.isEmpty)
    let markdown = try await bench.store.markdown(id)
    #expect(markdown.contains("Speaker 2 (not a voice)") && markdown.components(separatedBy: "Speaker 2").count == 2)
    // Nothing else moved: the words, the names, People and other recordings.
    #expect(try [RecordingStore.transcriptFile, RecordingStore.speakersFile, RecordingStore.voicesFile].map(file) == before)
    #expect(bench.people.people() == people)
    #expect(await bench.store.evidenceRevision(id) == revision)
    #expect(await bench.store.voiceHints(other) == otherHints)
    #expect(await bench.store.notVoices(other).isEmpty)

    // Naming someone else teaches People that person alone.
    try await bench.store.nameSpeakers(id, ["Speaker 3": "Mira"])
    #expect(bench.people.people().flatMap(\.samples).filter { $0.recordingID == id }.map(\.label).sorted() == ["Speaker 1", "Speaker 3"])
    try await bench.store.nameSpeakers(id, ["Speaker 3": ""])

    // Taken back, it's recognized as before.
    try await bench.store.markNotVoices(id, ["Speaker 2"], false)
    #expect(await bench.store.transcript(id)?.turns.map(\.speaker) == ["Sam", "Mira", "Mira"])
    #expect(await bench.store.voiceHints(id).recognized == ["Speaker 2": "Mira", "Speaker 3": "Mira"])

    // A name wins over it, and voices told apart another way start over.
    try await bench.store.markNotVoices(id, ["Speaker 1", "Speaker 2"], true)
    #expect(await bench.store.notVoices(id) == ["Speaker 2"])
    try await bench.store.save(Bench.transcript([10, 6, 6]), for: id)
    #expect(await bench.store.notVoices(id) == ["Speaker 2"])
    try await bench.store.save(Bench.transcript([10, 6]), for: id)
    #expect(await bench.store.notVoices(id).isEmpty)
    #expect(!files.fileExists(atPath: bench.store.directory(id).appendingPathComponent(RecordingStore.notVoicesFile).path))
}

@Test func aMeetingAsksAboutAVoiceItKnowsOnlyFromRecordings() {
    func sample(_ place: String) -> VoiceSample {
        VoiceSample(meetingID: place, meetingTitle: "Earlier", label: "Speaker 1", track: .system, heardAt: Date(timeIntervalSince1970: 1_700_000_000),
                    seconds: 20, clipStart: 0, clipEnd: 5, inPerson: false, embedding: Bench.print(1))
    }
    let voices = [MeetingVoice(label: "Speaker 1", track: .system, seconds: 20, clipStart: 0, clipEnd: 5, embedding: Bench.print(1))]
    let recorded = sample(VoiceSample.meetingID(ofRecording: UUID()))
    for inPerson in [true, false] {
        var mira = Person(name: "Mira", samples: [recorded])
        func match() -> [String: MeetingVoices.Match] {
            VoiceMatching.match(voices, people: [mira], participants: MeetingParticipants(all: ["Mira"]), inPerson: inPerson)
        }
        func reason() -> String? {
            VoiceSuggestions.suggestions(MeetingVoices(voices: voices, matches: match().mapValues { var match = $0; match.named = false; return match }),
                                         names: [:], people: [mira])["Speaker 1"]?.first?.reason
        }
        #expect(match()["Speaker 1"]?.name == "Mira")
        #expect(match()["Speaker 1"]?.named == false)
        #expect(reason() == "Sounds like Mira, from a recording.")
        // A meeting that bears it out names them, as before.
        mira.samples.append(sample("earlier"))
        #expect(match()["Speaker 1"]?.named == true)
        #expect(reason() == "Sounds like Mira, from 1 meeting and 1 recording.")
    }
}

@Test func recordingsNeitherNameAMeetingsVoiceNorStandInTheWay() {
    /// Someone whose closest sample of each kind is this much like the voice below.
    func person(_ name: String, _ level: Int, meeting: Float? = nil, recording: Float? = nil) -> Person {
        func sample(_ place: String, _ likeness: Float) -> VoiceSample {
            var vector = Bench.print(level).map { $0 * (1 - likeness * likeness).squareRoot() }
            vector[0] = likeness
            return VoiceSample(meetingID: place, meetingTitle: "Earlier", label: "Speaker 1", track: .system, heardAt: Date(timeIntervalSince1970: 1_700_000_000),
                               seconds: 20, clipStart: 0, clipEnd: 5, inPerson: false, embedding: vector)
        }
        return Person(name: name, samples: [meeting.map { sample("earlier", $0) },
                                            recording.map { sample(VoiceSample.meetingID(ofRecording: UUID()), $0) }].compactMap { $0 })
    }
    func match(_ people: [Person]) -> MeetingVoices.Match? {
        VoiceMatching.match([MeetingVoice(label: "Speaker 1", track: .system, seconds: 20, clipStart: 0, clipEnd: 5, embedding: Bench.print(0))],
                            people: people, participants: MeetingParticipants(), inPerson: false)["Speaker 1"]
    }
    // Too close to call from meetings: a recording says who to offer, and doesn't settle it.
    let tipped = match([person("Mira", 1, meeting: 0.81, recording: 0.92), person("Jonas", 2, meeting: 0.78)])
    #expect(tipped?.name == "Mira" && tipped?.named == false)
    // Clear from meetings: someone as close in a recording changes nothing.
    let clear = match([person("Mira", 1, meeting: 0.9), person("Jonas", 2, recording: 0.95)])
    #expect(clear?.name == "Mira" && clear?.named == true)
    // Nor, in a lane of two voices, does an offer from recordings take the place of a name.
    let sam = MeetingVoices.Match(personID: UUID(), name: "Sam", similarity: VoiceMatching.listedNameThreshold, named: true)
    let offered = match([person("Jonas", 2, recording: 0.95)])
    #expect(offered?.named == false && (offered?.similarity ?? 0) >= VoiceMatching.suggestThreshold)
    let lane = VoiceMatching.bestPerLane(["Speaker 1": offered, "Speaker 2": sam].compactMapValues { $0 }, names: ["Speaker 2": "Speaker 1"])
    #expect(lane == ["Speaker 2": sam])
}

@Test func whatARecordingTaughtGoesWithIt() async throws {
    let bench = try Bench()
    let id = try await bench.recording([(1, 10), (2, 6)]), other = try await bench.recording([(3, 10), (4, 6)])
    for (id, name) in [(id, "Mira"), (other, "Jonas")] {
        try await bench.makeVoiceprints(id)
        try await bench.store.nameSpeakers(id, ["Speaker 1": name])
    }
    // The same voices again keep their names, and the voiceprints are made anew.
    try await bench.store.save(Bench.transcript([10, 6]), for: id)
    #expect(await bench.store.needsVoiceprints(id))
    #expect(bench.people.people().map(\.name) == ["Jonas", "Mira"])
    // Told apart differently, "Speaker 1" may be someone else.
    try await bench.store.save(Bench.transcript([16]), for: id)
    #expect(bench.people.people().map(\.name) == ["Jonas"])

    try await bench.store.delete(other)
    #expect(bench.people.isEmpty)
}

@Test func turnedOffNothingIsMadeOrLearned() async throws {
    let bench = try Bench()
    let id = try await bench.recording([(1, 10), (2, 6)])
    // Turned off, then transcribed again, while they were being made.
    try await bench.makeVoiceprints(id) { bench.remembers.withLock { $0 = false } }
    #expect(!bench.hasVoiceprints(id) && bench.embedded.withLock { $0 } == 0)
    bench.remembers.withLock { $0 = true }
    try await bench.makeVoiceprints(id) { try await bench.store.save(Bench.transcript([10, 6]), for: id) }
    #expect(!bench.hasVoiceprints(id))

    try await bench.makeVoiceprints(id)
    #expect(bench.hasVoiceprints(id))
    bench.remembers.withLock { $0 = false }
    try await bench.store.nameSpeakers(id, ["Speaker 1": "Mira"])
    #expect(bench.people.isEmpty)
    // A launch finishes what turning it off began. The names people gave stay, to pick from.
    await bench.store.recover()
    #expect(!bench.hasVoiceprints(id))
    #expect(await bench.store.speakerNames(id) == ["Speaker 1": "Mira"])
    let hints = await bench.store.voiceHints(try await bench.recording([(1, 10), (2, 6)]))
    #expect(hints.people == ["Mira"] && !hints.remembered && hints.suggestions.isEmpty)
}

@Test func aVoiceTakenOutStaysOutWhenRecordingsAreRememberedAgain() async throws {
    let bench = try Bench()
    let id = try await bench.recording([(1, 10), (2, 6)])
    try await bench.makeVoiceprints(id)
    try await bench.store.nameSpeakers(id, ["Speaker 1": "Mira", "Speaker 2": "Sam"])
    let mira = try #require(bench.people.people().first { $0.name == "Mira" })
    try bench.people.removeSample(try #require(mira.samples.first).id, from: mira.id)

    bench.recordingsToo.withLock { $0 = false }
    try await bench.store.forgetVoices()
    #expect(bench.people.isEmpty)
    bench.recordingsToo.withLock { $0 = true }
    try await bench.makeVoiceprints(id)
    #expect(bench.people.people().map(\.name) == ["Sam"])
}

@Test func aLaunchSaysWhichVoiceprintsItCouldntDelete() async throws {
    let bench = try Bench()
    let id = try await bench.recording([(1, 10), (2, 6)]), folder = bench.store.directory(id).path
    try await bench.makeVoiceprints(id)
    bench.recordingsToo.withLock { $0 = false }
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
    let failure = await bench.store.recover()
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
    #expect(failure?.localizedDescription.contains("Interview") == true && bench.hasVoiceprints(id))
    #expect(await bench.store.recover() == nil)
    #expect(!bench.hasVoiceprints(id))
}

@Test func onlyNamesSomeoneGaveInRecordingsThatCanBeReadWaitToBeLearned() async throws {
    let bench = try Bench()
    let named = try await bench.recording([(1, 10), (2, 6)]), newer = try await bench.recording([(1, 10), (3, 6)])
    let gone = try await bench.recording([(1, 10)]), working = try await bench.recording([(1, 10)]), guest = try await bench.recording([(1, 10)])
    for id in [named, gone, working] { try await bench.store.nameSpeakers(id, ["Speaker 1": "Mira"]) }
    try await bench.store.nameSpeakers(guest, ["Speaker 1": "Speaker 2"])
    try FileManager.default.removeItem(at: try await bench.store.mediaURL(gone))
    try await bench.store.update(working) { $0.transcript = RecordingWork(.waiting) }
    try await bench.makeVoiceprints(newer)
    #expect(await bench.store.unlearned() == [named])
    bench.recordingsToo.withLock { $0 = false }
    #expect(await bench.store.unlearned().isEmpty)
    bench.recordingsToo.withLock { $0 = true }

    // Learned without being opened, it says who the newer one hears, and nothing is learned from that.
    #expect(await bench.store.speakerNames(newer).isEmpty)
    try await bench.makeVoiceprints(named)
    #expect(await bench.store.speakerNames(newer) == ["Speaker 1": "Mira"])
    #expect(await bench.store.givenNames(newer).isEmpty)
    #expect(await bench.store.unlearned().isEmpty)
    #expect(bench.people.people().flatMap(\.samples).map(\.label) == ["Speaker 1"])
    // None of it is iCloud's.
    let shared = try bench.people.updateDocument { PeopleSync.shared($0, known: [:]) }
    #expect(shared.people.isEmpty && shared.declined?.isEmpty != false)
}

@Test func someoneKeptOutIsntBroughtBackByARecordingThatNamesThem() async throws {
    let bench = try Bench()
    let first = try await bench.recording([(1, 10), (2, 6)]), other = try await bench.recording([(1, 10), (3, 6)])
    try await bench.store.nameSpeakers(first, ["Speaker 1": "Mira"])
    try await bench.store.nameSpeakers(other, ["Speaker 1": "mira", "Speaker 2": "Sam"])
    try await bench.makeVoiceprints(first)
    var mira = try #require(bench.people.people().first)
    // Known by another name since, she's still who the other recording names.
    try bench.people.rename(mira.id, to: "Mira Patel")
    mira = try #require(bench.people.people().first)
    try await bench.store.leaveOut(mira)
    try bench.people.remove(mira.id)
    #expect(await bench.store.unlearned() == [other])
    try await bench.makeVoiceprints(other)
    #expect(bench.people.people().map(\.name) == ["Sam"])

    // Turned off and on, what was taken out by hand leaves nothing to learn in the first, and Sam comes back.
    bench.recordingsToo.withLock { $0 = false }
    try await bench.store.forgetVoices()
    bench.recordingsToo.withLock { $0 = true }
    #expect(await bench.store.unlearned() == [other])
    try await bench.makeVoiceprints(other)
    #expect(bench.people.people().map(\.name) == ["Sam"])
}

@Test func forgettingYourselfCoversRecordingsThatCallYouYou() async throws {
    let bench = try Bench()
    let first = try await bench.recording([(1, 10), (2, 6)]), other = try await bench.recording([(1, 10), (3, 6)])
    try await bench.store.nameSpeakers(first, ["Speaker 1": "Will"])
    try await bench.store.nameSpeakers(other, ["Speaker 1": "You", "Speaker 2": "Sam"])
    try await bench.makeVoiceprints(first)
    try bench.people.update { $0[0].isMe = true }
    let me = try #require(bench.people.people().first)
    try await bench.store.leaveOut(me)
    try bench.people.remove(me.id)
    try await bench.makeVoiceprints(other)
    #expect(bench.people.people().map(\.name) == ["Sam"])
}

@Test func peopleLearnFromAllThroughARecordingAndVoicesAreComparedByTheirLongestStretches() async throws {
    let bench = try Bench()
    let id = try await bench.interview()
    try await bench.store.nameSpeakers(id, ["Speaker 1": "Mira"])
    try await bench.makeVoiceprints(id)
    // Two long stretches of narration are what a voice is compared by. Three of the nine windows fall in them.
    let made = try bench.saved(id)
    #expect(made.map(\.embedding) == [Bench.print(8), Bench.print(1)])
    #expect(made.map(\.spread) == [Bench.print(4), Bench.print(1)])
    #expect(bench.people.people().flatMap(\.samples).map(\.embedding) == [Bench.print(4)])
    // The other voice said too little for the two to differ, so it's made once.
    #expect(bench.embedded.withLock { $0 } == 3)

    let windows = VoiceStretches.spread([100...160, 0...30, 200...202])
    #expect(windows.first == 2.5...7.5 && windows.last == 152.5...157.5)
    #expect(abs(windows.reduce(0) { $0 + $1.upperBound - $1.lowerBound } - VoiceStretches.budget) < 0.001)
    #expect(VoiceStretches.spread([20...40, 0...10, 50...51]) == [0...10, 20...40, 50...51])
    // Just enough without the scraps, so they stay out.
    #expect(VoiceStretches.spread([0...45, 50...51]) == [0...45])
}

@Test func voicesLearnedFromTheLongestStretchesAreLearnedAgainOnce() async throws {
    let bench = try Bench()
    let id = try await bench.interview(), unnamed = try await bench.interview(), gone = try await bench.interview()
    let asking = try await bench.recording([(8, 10), (4, 10)])
    for old in [id, unnamed, gone] { try await bench.makeVoiceprints(old, outdated: true) }
    try await bench.makeVoiceprints(asking)
    try await bench.store.nameSpeakers(id, ["Speaker 1": "Mira"])
    try await bench.store.nameSpeakers(gone, ["Speaker 1": "Ana"])
    try FileManager.default.removeItem(at: try await bench.store.mediaURL(gone))
    // Known by another name since, and it's to stay so.
    try bench.people.rename(try #require(bench.people.people().first { $0.name == "Mira" }).id, to: "Mira Patel")
    let before = bench.people.people(), file = try bench.saved(id)
    #expect(before.flatMap(\.samples).map(\.embedding) == [Bench.print(8), Bench.print(8)])
    // Not the question about recordings nobody learned from, nor one whose voices nobody named, nor one without its media.
    #expect(await bench.store.outdated() == [id])
    #expect(await bench.store.unlearned().isEmpty)
    #expect(await bench.store.needsVoiceprints(unnamed) == false)

    // What was learned holds until the new is saved.
    struct Unplugged: Error {}
    await #expect(throws: Unplugged.self) { try await bench.makeVoiceprints(id) { throw Unplugged() } }
    await #expect(throws: RecordingError.self) { try await bench.makeVoiceprints(gone) }
    #expect(try bench.saved(id) == file)
    #expect(bench.people.people() == before)
    #expect(await bench.store.outdated() == [id])

    let count = bench.embedded.withLock { $0 }
    try await bench.makeVoiceprints(id)
    #expect(bench.embedded.withLock { $0 } == count + 3)
    let after = bench.people.people()
    #expect(after.map(\.name) == before.map(\.name))
    #expect(after.flatMap(\.samples).map(\.id) == before.flatMap(\.samples).map(\.id))
    #expect(after.first { $0.name == "Mira Patel" }?.samples.map(\.embedding) == [Bench.print(4)])
    // With one learned each way, a voice is still compared by its longest stretches.
    #expect(after.first { $0.name == "Ana" }?.samples.map(\.embedding) == [Bench.print(8)])
    #expect(try bench.saved(id).map(\.embedding) == file.map(\.embedding))
    #expect(await bench.store.voiceHints(asking).recognized == ["Speaker 1": "Ana", "Speaker 2": "Mira Patel"])

    // Once.
    #expect(await bench.store.outdated().isEmpty)
    try await bench.makeVoiceprints(id)
    #expect(bench.embedded.withLock { $0 } == count + 3)
    // Naming a voice whose voiceprints are from before makes them due.
    try await bench.store.nameSpeakers(unnamed, ["Speaker 2": "Sam"])
    #expect(await bench.store.outdated() == [unnamed])
}

@Test func learningAgainStopsWithTheYesAndBringsNobodyBack() async throws {
    let bench = try Bench()
    let id = try await bench.interview()
    try await bench.makeVoiceprints(id, outdated: true)
    try await bench.store.nameSpeakers(id, ["Speaker 1": "Mira", "Speaker 2": "Sam"])
    let file = try bench.saved(id), before = bench.people.people()
    // Off partway: nothing new is made or kept.
    let count = bench.embedded.withLock { $0 }
    try await bench.makeVoiceprints(id) { bench.recordingsToo.withLock { $0 = false } }
    #expect(bench.embedded.withLock { $0 } == count)
    #expect(try bench.saved(id) == file)
    #expect(await bench.store.outdated().isEmpty)
    bench.recordingsToo.withLock { $0 = true }

    // Forgotten while it's learned again, or before: Sam alone is.
    let mira = try #require(before.first { $0.name == "Mira" })
    try await bench.makeVoiceprints(id) { if bench.people.people().count == 2 { try bench.people.remove(mira.id) } }
    #expect(bench.people.people().map(\.name) == ["Sam"])
    #expect(try bench.saved(id).allSatisfy { $0.spread != nil })

    // With nobody left who was learned from it, there's nothing to learn again.
    let other = try await bench.interview()
    try await bench.makeVoiceprints(other, outdated: true)
    try await bench.store.nameSpeakers(other, ["Speaker 1": "Ana"])
    try bench.people.remove(try #require(bench.people.people().first { $0.name == "Ana" }).id)
    #expect(await bench.store.outdated().isEmpty)
    #expect(await bench.store.needsVoiceprints(other) == false)
}

@Test func rememberingVoicesFromMeetingsCoversNoRecording() async throws {
    let bench = try Bench()
    bench.recordingsToo.withLock { $0 = false }
    try bench.people.learn(meetingID: "m1", title: "Standup", startedAt: Date(), inPerson: false,
                           voices: [MeetingVoice(label: "Speaker 1", track: .system, seconds: 20, clipStart: 0, clipEnd: 5, embedding: Bench.print(1))],
                           names: ["Speaker 1": "Mira"], me: nil)
    let known = bench.people.people()
    let id = try await bench.recording([(1, 10), (2, 6)])
    // Not made, by the page or the worker, and a name isn't learned. People's names are still there to pick from.
    #expect(await !bench.store.needsVoiceprints(id))
    try await bench.makeVoiceprints(id)
    try await bench.store.nameSpeakers(id, ["Speaker 2": "Sam"])
    #expect(!bench.hasVoiceprints(id) && bench.people.people() == known)
    var hints = await bench.store.voiceHints(id)
    #expect(hints.canRemember && !hints.remembered && hints.suggestions.isEmpty && hints.people == ["Mira"])

    // Yes: this one's voices are compared, and the name it already has is learned.
    bench.recordingsToo.withLock { $0 = true }
    try await bench.makeVoiceprints(id)
    #expect(bench.people.people().map(\.name) == ["Mira", "Sam"])
    hints = await bench.store.voiceHints(id)
    #expect(hints.remembered && hints.recognized == ["Speaker 1": "Mira"])
    try await bench.store.nameSpeakers(id, ["Speaker 1": "Mira"])

    // Taken back: only what recordings taught goes.
    bench.recordingsToo.withLock { $0 = false }
    try await bench.store.forgetVoices()
    #expect(!bench.hasVoiceprints(id) && bench.people.people() == known)
    #expect(await bench.store.speakerNames(id) == ["Speaker 1": "Mira", "Speaker 2": "Sam"])
}

@Test func theOnlyVoiceCanBeNamedWhenItWasReallyToldApart() async throws {
    let bench = try Bench()
    let id = try await bench.recording([(1, 10)])
    try await bench.makeVoiceprints(id)
    #expect(await bench.store.transcript(id)?.voices == ["Speaker 1"])
    // Without a name there's nobody to tell it from, so its text doesn't say who talks.
    #expect(RecordingPlainText.words(try #require(await bench.store.transcript(id))) == "some words said")
    try await bench.store.nameSpeakers(id, ["Speaker 1": "Mira"])
    #expect(bench.people.people().map(\.name) == ["Mira"])
    #expect(RecordingPlainText.words(try #require(await bench.store.transcript(id))) == "Mira: some words said")
    #expect(try await bench.store.markdown(id).contains("speakers:\n  - \"Mira\""))

    // Everyone under one label isn't a voice.
    try await bench.store.save(Bench.transcript([10], note: "I couldn't tell the voices apart."), for: id)
    #expect(await bench.store.transcript(id)?.voices == [])
    #expect(await !bench.store.needsVoiceprints(id))
}

@Test func recordingsDontPushOutWhatMeetingsTaughtOrBecomeYourVoiceOnACall() throws {
    let bench = try Bench()
    func learn(_ meeting: String, _ track: MeetingTrack, _ label: String, daysAgo: Double, level: Int, names: [String: String]) throws {
        try bench.people.learn(meetingID: meeting, title: meeting, startedAt: Date(timeIntervalSince1970: 1_800_000_000 - daysAgo * 86_400), inPerson: false,
                               voices: [MeetingVoice(label: label, track: track, seconds: 20, clipStart: 0, clipEnd: 5, embedding: Bench.print(level))],
                               names: names, me: nil)
    }
    // A full set of meetings, all older than the recordings.
    for index in 0..<PeopleStore.samplesPerPerson { try learn("m\(index)", .system, "Speaker 1", daysAgo: 100 + Double(index), level: 1, names: ["Speaker 1": "Mira"]) }
    for _ in 0..<3 { try learn(VoiceSample.meetingID(ofRecording: UUID()), .system, "Speaker 1", daysAgo: 1, level: 1, names: ["Speaker 1": "Mira"]) }
    #expect(bench.people.people().first?.meetingIDs.count == PeopleStore.samplesPerPerson)
    #expect(bench.people.people().first?.recordingIDs.count == 3)

    // Named You in three recordings, someone doesn't settle what your voice on a call has to sound like.
    for _ in 0..<PeopleStore.yourVoiceSettled { try learn(VoiceSample.meetingID(ofRecording: UUID()), .system, "Speaker 1", daysAgo: 1, level: 2, names: ["Speaker 1": "You"]) }
    try learn("call", .microphone, "You", daysAgo: 0, level: 3, names: [:])
    #expect(bench.people.people().first(where: \.isMe)?.meetingIDs == ["call"])
    // Nor does a name given only in a recording correct a meeting's transcript.
    try learn(VoiceSample.meetingID(ofRecording: UUID()), .system, "Speaker 1", daysAgo: 1, level: 4, names: ["Speaker 1": "Jonas"])
    #expect(bench.people.people().map(\.name).contains("Jonas") && !bench.people.namesFromMeetings().contains("Jonas"))
}

@Test func theWorkerBackfillsVoiceprintsForAnExistingTranscript() async throws {
    let bench = try Bench()
    let id = try await bench.recording([(1, 10), (2, 6)])
    // As for a recording from before Remember voices was on: no stage is waiting.
    try await bench.store.update(id) { for stage in RecordingStage.allCases { $0[stage] = RecordingWork(.done) } }
    try await RecordingProcessor(store: bench.store, engine: ScriptedEngine(), diarizer: nil).run(id)
    #expect(bench.hasVoiceprints(id))
}

/// Recordings whose voiceprints the app's one worker makes, all of them asked for at once.
private final class Turns: Sendable {
    let bench: Bench
    let processor: RecordingProcessor
    /// Recordings held between two blocks of their sound, and whose blocks were read, in order: two at once take turns in it.
    private let held = Mutex<Set<UUID>>([]), heard = Mutex<[UUID]>([])

    init() throws {
        bench = try Bench()
        processor = RecordingProcessor(store: bench.store, engine: ScriptedEngine(), diarizer: nil)
    }

    var order: [UUID] { heard.withLock { $0 } }

    /// Starts on it, and returns once it's being listened to or waits its turn.
    func start(_ id: UUID, held hold: Bool = false, throwing error: (any Error)? = nil) async throws -> Task<Void, any Error> {
        if hold { held.withLock { _ = $0.insert(id) } }
        let before = processor.voiceprints.waiting(.transcript)
        let isNew = try await bench.store.recording(id).isUnfinished
        let work = Task { [self] in
            try await processor.run(id, pause: { [self] in
                // Its pictures, which wait for nobody here.
                if try await bench.store.recording(id).isUnfinished { return }
                heard.withLock { if $0.last != id { $0.append(id) } }
                while held.withLock({ $0.contains(id) }) { try await Task.sleep(for: .milliseconds(5)) }
                try Task.checkCancellation()
                if let error { throw error }
            })
        }
        for _ in 0..<2_000 where !order.contains(id) && processor.voiceprints.waiting(.transcript) == before { try await Task.sleep(for: .milliseconds(5)) }
        try #require(order.contains(id) || processor.voiceprints.waiting(.transcript) == before + 1)
        for _ in 0..<2_000 where isNew { if try await !bench.store.recording(id).isUnfinished { break }; try await Task.sleep(for: .milliseconds(5)) }
        try #require(try await !bench.store.recording(id).isUnfinished)
        return work
    }

    func release(_ id: UUID) { held.withLock { _ = $0.remove(id) } }
}

@Test func voiceprintsAreMadeOneRecordingAtATimeInTheOrderAskedFor() async throws {
    let turns = try Turns(), bench = turns.bench
    var ids: [UUID] = [], work: [Task<Void, any Error>] = []
    for _ in 0..<5 { ids.append(try await bench.recording([(1, 10), (2, 6)])) }
    // The third breaks off, which costs its voiceprints and nobody else's.
    struct Unplugged: Error {}
    for id in ids { work.append(try await turns.start(id, held: id == ids[0], throwing: id == ids[2] ? Unplugged() : nil)) }
    #expect(turns.order == [ids[0]] && turns.processor.voiceprints.waiting(.transcript) == 4)
    // One whose voiceprints aren't wanted doesn't wait behind them.
    try await turns.processor.run(try await bench.recording([]))
    turns.release(ids[0])
    for task in work { try await task.value }
    #expect(turns.order == ids)
    #expect(ids.map(bench.hasVoiceprints) == [true, true, false, true, true])
    // The turn was given back.
    #expect(turns.processor.voiceprints.enter(.transcript))
}

@Test func cancellingVoiceprintsGivesTheTurnToTheNext() async throws {
    let turns = try Turns(), bench = turns.bench
    var ids: [UUID] = [], work: [Task<Void, any Error>] = []
    for _ in 0..<4 { ids.append(try await bench.recording([(1, 10), (2, 6)])) }
    for id in ids { work.append(try await turns.start(id, held: id == ids[0])) }
    // One that waits leaves at once, while the first still has its turn.
    work[1].cancel()
    await #expect(throws: CancellationError.self) { try await work[1].value }
    #expect(turns.order == [ids[0]] && turns.processor.voiceprints.waiting(.transcript) == 2)
    // One at work gives its turn to the next.
    work[0].cancel()
    await #expect(throws: CancellationError.self) { try await work[0].value }
    try await work[2].value
    try await work[3].value
    #expect(turns.order == [ids[0], ids[2], ids[3]])
    #expect(ids.map(bench.hasVoiceprints) == [false, false, true, true])
    #expect(turns.processor.voiceprints.enter(.transcript))
}

@Test func newRecordingsGetTheirVoiceprintsBeforeOnesThatWereOnlyOpened() async throws {
    let turns = try Turns(), bench = turns.bench
    var ids: [UUID] = [], work: [Task<Void, any Error>] = []
    for _ in 0..<5 { ids.append(try await bench.recording([(1, 10), (2, 6)])) }
    // Added while the others are worked through: done with everything else, and ready once this is made.
    for id in ids[3...] { try await bench.store.update(id) { $0.pictures = RecordingWork(.waiting) } }
    for id in ids { work.append(try await turns.start(id, held: id == ids[0])) }
    #expect(turns.processor.voiceprints.waiting(.transcript) == 4)
    turns.release(ids[0])
    for task in work { try await task.value }
    #expect(turns.order == [ids[0], ids[3], ids[4], ids[1], ids[2]])
    #expect(ids.allSatisfy(bench.hasVoiceprints))
}

@Test func voiceprintsNoLongerWantedAreNotMadeWhenTheirTurnComes() async throws {
    let turns = try Turns(), bench = turns.bench
    let first = try await bench.recording([(1, 10), (2, 6)]), deleted = try await bench.recording([(1, 10), (2, 6)])
    // Asked for twice, the second time finds them made.
    var work = [try await turns.start(first, held: true), try await turns.start(deleted)]
    work.append(Task { try await turns.processor.run(first, pause: { Issue.record("It listened again.") }) })
    for _ in 0..<2_000 where turns.processor.voiceprints.waiting(.transcript) < 2 { try await Task.sleep(for: .milliseconds(5)) }
    #expect(turns.processor.voiceprints.waiting(.transcript) == 2)
    try await bench.store.delete(deleted)
    turns.release(first)
    for task in work { try await task.value }
    #expect(turns.order == [first] && bench.hasVoiceprints(first))

    // Turned off meanwhile: the one at work stops, and the one waiting never starts.
    let working = try await bench.recording([(1, 10), (2, 6)]), waiting = try await bench.recording([(1, 10), (2, 6)])
    work = [try await turns.start(working, held: true), try await turns.start(waiting)]
    let count = bench.embedded.withLock { $0 }
    bench.recordingsToo.withLock { $0 = false }
    turns.release(working)
    for task in work { try await task.value }
    #expect(turns.order == [first, working] && bench.embedded.withLock { $0 } == count)
    #expect(!bench.hasVoiceprints(working) && !bench.hasVoiceprints(waiting))
}
