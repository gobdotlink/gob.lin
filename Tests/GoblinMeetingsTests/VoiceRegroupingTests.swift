import Foundation
import Testing
@testable import GoblinMeetings

/// The speaker model putting someone in another voice's slot, with the fake voice model People's tests use: a stretch's
/// voiceprint is the level it was recorded at, so each synthetic "voice" is a level of a constant signal.
private enum Voices {
    static func print(_ level: Int) -> [Float] {
        var vector = [Float](repeating: 0, count: VoiceprintModel.dimensions)
        vector[level] = 1
        return vector
    }

    /// Mostly `level`, a little of `blend`.
    static func print(_ level: Int, blend: Int, share: Float) -> [Float] {
        var vector = [Float](repeating: 0, count: VoiceprintModel.dimensions)
        vector[level] = 1 - share
        vector[blend] = share
        return Voiceprint.normalized(vector)
    }

    static let embed: VoiceprintEmbed = { samples in
        let mean = samples.reduce(0, +) / Float(max(1, samples.count))
        return print(Int((mean * 10).rounded()))
    }

    static func level(_ value: Float, seconds: Double) -> [Float] {
        [Float](repeating: value, count: Int(seconds * MeetingAudio.sampleRate))
    }

    static func line(_ index: Int, _ label: String, _ embedding: [Float], seconds: Double = 10) -> VoiceRegrouping.Line {
        .init(index: index, label: label, seconds: seconds, embedding: embedding)
    }
}

@Test func linesOfSomeoneTheSpeakerModelPutInAnotherVoicesSlotMoveToTheirOwnVoice() {
    // Speaker 4 is mostly one person (level 3) with two lines of another (level 5), who is Speaker 5 everywhere else.
    let lines = [Voices.line(0, "Speaker 4", Voices.print(3), seconds: 28), Voices.line(1, "Speaker 4", Voices.print(5), seconds: 27),
                 Voices.line(2, "Speaker 4", Voices.print(5, blend: 6, share: 0.1), seconds: 15),
                 Voices.line(3, "Speaker 5", Voices.print(5), seconds: 20), Voices.line(4, "Speaker 4", Voices.print(3), seconds: 17),
                 Voices.line(5, "Speaker 5", Voices.print(5, blend: 6, share: 0.05), seconds: 30)]
    #expect(VoiceRegrouping.moves(lines) == [.init(index: 1, from: "Speaker 4", to: "Speaker 5"),
                                              .init(index: 2, from: "Speaker 4", to: "Speaker 5")])
}

@Test func aVoicesOddLinesThatSoundLikeNobodyElseStayWithIt() {
    // Two people in one slot, the second heard nowhere else: nothing says who they are, so nothing moves.
    let lines = [Voices.line(0, "Speaker 1", Voices.print(3), seconds: 30), Voices.line(1, "Speaker 1", Voices.print(8)),
                 Voices.line(2, "Speaker 2", Voices.print(5))]
    #expect(VoiceRegrouping.moves(lines).isEmpty)
}

@Test func linesAboutAsLikeTheirOwnVoiceAsAnotherStay() {
    // A group that sits between its own voice and another (0.6 like each) isn't clearly the other's.
    let between = Voiceprint.normalized(zip(Voices.print(3), Voices.print(5)).map { $0 + $1 })
    let lines = [Voices.line(0, "Speaker 1", Voices.print(3), seconds: 30), Voices.line(1, "Speaker 1", between),
                 Voices.line(2, "Speaker 2", Voices.print(5), seconds: 30)]
    #expect(VoiceRegrouping.moves(lines).isEmpty)
    // And one person's lines that wander a little stay one group.
    let wandering = [Voices.line(0, "Speaker 1", Voices.print(3)), Voices.line(1, "Speaker 1", Voices.print(3, blend: 4, share: 0.2)),
                     Voices.line(2, "Speaker 1", Voices.print(3, blend: 2, share: 0.2)), Voices.line(3, "Speaker 2", Voices.print(4))]
    #expect(VoiceRegrouping.groups(wandering.filter { $0.label == "Speaker 1" }).count == 1)
    #expect(VoiceRegrouping.moves(wandering).isEmpty)
}

@Test func theVoiceItselfIsTheGroupWithTheMostSpeech() {
    // Speaker 1 is mostly level 5 here; its lines at level 3 are the stray ones, even though they came first.
    let lines = [Voices.line(0, "Speaker 1", Voices.print(3), seconds: 8), Voices.line(1, "Speaker 1", Voices.print(5), seconds: 40),
                 Voices.line(2, "Speaker 2", Voices.print(3), seconds: 40)]
    #expect(VoiceRegrouping.moves(lines) == [.init(index: 0, from: "Speaker 1", to: "Speaker 2")])
}

@Test(.timeLimit(.minutes(1))) func aLineGivenToAnotherSpeakerTakesItsSoundWithItAndUndoPutsItBack() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let meetings = root.appendingPathComponent("Meetings", isDirectory: true)
    // Two lines that sound alike to the voice model, so only the person can say the second is someone else.
    let directory = try Fixtures.meeting(in: meetings, name: "2026-12-03 170000 Sync", seconds: 24, segments: [
        Fixtures.segment(.system, "morning everyone I have been mostly working on the two new clients this week", at: 0.5),
        Fixtures.segment(.system, "and on my side we have been grinding through the review queue since monday", at: 8.5),
        Fixtures.segment(.system, "which means the queue is nearly empty and we can start the next batch", at: 16.5),
    ])
    try Fixtures.writeWAV(Voices.level(0.3, seconds: 16) + Voices.level(0.5, seconds: 8),
                          to: directory.appendingPathComponent(MeetingStorage.audioFile(.system)))
    var options = Fixtures.options(spans: [DiarizedSpan(speaker: 0, start: 0, end: 16), DiarizedSpan(speaker: 1, start: 16, end: 24)])
    options.voices = MeetingVoiceOptions(enabled: { true }, embed: Voices.embed, people: PeopleStore(meetingsRoot: meetings))
    let store = MeetingStore(root: meetings, options: options)
    let id = directory.lastPathComponent
    let processed = try await store.process(id)
    #expect(processed.map(\.speaker) == ["Speaker 1", "Speaker 2"])

    // The first paragraph holds both of Speaker 1's lines; giving it to Speaker 2 moves both.
    let moved = try await store.moveTurn(id, processed[0], to: "Speaker 2")
    #expect(moved.speaker == "Speaker 2")
    #expect(Set(moved.previous.values) == ["Speaker 1"])
    #expect(try await store.detail(id).turns.map(\.speaker) == ["Speaker 2"])
    // Speaker 2's voiceprint is made from every line it has now.
    let voices = try #require(MeetingVoices.read(directory))
    #expect(voices.voices.map(\.label) == ["Speaker 2"])
    #expect(voices.voices.first?.embedding == Voices.print(4))

    // Undo puts every line back under its own voice.
    let restored = try await store.setLineLabels(id, moved.previous)
    #expect(restored.map(\.speaker) == ["Speaker 1", "Speaker 2"])
    #expect(try #require(MeetingVoices.read(directory)).voices.first { $0.label == "Speaker 1" }?.embedding == Voices.print(3))

    // A new speaker is numbered after every voice the meeting has.
    let alone = try await store.moveTurn(id, restored[1], to: nil)
    #expect(alone.speaker == "Speaker 3")
    #expect(try await store.detail(id).turns.map(\.speaker) == ["Speaker 1", "Speaker 3"])
    // A name nobody on that side has isn't somewhere a line can go.
    await #expect(throws: MeetingStoreError.self) { try await store.moveTurn(id, restored[0], to: "You") }
}

@Test(.timeLimit(.minutes(1))) func aCallsLinesFollowTheVoiceTheySoundLikeBeforeTheyreNamed() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let meetings = root.appendingPathComponent("Meetings", isDirectory: true)
    // Three people on the call: Ana (level 3) speaks first; Jonas (level 5) is put in Ana's slot for his first line,
    // then gets a slot of his own; Ana comes back in hers.
    let directory = try Fixtures.meeting(in: meetings, name: "2026-12-03 170000 Sync", seconds: 32, segments: [
        Fixtures.segment(.system, "morning everyone I have been mostly working on the two new clients this week", at: 0.5),
        Fixtures.segment(.system, "and on my side we have been grinding through the review queue since monday", at: 8.5),
        Fixtures.segment(.system, "which means the queue is nearly empty and we can start the next batch", at: 16.5),
        Fixtures.segment(.system, "great so one question from me about the tracker we talked about last time", at: 24.5),
    ])
    try Fixtures.writeWAV(Voices.level(0.3, seconds: 8) + Voices.level(0.5, seconds: 16) + Voices.level(0.3, seconds: 8),
                          to: directory.appendingPathComponent(MeetingStorage.audioFile(.system)))
    let spans = [DiarizedSpan(speaker: 0, start: 0, end: 8), DiarizedSpan(speaker: 0, start: 8, end: 16),
                 DiarizedSpan(speaker: 1, start: 16, end: 24), DiarizedSpan(speaker: 0, start: 24, end: 32)]
    let people = PeopleStore(meetingsRoot: meetings)
    var options = Fixtures.options(spans: spans)
    options.voices = MeetingVoiceOptions(enabled: { true }, embed: Voices.embed, people: people)
    let turns = try await MeetingPostProcessor.run(directory: directory, options: options)
    #expect(turns.map(\.speaker) == ["Speaker 1", "Speaker 2", "Speaker 1"])
    #expect(turns.map(\.start) == [0.5, 8.5, 24.5])
    // Each voice's voiceprint is one person's, not a blend.
    let voices = try #require(MeetingVoices.read(directory))
    #expect(voices.voices.first { $0.label == "Speaker 1" }?.embedding == Voices.print(3))
    #expect(voices.voices.first { $0.label == "Speaker 2" }?.embedding == Voices.print(5))

    // Without Remember voices there are no voiceprints to tell, and the speaker model's slots stand.
    let plain = try await MeetingPostProcessor.run(directory: directory, options: Fixtures.options(spans: spans))
    #expect(plain.map(\.speaker) == ["Speaker 1", "Speaker 2", "Speaker 1"])
    #expect(plain.map(\.start) == [0.5, 16.5, 24.5])
}
