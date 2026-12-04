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

@Test func onePersonsLinesThatWanderALittleStayOneGroup() {
    let wandering = [Voices.line(0, "Speaker 1", Voices.print(3)), Voices.line(1, "Speaker 1", Voices.print(3, blend: 4, share: 0.2)),
                     Voices.line(2, "Speaker 1", Voices.print(3, blend: 2, share: 0.2))]
    #expect(VoiceRegrouping.groups(wandering).count == 1)
}

@Test func theVoiceItselfIsTheGroupWithTheMostSpeech() {
    // Speaker 1 is mostly level 5 here; its lines at level 3 are the stray ones, even though they came first.
    let lines = [Voices.line(0, "Speaker 1", Voices.print(3), seconds: 8), Voices.line(1, "Speaker 1", Voices.print(5), seconds: 40),
                 Voices.line(2, "Speaker 2", Voices.print(3), seconds: 40)]
    #expect(VoiceRegrouping.moves(lines) == [.init(index: 0, from: "Speaker 1", to: "Speaker 2")])
}

@Test func aLongLineCountsAllItsSpeechNotJustWhatItsVoiceprintWasMadeFrom() async throws {
    // Speaker 1 is a minute of one person (level 3) and two 24-second lines of another (level 5), who is Speaker 2.
    // A voiceprint is made from 45 seconds at most, but the minute is still more of Speaker 1 than the 48 seconds.
    func turn(_ label: String, _ start: Double, _ end: Double) -> TranscriptTurn {
        TranscriptTurn(speaker: label, label: label, track: .system, start: start, end: end, text: "words")
    }
    let turns = [turn("Speaker 1", 0, 60), turn("Speaker 1", 61, 85), turn("Speaker 1", 86, 110), turn("Speaker 2", 111, 131)]
    let audio = Voices.level(0.3, seconds: 60.5) + Voices.level(0.5, seconds: 71)
    let checked = try await VoiceRegrouping.regroup(turns, track: .system, audio: audio, embed: Voices.embed)
    #expect(checked.moves == [.init(index: 1, from: "Speaker 1", to: "Speaker 2"), .init(index: 2, from: "Speaker 1", to: "Speaker 2")])
}

@Test func aNewSpeakerIsNumberedPastEveryNameShown() {
    // Speaker 1 was renamed "Speaker 3": a new voice can't be that.
    let base = [TranscriptTurn(speaker: "Speaker 1", label: "Speaker 1", track: .system, start: 0, end: 1, text: "a"),
                TranscriptTurn(speaker: "Speaker 2", label: "Speaker 2", track: .system, start: 1, end: 2, text: "b")]
    #expect(MeetingStore.newVoiceLabel(base, names: ["Speaker 1": "Speaker 3"]) == "Speaker 4")
    #expect(MeetingStore.newVoiceLabel(base, names: [:]) == "Speaker 3")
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
    // Made again with the moved lines, so Undo has nothing to keep it for.
    #expect(moved.kept.isEmpty)

    // Undo puts every line back under its own voice, and each voice's voiceprint with it.
    let restored = try await store.setLineLabels(id, moved.previous)
    #expect(restored.map(\.speaker) == ["Speaker 1", "Speaker 2"])
    let lines = try JSONDecoder.meeting.decode([TranscriptTurn].self,
                                               from: Data(contentsOf: directory.appendingPathComponent(MeetingStorage.attributedFile)))
    for (id, label) in moved.previous { #expect(lines.first { $0.id == id }?.label == label) }
    let undone = try #require(MeetingVoices.read(directory))
    #expect(undone.voices.first { $0.label == "Speaker 1" }?.embedding == Voices.print(3))
    #expect(undone.voices.first { $0.label == "Speaker 2" }?.embedding == Voices.print(5))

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

@Test(.timeLimit(.minutes(1))) func namesGivenBeforeFollowTheVoicesNotTheLinesMovedBetweenThem() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let meetings = root.appendingPathComponent("Meetings", isDirectory: true)
    // In Ana's slot, Ana (level 3) three times and Jonas (level 5) twice; Jonas once in his own: more of Jonas's
    // lines were named Ana than were named Jonas.
    let directory = try Fixtures.meeting(in: meetings, name: "2026-12-03 170000 Sync", seconds: 48, segments: [
        Fixtures.segment(.system, "morning everyone I have been mostly working on the two new clients this week", at: 0.5),
        Fixtures.segment(.system, "and on my side we have been grinding through the review queue since monday", at: 8.5),
        Fixtures.segment(.system, "which means the queue is nearly empty and we can start the next batch", at: 16.5),
        Fixtures.segment(.system, "good to hear so the clients can expect the first people by the end of week", at: 24.5),
        Fixtures.segment(.system, "and I will tell them that on our call with them tomorrow morning at nine", at: 32.5),
        Fixtures.segment(.system, "great so one question from me about the tracker we talked about last time", at: 40.5),
    ])
    try Fixtures.writeWAV(Voices.level(0.3, seconds: 8) + Voices.level(0.5, seconds: 16) + Voices.level(0.3, seconds: 16)
                            + Voices.level(0.5, seconds: 8),
                          to: directory.appendingPathComponent(MeetingStorage.audioFile(.system)))
    let spans = [DiarizedSpan(speaker: 0, start: 0, end: 40), DiarizedSpan(speaker: 1, start: 40, end: 48)]
    let id = directory.lastPathComponent
    // Processed and named before lines were checked.
    let before = MeetingStore(root: meetings, options: Fixtures.options(spans: spans))
    _ = try await before.process(id)
    try await before.setSpeakerNames(id, ["Speaker 1": "Ana Ruiz", "Speaker 2": "Jonas Berg"])

    var options = Fixtures.options(spans: spans)
    options.voices = MeetingVoiceOptions(enabled: { true }, embed: Voices.embed, people: PeopleStore(meetingsRoot: meetings))
    let turns = try await MeetingStore(root: meetings, options: options).process(id)
    #expect(turns.map(\.speaker) == ["Ana Ruiz", "Jonas Berg", "Ana Ruiz", "Jonas Berg"])
    #expect(turns.map(\.start) == [0.5, 8.5, 24.5, 40.5])
}

@Test(.timeLimit(.minutes(1))) func withoutTheAudioAVoiceThatGaveLinesAwayLosesItsVoiceprint() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let meetings = root.appendingPathComponent("Meetings", isDirectory: true)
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
    try await store.deleteAudio(id)

    let moved = try await store.moveTurn(id, processed[0], to: "Speaker 2")
    // Speaker 1's voiceprint was made from the lines that left it and can't be made again; Speaker 2's is still its own.
    #expect(try #require(MeetingVoices.read(directory)).voices.map(\.label) == ["Speaker 2"])
    #expect(moved.kept == ["Speaker 2": Voices.print(5)])

    // Undo takes the lines from Speaker 2 again, but its voiceprint never held them, so it stays.
    _ = try await store.setLineLabels(id, moved.previous, keeping: moved.kept)
    #expect(try #require(MeetingVoices.read(directory)).voices.map(\.label) == ["Speaker 2"])
    // Without what Undo kept, a voice losing lines it may have been made from loses its voiceprint.
    let again = try await store.moveTurn(id, try await store.detail(id).turns[0], to: "Speaker 2")
    _ = try await store.setLineLabels(id, again.previous)
    #expect(try #require(MeetingVoices.read(directory)).voices.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func aVoiceprintTheMovedLinesDidntChangeIsKeptForUndo() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let meetings = root.appendingPathComponent("Meetings", isDirectory: true)
    // Every line sounds the same, so Speaker 2's voiceprint made again with the moved lines is the one it had.
    let directory = try Fixtures.meeting(in: meetings, name: "2026-12-03 170000 Sync", seconds: 24, segments: [
        Fixtures.segment(.system, "morning everyone I have been mostly working on the two new clients this week", at: 0.5),
        Fixtures.segment(.system, "and on my side we have been grinding through the review queue since monday", at: 8.5),
        Fixtures.segment(.system, "which means the queue is nearly empty and we can start the next batch", at: 16.5),
    ])
    try Fixtures.writeWAV(Voices.level(0.5, seconds: 24), to: directory.appendingPathComponent(MeetingStorage.audioFile(.system)))
    var options = Fixtures.options(spans: [DiarizedSpan(speaker: 0, start: 0, end: 16), DiarizedSpan(speaker: 1, start: 16, end: 24)])
    options.voices = MeetingVoiceOptions(enabled: { true }, embed: Voices.embed, people: PeopleStore(meetingsRoot: meetings))
    let store = MeetingStore(root: meetings, options: options)
    let id = directory.lastPathComponent
    let processed = try await store.process(id)
    let moved = try await store.moveTurn(id, processed[0], to: "Speaker 2")
    #expect(moved.kept == ["Speaker 2": Voices.print(5)])
}
