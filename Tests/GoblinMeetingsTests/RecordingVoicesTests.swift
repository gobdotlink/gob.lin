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
    let remembers = Mutex(true)

    init() throws {
        folder = try Fixtures.temporaryDirectory()
        people = PeopleStore(meetingsRoot: folder.appendingPathComponent("Meetings"))
        let on = On()
        store = RecordingStore(root: folder.appendingPathComponent("Recordings"),
                               voices: MeetingVoiceOptions(enabled: { on.bench?.remembers.withLock { $0 } ?? false }, embed: { samples in
            Bench.print(Int((samples.reduce(0, +) / Float(max(1, samples.count)) * 10).rounded()))
        }, people: people))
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
        let recording = Recording(title: "Interview", source: RecordingSource(name: file.lastPathComponent, file: try RecordingStore.reference(file)))
        try await store.add(recording)
        try await store.save(Self.transcript(voices.map(\.seconds)), for: recording.id)
        return recording.id
    }

    static func transcript(_ lengths: [Double]) -> RecordingTranscript {
        var start = 0.0
        let turns = lengths.enumerated().map { index, seconds in
            defer { start += seconds }
            return TranscriptTurn(speaker: "Speaker \(index + 1)", label: "Speaker \(index + 1)", track: .system, start: start, end: start + seconds, text: "some words said")
        }
        return RecordingTranscript(turns: turns, engine: "scripted", hasWordTimes: false)
    }

    func makeVoiceprints(_ id: UUID, pause: @escaping RecordingPause = {}) async throws { try await RecordingVoiceprints.make(id, in: store, pause: pause) }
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

@Test func aKnownVoiceIsOfferedInAnotherRecordingAndNeverNamedThere() async throws {
    let bench = try Bench()
    let first = try await bench.recording([(1, 10), (2, 6)]), second = try await bench.recording([(5, 6), (1, 6), (1, 6)])
    try await bench.makeVoiceprints(first)
    try await bench.makeVoiceprints(second)
    try await bench.store.nameSpeakers(first, ["Speaker 1": "Mira"])

    var hints = await bench.store.voiceHints(second)
    #expect(hints.remembered && hints.people == ["Mira"])
    #expect(hints.likely == ["Speaker 2": "Mira", "Speaker 3": "Mira"])
    #expect(hints.suggestions["Speaker 1"] == nil)
    #expect(hints.suggestions["Speaker 2"]?.map(\.name) == ["Mira", "Speaker 3"])
    #expect(hints.suggestions["Speaker 2"]?.map(\.reason) == ["Sounds like Mira, from another recording.",
                                                              "Sounds like the same voice as Speaker 3 in this recording."])
    // Only offered: nothing is written down or learned until someone says so.
    #expect(await bench.store.speakerNames(second).isEmpty)
    #expect(bench.people.people().flatMap(\.samples).count == 1)

    try await bench.store.nameSpeakers(second, ["Speaker 2": "Mira"])
    hints = await bench.store.voiceHints(second)
    #expect(hints.likely == ["Speaker 3": "Mira"])
    #expect(bench.people.people().first?.recordingIDs == [first, second])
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
    #expect(!bench.hasVoiceprints(id))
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

@Test func theWorkerMakesVoiceprintsAfterTheTranscript() async throws {
    let bench = try Bench()
    let id = try await bench.recording([(1, 10), (2, 6)])
    // As for a recording from before Remember voices was on: no stage is waiting.
    try await bench.store.update(id) { for stage in RecordingStage.allCases { $0[stage] = RecordingWork(.done) } }
    try await RecordingProcessor(store: bench.store, engine: ScriptedEngine(), diarizer: nil).run(id)
    #expect(bench.hasVoiceprints(id))
}
