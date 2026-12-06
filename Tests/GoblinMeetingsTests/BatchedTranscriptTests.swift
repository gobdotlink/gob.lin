import Foundation
import GoblinEngines
import Synchronization
import Testing
@testable import GoblinMeetings

/// Holds its first pass until released, then hears one word 0.2 s into every second of what it's given, gaps included.
private final class GatedEngine: PCMSpeechEngine, @unchecked Sendable {
    let identifier = "gated"
    let maximumWindowSamples = 16_000 * 15
    let released = Mutex(false)
    let passes = Mutex<[Int]>([])

    func prepare() async throws {}
    func unload() async {}
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult { TranscriptionResult(text: "") }

    func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult {
        let first = passes.withLock { $0.append(samples.count); return $0.count == 1 }
        if first { while !released.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) } }
        // A word wherever a chunk starts: at 0, and 1.3 s further for each 1 s chunk and its 0.3 s gap.
        let starts = stride(from: 0.0, to: Double(samples.count) / 16_000 - 0.5, by: 1.3)
        let words = starts.enumerated().map { ("w\($0.offset)", $0.element + 0.2) }
        return TranscriptionResult(text: words.map(\.0).joined(separator: " "), tokens: words.map {
            TranscriptionToken(text: "▁" + $0.0, startSeconds: $0.1, endSeconds: $0.1 + 0.2, confidence: 1)
        })
    }
}

private func chunk(_ track: MeetingTrack, at second: Double) -> SpeechChunk {
    SpeechChunk(track: track, startSample: Int(second * 16_000), samples: [Float](repeating: 0.1, count: 16_000))
}

@Test func chunksQueuedBehindTheEngineGoTogetherAndKeepTheirPlace() async throws {
    let engine = GatedEngine()
    let segments = Mutex<[TranscriptSegment]>([])
    let transcriber = MeetingTranscriber(engine: engine, onSegment: { segment in segments.withLock { $0.append(segment) } }, onError: { _ in })
    transcriber.submit(chunk(.microphone, at: 0))
    while engine.passes.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(5)) }
    // Queued behind the first: three of the microphone's, then one of the call's, which goes on its own.
    for second in [10.0, 20, 30] { transcriber.submit(chunk(.microphone, at: second)) }
    transcriber.submit(chunk(.system, at: 40))
    engine.released.withLock { $0 = true }
    await transcriber.finish()

    #expect(engine.passes.withLock { $0 } == [16_000, 3 * 16_000 + 2 * MeetingTranscriber.gap, 16_000])
    let lines = segments.withLock { $0 }
    #expect(lines.map(\.track) == [.microphone, .microphone, .microphone, .microphone, .system])
    #expect(lines.map(\.start).map { ($0 * 10).rounded() / 10 } == [0.2, 10.2, 20.2, 30.2, 40.2])
    #expect(lines.map(\.text) == ["w0", "w0", "w1", "w2", "w0"])
    #expect(transcriber.backlog == 0)
}

/// Answers a batch with fixed words, timed or not.
private struct FixedEngine: PCMSpeechEngine {
    let identifier = "fixed"
    let maximumWindowSamples = 16_000 * 15
    let timed: Bool
    func prepare() async throws {}
    func unload() async {}
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult { TranscriptionResult(text: "") }
    func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult {
        guard samples.count > 16_000 else { return TranscriptionResult(text: "one") }
        // "long" starts near the first chunk's end and runs into the gap and the next chunk.
        return TranscriptionResult(text: "long next", tokens: timed ? [
            TranscriptionToken(text: "▁long", startSeconds: 0.9, endSeconds: 1.5, confidence: 1),
            TranscriptionToken(text: "▁next", startSeconds: 1.5, endSeconds: 1.8, confidence: 1),
        ] : [])
    }
}

@Test func aWordRunningPastItsChunkEndsWithItsChunk() async throws {
    let lines = try await MeetingTranscriber.transcribe([chunk(.microphone, at: 10), chunk(.microphone, at: 20)],
                                                       engine: FixedEngine(timed: true), options: RecognitionOptions())
    #expect(lines.map(\.text) == ["long", "next"])
    #expect(lines[0].end == 11)
    #expect(lines[1].start == 20.2)
}

@Test func aBatchWithoutWordTimingsGoesOneChunkAtATime() async throws {
    let lines = try await MeetingTranscriber.transcribe([chunk(.microphone, at: 10), chunk(.microphone, at: 20)],
                                                       engine: FixedEngine(timed: false), options: RecognitionOptions())
    #expect(lines.map(\.text) == ["one", "one"])
    #expect(lines.map(\.start) == [10, 20])
}
