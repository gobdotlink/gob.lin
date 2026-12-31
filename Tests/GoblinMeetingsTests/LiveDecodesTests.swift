import Foundation
import GoblinEngines
import Synchronization
import Testing
@testable import GoblinMeetings

/// Hears its own name and how many samples it was given, and lists what it was asked. Without a model it can't answer.
private final class ListeningEngine: PCMSpeechEngine, @unchecked Sendable {
    let identifier: String
    let maximumWindowSamples = 240_000
    let asked = Mutex<[Int]>([])
    let missing = Mutex(false)

    init(_ identifier: String = SpeechModelCatalog.parakeet.id) { self.identifier = identifier }

    func prepare() async throws {}
    func unload() async {}
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult { TranscriptionResult(text: "") }
    func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult {
        if missing.withLock({ $0 }) { throw MissingModel() }
        asked.withLock { $0.append(samples.count) }
        let seconds = Double(samples.count) / MeetingAudio.sampleRate, word = "\(identifier)-\(options.language ?? "any")-\(samples.count)"
        return TranscriptionResult(text: word, tokens: [
            TranscriptionToken(text: "▁" + word, startSeconds: seconds * 0.25, endSeconds: seconds * 0.5, confidence: 0.9),
        ])
    }
}

private struct MissingModel: Error {}

private func meetingEngine(_ engine: ListeningEngine) -> MeetingSpeechEngine {
    MeetingSpeechEngine(gate: SpeechPriorityGate(), dictationEngine: { engine })
}

private func later(_ engine: ListeningEngine, _ decodes: LiveDecodes?) -> MeetingLateTranscriber {
    MeetingSpeechEngine.lateTranscriber(gate: SpeechPriorityGate(), dictationEngine: { engine }, decodes: decodes)
}

/// Everything a line or a turn holds but its ID, which is new in every run.
private func said(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
    segments.map { var segment = $0; segment.id = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!; return segment }
}

private func said(_ turns: [TranscriptTurn]) -> [TranscriptTurn] {
    turns.map { var turn = $0; turn.id = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!; return turn }
}

/// Chunks of different lengths, 15 s apart, so each answer says which chunk it's for.
private func chunks(_ lengths: [Int], track: MeetingTrack = .microphone) -> [SpeechChunk] {
    lengths.enumerated().map { SpeechChunk(track: track, startSample: $0.offset * 240_000, samples: [Float](repeating: 0.1, count: $0.element)) }
}

/// The live transcript of `chunks` one at a time, as in a call it keeps up with.
private func hear(_ chunks: [SpeechChunk], _ engine: any PCMSpeechEngine, options: RecognitionOptions = .init(language: "en")) async {
    let transcriber = MeetingTranscriber(engine: engine, options: options, onSegment: { _ in }, onError: { Issue.record("\($0)") })
    for chunk in chunks {
        transcriber.submit(chunk)
        while transcriber.backlog > 0 { try? await Task.sleep(for: .milliseconds(1)) }
    }
    await transcriber.finish()
}

@Test func afterACallOnlyWhatTheLiveTranscriptDidntHearIsDecoded() async throws {
    let engine = ListeningEngine(), decodes = LiveDecodes(), options = RecognitionOptions(language: "en")
    let call = chunks([16_000, 32_000, 48_000, 64_000])
    await hear(Array(call[..<3]), meetingEngine(engine).remembering(decodes))
    #expect(engine.asked.withLock { $0 } == [16_000, 32_000, 48_000])

    let kept = said(try await later(engine, decodes)(call, options))
    #expect(engine.asked.withLock { $0 } == [16_000, 32_000, 48_000, 64_000])
    // The same lines, words and word times, in the same places, as decoding everything gives.
    let decoded = said(try await later(engine, nil)(call, options))
    #expect(kept.count == 4)
    #expect(kept == decoded)
    #expect(engine.asked.withLock { $0.count } == 8)
}

@Test func aRememberedAnswerIsOnlyForTheSameSamplesModelAndLanguage() async throws {
    let engine = ListeningEngine(), decodes = LiveDecodes(), options = RecognitionOptions(language: "en")
    let call = chunks([16_000])
    await hear(call, meetingEngine(engine).remembering(decodes))

    // One sample different by the smallest step there is.
    var samples = call[0].samples
    samples[8_000] = samples[8_000].nextUp
    _ = try await later(engine, decodes)([SpeechChunk(track: .microphone, startSample: 0, samples: samples)], options)
    #expect(engine.asked.withLock { $0.count } == 2)
    // Another language, or none.
    #expect(try await later(engine, decodes)(call, .init(language: "de")).map(\.text) == ["parakeet-tdt-v3-de-16000"])
    #expect(try await later(engine, decodes)(call, .init()).map(\.text) == ["parakeet-tdt-v3-any-16000"])
    #expect(engine.asked.withLock { $0.count } == 4)
    // Dictation moved to another model between the call and its processing.
    let other = ListeningEngine("parakeet-redux")
    #expect(try await later(other, decodes)(call, options).map(\.text) == ["parakeet-redux-en-16000"])
    // And the call's own again: still nothing to decode, wherever in a recording the samples are.
    let moved = SpeechChunk(track: .microphone, startSample: 160_000, samples: call[0].samples)
    let kept = said(try await later(engine, decodes)([moved], options))
    #expect(engine.asked.withLock { $0.count } == 4)
    let decoded = said(try await later(engine, nil)([moved], options))
    #expect(kept == decoded)
}

@Test func chunksTheLiveTranscriptDecodedTogetherAreDecodedAgain() async throws {
    let engine = ListeningEngine(), decodes = LiveDecodes(), options = RecognitionOptions(language: "en")
    let call = chunks([16_000, 32_000])
    _ = try await MeetingTranscriber.transcribe(call, engine: meetingEngine(engine).remembering(decodes), options: options)
    #expect(engine.asked.withLock { $0 } == [48_000 + MeetingTranscriber.gap])
    #expect(try await later(engine, decodes)(call, options).map(\.text) == ["parakeet-tdt-v3-en-16000", "parakeet-tdt-v3-en-32000"])
}

@Test func aChunkWithNoWordsIsRememberedToo() async throws {
    let engine = ListeningEngine(), decodes = LiveDecodes(), options = RecognitionOptions(language: "en")
    let call = chunks([16_000])
    decodes.keep(TranscriptionResult(text: "", speechPresence: .notDetected), for: call[0].samples, model: engine.identifier, options: options)
    #expect(try await later(engine, decodes)(call, options).isEmpty)
    #expect(engine.asked.withLock { $0.isEmpty })
}

@Test func aFailedChunkIsntRememberedAndAFailureAfterTheCallStillThrows() async throws {
    let engine = ListeningEngine(), decodes = LiveDecodes(), options = RecognitionOptions(language: "en")
    let call = chunks([16_000, 32_000])
    await hear([call[0]], meetingEngine(engine).remembering(decodes))
    engine.missing.withLock { $0 = true }
    await #expect(throws: MissingModel.self) {
        try await meetingEngine(engine).remembering(decodes).transcribe(samples: call[1].samples, options: options)
    }
    await #expect(throws: MissingModel.self) { try await later(engine, decodes)(call, options) }
    engine.missing.withLock { $0 = false }
    #expect(try await later(engine, decodes)(call, options).count == 2)
    #expect(engine.asked.withLock { $0 } == [16_000, 32_000])
}

/// A dictation takes the foreground: a remembered chunk needs no turn, so it never waits for the take to end.
@Test(.timeLimit(.minutes(1))) func rememberedChunksDontWaitForADictation() async throws {
    let engine = ListeningEngine(), decodes = LiveDecodes(), options = RecognitionOptions(language: "en"), gate = SpeechPriorityGate()
    let call = chunks([16_000, 32_000])
    await hear(call, meetingEngine(engine).remembering(decodes))
    let take = gate.beginForeground()
    let transcribe = MeetingSpeechEngine.lateTranscriber(gate: gate, dictationEngine: { engine }, decodes: decodes)
    #expect(try await transcribe(call, options).count == 2)
    gate.endForeground(take)
    #expect(gate.snapshot.backgroundJobs == 0)
}

/// Through the store: a call's microphone lines come from what was heard live, for that run of that call alone, and what
/// was remembered is let go with it.
@Test func aCallsTranscriptIsTheSameWithItsLiveDecodesAndTheyGoWithTheRun() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    // You at 1–2.5 s and 4–4.8 s; the canceller hands the microphone back as it is.
    var microphone = [Float](repeating: 0, count: 6 * 16_000)
    for index in Array(16_000..<40_000) + Array(64_000..<76_800) { microphone[index] = Float(sin(Double(index) * 0.1) * 0.3) }
    func call(_ name: String) throws -> URL {
        let directory = try Fixtures.meeting(in: root, name: name, seconds: 6, segments: [Fixtures.segment(.system, "hello there", at: 0.2)])
        try Fixtures.writeWAV(microphone, to: directory.appendingPathComponent(MeetingStorage.audioFile(.microphone)))
        return directory
    }
    let engine = ListeningEngine()
    var options = Fixtures.options(spans: [])
    options.echoCanceller = { microphone, _, _ in microphone }
    options.transcribeLater = later(engine, nil)
    let store = MeetingStore(root: root, options: options)
    let plain = try call("plain"), remembered = try call("remembered")
    let expected = said(try await store.process("plain"))
    let decoded = engine.asked.withLock { $0 }
    #expect(decoded.count == 2)

    let language = try JSONDecoder.meetingDates.decode(MeetingSessionInfo.self,
        from: Data(contentsOf: remembered.appendingPathComponent(MeetingStorage.sessionFile))).language
    weak var released: LiveDecodes?
    var turns: [TranscriptTurn] = []
    do {
        let decodes = LiveDecodes()
        released = decodes
        let recorded = try WAVFile.readSamples(remembered.appendingPathComponent(MeetingStorage.audioFile(.microphone)))
        await hear(SpeechChunker.chunks(of: recorded, track: .microphone), meetingEngine(engine).remembering(decodes), options: .init(language: language))
        turns = try await store.process("remembered", transcribeLater: later(engine, decodes))
    }
    #expect(said(turns) == expected)
    // Twice each, before Stop both times: nothing was decoded after it.
    #expect(engine.asked.withLock { $0 } == decoded + decoded)
    #expect(released == nil)
    func lines(_ directory: URL) throws -> [TranscriptSegment] {
        said(try MeetingPostProcessor.loadSegments(directory.appendingPathComponent(MeetingStorage.echoCancelledSegmentsFile)))
    }
    #expect(try lines(remembered) == lines(plain))
    // Try Again decodes the microphone again, to the same transcript.
    let again = said(try await store.process("remembered"))
    #expect(again == expected)
    #expect(engine.asked.withLock { $0.count } == 6)
}
