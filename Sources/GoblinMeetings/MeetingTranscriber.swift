import Foundation
import GoblinEngines

/// A stretch of one track the live transcript didn't get to, by its place in the track's audio file.
public struct DeferredChunk: Codable, Sendable, Hashable {
    public let track: MeetingTrack
    public let startSample: Int
    public let sampleCount: Int

    public init(track: MeetingTrack, startSample: Int, sampleCount: Int) {
        self.track = track
        self.startSample = startSample
        self.sampleCount = sampleCount
    }

    init(_ chunk: SpeechChunk) { self.init(track: chunk.track, startSample: chunk.startSample, sampleCount: chunk.samples.count) }

    public var seconds: Double { Double(sampleCount) / MeetingAudio.sampleRate }

    /// Whether a segment is this chunk's transcript: same track, its middle inside the chunk. Chunks don't overlap.
    func covers(_ segment: TranscriptSegment) -> Bool {
        let start = Double(startSample) / MeetingAudio.sampleRate, middle = (segment.start + segment.end) / 2
        return segment.track == track && middle >= start && middle < start + seconds
    }
}

/// Why a chunk was left for after the call.
public enum DeferralReason: Sendable, Equatable {
    /// The queue was full: the speech model is slower than the call.
    case behind
    /// The speech model couldn't load or failed on the chunk.
    case failed(String)
}

/// Transcribes speech chunks from both tracks in arrival order on one speech engine. Chunks that have queued up behind
/// the engine go to it together, one track at a time, as far as its window allows: a pass costs about the same for a
/// second of speech as for its whole window, so a slower device catches up instead of falling further behind.
public final class MeetingTranscriber: @unchecked Sendable {
    private let engine: any PCMSpeechEngine
    private let continuation: AsyncStream<Void>.Continuation
    private let maximumBacklog: Int?
    private let onDeferred: @Sendable (DeferredChunk, DeferralReason) -> Void
    private var worker: Task<Void, Never>?
    private let lock = NSLock()
    private var queued: [Int: DeferredChunk] = [:]
    /// Chunks not yet given to the engine, oldest first.
    private var waiting: [(id: Int, chunk: SpeechChunk)] = []
    private var nextID = 0
    private var abandoned = false

    /// `maximumBacklog` caps the chunks waiting in memory; past it a chunk goes to `onDeferred` instead, to be
    /// transcribed from the audio after the call. A chunk the engine fails on goes there too. Nil queues everything,
    /// for a replay that feeds audio faster than real time.
    public init(engine: any PCMSpeechEngine, options: RecognitionOptions = .init(language: "en"), maximumBacklog: Int? = nil,
                onSegment: @escaping @Sendable (TranscriptSegment) -> Void,
                onError: @escaping @Sendable (String) -> Void,
                onDeferred: @escaping @Sendable (DeferredChunk, DeferralReason) -> Void = { _, _ in },
                onReady: @escaping @Sendable () -> Void = {}) {
        self.engine = engine
        self.maximumBacklog = maximumBacklog
        self.onDeferred = onDeferred
        // Each yield says a chunk is waiting; the worker takes whatever has queued by the time it looks.
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.continuation = continuation
        worker = Task.detached(priority: .userInitiated) { [engine, lock] in
            // Chunks queue up while the model loads; capture never waits for it.
            do { try await engine.prepare(); onReady() } catch { onError("speech model failed to load: \(error.localizedDescription)") }
            for await _ in stream {
                while let batch = self.nextBatch() {
                    let started = Date()
                    do {
                        let segments = try await Self.transcribe(batch.map(\.chunk), engine: engine, options: options)
                        // Lines from one pass share its time: each waited for all of it.
                        let milliseconds = Date().timeIntervalSince(started) * 1_000
                        for var segment in segments {
                            segment.decodeMilliseconds = milliseconds
                            onSegment(segment)
                        }
                    } catch {
                        for (_, chunk) in batch {
                            onError("transcription failed for a \(chunk.track.rawValue) chunk: \(error.localizedDescription)")
                            onDeferred(DeferredChunk(chunk), .failed(error.localizedDescription))
                        }
                    }
                    lock.withLock { batch.forEach { self.queued.removeValue(forKey: $0.id) } }
                }
            }
        }
    }

    /// The oldest waiting chunk, with the ones after it on the same track that fit the engine's window beside it.
    private func nextBatch() -> [(id: Int, chunk: SpeechChunk)]? {
        lock.withLock {
            guard !abandoned, !waiting.isEmpty else { return nil }
            var batch = [waiting.removeFirst()]
            var samples = batch[0].chunk.samples.count
            while let next = waiting.first, next.chunk.track == batch[0].chunk.track,
                  samples + Self.gap + next.chunk.samples.count <= engine.maximumWindowSamples {
                samples += Self.gap + next.chunk.samples.count
                batch.append(waiting.removeFirst())
            }
            return batch
        }
    }

    /// Silence between chunks given to the engine together, so the last word of one doesn't run into the next.
    static let gap = Int(0.3 * MeetingAudio.sampleRate)

    /// Chunks of one track in one pass, each chunk's words back on its own line at its own place in the meeting.
    static func transcribe(_ chunks: [SpeechChunk], engine: any PCMSpeechEngine,
                           options: RecognitionOptions) async throws -> [TranscriptSegment] {
        guard chunks.count > 1 else { return try await transcribe(chunks[0], engine: engine, options: options).map { [$0] } ?? [] }
        var samples: [Float] = []
        var starts: [Double] = []
        for chunk in chunks {
            if !samples.isEmpty { samples += [Float](repeating: 0, count: gap) }
            starts.append(Double(samples.count) / MeetingAudio.sampleRate)
            samples += chunk.samples
        }
        let result = try await engine.transcribe(samples: samples, options: options)
        // Without word timings, words can't be told apart by chunk: one chunk at a time, then.
        if result.tokens.isEmpty, !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var segments: [TranscriptSegment] = []
            for chunk in chunks { if let segment = try await transcribe(chunk, engine: engine, options: options) { segments.append(segment) } }
            return segments
        }
        var lines = [[TranscriptWord]](repeating: [], count: chunks.count)
        for word in WordAssembly.words(from: result, offset: 0) {
            // The chunk a word starts in, gap included, put back at that chunk's place in the meeting and kept
            // inside that chunk's audio.
            let index = starts.lastIndex { $0 <= word.start } ?? 0
            let shift = chunks[index].startSeconds - starts[index]
            let end = starts[index] + Double(chunks[index].samples.count) / MeetingAudio.sampleRate
            let start = min(word.start, end)
            lines[index].append(TranscriptWord(text: word.text, start: start + shift, end: min(max(word.end, start), end) + shift))
        }
        return zip(chunks, lines).compactMap { chunk, words in
            guard let first = words.first, let last = words.last else { return nil }
            return TranscriptSegment(track: chunk.track, start: first.start, end: last.end,
                                     text: words.map(\.text).joined(separator: " "), words: words, decodeMilliseconds: 0)
        }
    }

    /// One chunk's transcript on the meeting's timeline, or nil when it holds no words.
    public static func transcribe(_ chunk: SpeechChunk, engine: any PCMSpeechEngine,
                                  options: RecognitionOptions) async throws -> TranscriptSegment? {
        let result = try await engine.transcribe(samples: chunk.samples, options: options)
        let words = WordAssembly.words(from: result, offset: chunk.startSeconds)
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let end = chunk.startSeconds + Double(chunk.samples.count) / MeetingAudio.sampleRate
        return TranscriptSegment(track: chunk.track, start: words.first?.start ?? chunk.startSeconds, end: words.last?.end ?? end,
                                 text: text, words: words, decodeMilliseconds: 0)
    }

    /// Transcribes chunks one after another, such as the ones left for after the call. Any failure throws, so a
    /// retry starts from the same chunks.
    public static func transcribeAll(_ chunks: [SpeechChunk], engine: any PCMSpeechEngine,
                                     options: RecognitionOptions) async throws -> [TranscriptSegment] {
        try await engine.prepare()
        var segments: [TranscriptSegment] = []
        for chunk in chunks {
            try Task.checkCancellation()
            if let segment = try await transcribe(chunk, engine: engine, options: options) { segments.append(segment) }
        }
        return segments
    }

    /// Chunks waiting for the engine, including the one being decoded.
    public var backlog: Int { lock.withLock { queued.count } }

    public func submit(_ chunk: SpeechChunk) {
        let id = lock.withLock { () -> Int? in
            if abandoned { return nil }
            if let maximumBacklog, queued.count >= maximumBacklog { return nil }
            nextID += 1
            queued[nextID] = DeferredChunk(chunk)
            waiting.append((nextID, chunk))
            return nextID
        }
        guard id != nil else {
            onDeferred(DeferredChunk(chunk), .behind)
            return
        }
        continuation.yield()
    }

    public func finish() async {
        continuation.finish()
        await worker?.value
    }

    /// Stops taking chunks and hands back the ones not transcribed yet, oldest first, such as when a quit can't wait.
    /// The chunk being decoded may still finish, but nothing after it starts.
    public func abandon() -> [DeferredChunk] {
        continuation.finish()
        return lock.withLock {
            abandoned = true
            defer { queued.removeAll(); waiting.removeAll() }
            return queued.sorted { $0.key < $1.key }.map(\.value)
        }
    }
}
