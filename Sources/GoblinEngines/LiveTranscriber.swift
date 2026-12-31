import Foundation

public enum LiveRecoveryReason: String, Sendable {
    case windowLimit, decodeFailed, decodeUnavailable, modelPreviewUnavailable, overlapMismatch, timingUnavailable, inputDiscontinuity, invalidSamples
}

public struct LiveTranscript: Sendable, Equatable {
    public let committedText: String
    public let tentativeText: String
    public let recoveryReason: LiveRecoveryReason?
}

/// How a live take ends at key-up.
public struct LiveEnding: Sendable {
    /// The final transcript, or nil when the original recording must be recognized instead.
    public let result: TranscriptionResult?
    /// With a nil `result`: a best-effort transcript of the whole take from the live window. Only for work that
    /// is discarded unless the original recording's transcript turns out to match it exactly.
    public let draft: String?
    /// Decode time spent on the draft, when it needed one.
    public let draftMilliseconds: Double?

    init(_ result: TranscriptionResult?, draft: String? = nil, draftMilliseconds: Double? = nil) {
        self.result = result; self.draft = draft; self.draftMilliseconds = draftMilliseconds
    }
}

/// Decodes only the retained tail; original disk audio is the recovery source.
public actor LiveTranscriber {
    public nonisolated let updates: AsyncStream<LiveTranscript>
    private let continuation: AsyncStream<LiveTranscript>.Continuation
    /// The settled text each time a pause's whole decode finishes, for work that can start before key-up.
    public nonisolated let settledTexts: AsyncStream<String>
    private let settledContinuation: AsyncStream<String>.Continuation
    private let engine: Task<any PCMSpeechEngine, Error>
    private let options: RecognitionOptions
    private let maximumSamples: Int
    private var samples: [Float] = []
    private var origin: Int64 = 0
    private var received: Int64 = 0
    private var lastScheduled: Int64 = 0
    private var lastScheduledAt = ContinuousClock.now
    private var settled = ""
    private var committed: [Word] = []
    private var previous: [Word] = []
    private var previousText = ""
    private var tentative = ""
    private var inference: Task<Void, Never>?
    private var generation = 0
    private var consecutiveDecodeFailures = 0
    private var recoveryReason: LiveRecoveryReason?
    private var previewHasGap = false
    /// False once audio left the window without being transcribed: the window can no longer draft the whole take.
    private var draftable = true
    /// The final transcript is built in chunks while the user talks. A chunk closes at a gap between words, at a pause or
    /// once it nears a window, and is decoded once in the background with the speech before it as context, as a decode of
    /// the whole recording hears it. Key-up decodes only the open chunk. This replaces previews' text, which comes from
    /// partial windows and drops words a decode with context keeps.
    private var history: [Float] = []
    private var historyOrigin: Int64 = 0
    private var chunkStart: Int64 = 0
    /// `heard`: the words the previews heard in the chunk, so an empty decode of it lost them.
    private var chunks: [(start: Int64, piece: Task<Piece?, Never>, pause: Bool, heard: [Word])] = []
    private var decodedChunks = 0
    /// What earlier previews heard in the open chunk before they started over; see `restartPreview`.
    private var heardBefore: [Word] = []
    /// How often previews heard each language. Whisper detects it anew each time, and now and then gets it wrong.
    private var languages: [String: Int] = [:]
    /// How many more previews of a slow engine heard text without spaces than text with them. Such text is one long word, which
    /// can't be divided where chunks meet, so while previews mostly hear that, a take longer than a window is left to its
    /// recording. A stray preview in the wrong language doesn't decide. At most 3, so after a start heard in the wrong language
    /// two previews are enough to put it right.
    private var unspacedPreviews = 0
    private var unspaced: Bool { unspacedPreviews > 1 }
    /// False once a chunk couldn't close between words in time, or audio went missing.
    private var chunking = true
    /// Whether the engine is one that doesn't decode quickly, known once it has loaded. Whisper's words mostly have no gap
    /// between them and its previews fall behind, so its chunks also close without a gap and outlive a late preview.
    private var slow = false
    /// The open chunk decoded at key-up from the audio received by then; see `releaseText`.
    private var release: Task<String?, Never>?
    private var cancelled = false
    private var finishing = false
    private var previewStopped = false
    public private(set) var requiresFinalRecovery = false
    public private(set) var computeMilliseconds = 0.0
    private var chunksUsable: Bool { chunking && received - chunkStart <= Int64(maximumSamples) }

    public init(engine: Task<any PCMSpeechEngine, Error>, maximumWindowSamples: Int = 240_000,
                options: RecognitionOptions = .init(), previewAvailable: Bool = true) {
        self.engine = engine
        self.options = options
        maximumSamples = min(240_000, max(6_400, maximumWindowSamples))
        (updates, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        (settledTexts, settledContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        if !previewAvailable {
            recoveryReason = .modelPreviewUnavailable
            requiresFinalRecovery = true
            draftable = false
            chunking = false
            continuation.yield(.init(committedText: "", tentativeText: "", recoveryReason: .modelPreviewUnavailable))
        }
        Task { [weak self] in
            if let runtime = try? await engine.value, !runtime.decodesQuickly { await self?.expectSlowDecodes() }
        }
    }

    private func expectSlowDecodes() { slow = true }

    public func append(_ frame: [Float], at samplePosition: Int64) {
        guard !cancelled, !finishing, !unavailable else { return }
        guard samplePosition >= received else {
            draftable = false
            chunking = false
            degrade(.inputDiscontinuity, needsOriginal: true)
            return
        }
        if samplePosition != received {
            draftable = false
            chunking = false
            history.removeAll()
            historyOrigin = samplePosition
            samples.removeAll()
            origin = samplePosition
            received = samplePosition
            generation += 1
            previous = []
            previousText = ""
            degrade(.inputDiscontinuity, needsOriginal: true)
        }
        // A loud moment can overshoot full scale. Such samples are cut to it, as `CaptureFile` does in the recording.
        let frame = frame.map { $0.isFinite ? max(-1, min(1, $0)) : $0 }
        guard frame.allSatisfy(\.isFinite) else {
            draftable = false
            chunking = false
            received += Int64(frame.count)
            history.removeAll()
            historyOrigin = received
            samples.removeAll()
            origin = received
            generation += 1
            degrade(.invalidSamples, needsOriginal: true)
            return
        }
        // Keep the in-flight snapshot valid, but allow at most three seconds of pending audio. Chunks have their own audio,
        // so when a slow engine's preview falls further behind, only the preview starts over.
        if slow, chunking, frame.count > maximumSamples + 48_000 - samples.count {
            restartPreview(keeping: maximumSamples / 3)
        }
        guard frame.count <= maximumSamples + 48_000 - samples.count else {
            draftable = false
            chunking = false
            degrade(.decodeUnavailable, needsOriginal: true)
            return
        }
        received += Int64(frame.count)
        samples.append(contentsOf: frame)
        history.append(contentsOf: frame)
        // Two windows: a chunk of up to one, and up to one of speech before it.
        if history.count > 2 * maximumSamples + 48_000 {
            let excess = history.count - 2 * maximumSamples
            history.removeFirst(excess)
            historyOrigin += Int64(excess)
        }
        stopChunkingIfUnspaced()
        if slow, received - chunkStart > Int64(maximumSamples) { closeAtQuietest() }
        if chunking, received - chunkStart > Int64(maximumSamples) + 48_000 { chunking = false }
        scheduleIfNeeded()
    }

    /// Closes the open chunk at `boundary`, a point between words, and decodes it with the speech before it as context.
    private func closeChunk(at boundary: Int64, pause: Bool, heard: [Word]) {
        guard chunking, boundary > chunkStart else { return }
        // Up to a second after the boundary is heard as right context, so the chunk's last words aren't read as the end of
        // an utterance (a stray full stop, or a clipped word).
        let through = min(received, boundary + 16_000)
        guard through - chunkStart <= Int64(maximumSamples), let window = contextWindow(through: through), window.origin <= chunkStart else {
            chunking = false; return
        }
        let engine = engine, options = options, language = takeLanguage, start = chunkStart
        let piece = Task {
            guard let runtime = try? await engine.value else { return nil as Piece? }
            return try? await Self.decodeChunk(window, from: start, before: boundary, heard: heard, language: language, runtime: runtime, options: options)
        }
        chunks.append((start, piece, pause, heard))
        let number = chunks.count
        Task { [weak self] in
            let decoded = await piece.value
            await self?.decoded(number, decoded)
        }
        chunkStart = boundary
        heardBefore.removeAll { $0.start < boundary - 1_600 }
        // At a pause the take may be over: its text so far can go to cleanup while the key is still held.
        if pause {
            let count = chunks.count
            Task { [weak self] in await self?.publishChunks(count) }
        }
    }

    private func decoded(_ number: Int, _ piece: Piece?) {
        decodedChunks = max(decodedChunks, number)
        // The person changed language, or the previews haven't heard enough of it yet.
        if slow, let piece, Self.isUnspaced(piece.windowText) {
            unspacedPreviews = max(2, unspacedPreviews)
            stopChunkingIfUnspaced()
        }
    }

    private func stopChunkingIfUnspaced() {
        guard unspaced, chunking, received - (chunks.first?.start ?? chunkStart) > Int64(maximumSamples) else { return }
        chunking = false
        for chunk in chunks { chunk.piece.cancel() }
    }

    /// Languages Whisper writes without spaces between words: Chinese, Cantonese, Japanese, Thai, Lao, Khmer, Burmese, Tibetan.
    private static let unspacedLanguages: Set = ["zh", "yue", "ja", "th", "lo", "km", "my", "bo"]

    /// How many characters `text` has in the scripts of those languages. Korean has spaces.
    private static func unspacedCharacters(_ text: String) -> Int {
        text.matches(of: #/[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Thai}\p{Script=Lao}\p{Script=Khmer}\p{Script=Myanmar}\p{Script=Tibetan}]/#).count
    }

    /// Whether `text` has a dozen such characters, two or three seconds of speech. A name in a spaced sentence is shorter.
    private static func isUnspaced(_ text: String) -> Bool { unspacedCharacters(text) >= 12 }

    /// Once the open chunk reaches two thirds of a window, it closes at the widest gap of at least 150 ms between words
    /// after its first quarter window. The latest preview's words count as well as committed ones: in fast speech whose
    /// previews keep changing, few words commit, and they sit back to back, so only the latest decode shows the pauses.
    /// Within two seconds of a full window, a gap of one model frame (80 ms) will do, rather than stop chunking when the
    /// window fills; words with no gap between them are never split. A boundary leaves room in the window for the second
    /// of speech its decode hears after it.
    private func closeLongChunk() {
        guard chunking, received - chunkStart >= Int64(maximumSamples) * 2 / 3 else { return }
        let words = (committed + previous).filter { $0.start >= chunkStart }.sorted { $0.start < $1.start }
        let minimumGap: Int64 = received - chunkStart >= Int64(maximumSamples) - 32_000 ? 1_280 : 2_400
        let latest = chunkStart + Int64(maximumSamples) - 16_000
        var best: (gap: Int64, boundary: Int64)?
        for (word, next) in zip(words, words.dropFirst()) where word.end >= chunkStart + Int64(maximumSamples) / 4 {
            let gap = next.start - word.end, boundary = word.end + gap / 2
            if gap >= minimumGap, boundary <= latest, gap >= best?.gap ?? 0 { best = (gap, boundary) }
        }
        if let best { closeChunk(at: best.boundary, pause: false, heard: openPreviewWords(before: best.boundary)) }
    }

    /// A slow engine's open chunk that fills its window closes at the quietest fifth of a second in its second half. That may
    /// be inside a word; both chunks' decodes hear it whole, and `meet` keeps it once.
    private func closeAtQuietest() {
        let width = 3_200, open = Int(chunkStart - historyOrigin)
        guard chunking, open >= 0 else { return }
        let starts = stride(from: open + maximumSamples / 2, through: open + maximumSamples - 16_000 - width, by: 800)
        guard let quietest = starts.map({ (start: $0, energy: energy(at: $0, width)) }).min(by: { $0.energy < $1.energy }) else { return }
        let boundary = historyOrigin + Int64(quietest.start + width / 2)
        closeChunk(at: boundary, pause: false, heard: openPreviewWords(before: boundary))
    }

    private func energy(at start: Int, _ width: Int) -> Float { history[start..<start + width].reduce(0) { $0 + $1 * $1 } }

    private func publishChunks(_ count: Int) async {
        guard let text = await chunkText(), !cancelled, !previewStopped, chunks.count == count, !text.isEmpty else { return }
        settledContinuation.yield(text)
    }

    /// The closed chunks' text, then `open`'s, or nil if a decode failed, if a slow engine's chunks have text without spaces,
    /// or if a quick engine's kept none of the words the previews heard in its chunk.
    private func chunkText(then open: Piece? = nil) async -> String? {
        var pieces: [Piece] = []
        for chunk in chunks {
            guard let piece = await chunk.piece.value, slow || !piece.text.isEmpty || chunk.heard.isEmpty else { return nil }
            pieces.append(piece)
        }
        if let open { pieces.append(open) }
        if slow {
            let spaced = !Self.unspacedLanguages.contains(takeLanguage ?? "")
            if pieces.count(where: { !$0.text.isEmpty || $0.speech ?? 0 > 0 }) > 1,
               pieces.contains(where: { Self.unspacedCharacters($0.windowText) >= (spaced ? 12 : 1) }) { return nil }
            for index in pieces.indices.dropLast() { (pieces[index], pieces[index + 1]) = Self.meet(pieces[index], pieces[index + 1]) }
        }
        return pieces.map(\.text).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Both decodes hear the words around the boundary between two chunks, but each times them a little differently, which
    /// loses or repeats a word that lands on the wrong side. So the chunks meet at the word nearest the boundary that both
    /// heard within 400 ms, at most two words from where each would have ended. That may add or drop one word; more would
    /// mean that one of them skipped speech there, and then, as without such a word, each chunk keeps the words on its side.
    private static func meet(_ left: Piece, _ right: Piece) -> (Piece, Piece) {
        var best: (distance: Int64, apart: Int64, left: Int, right: Int)?
        for l in left.words.indices where l > left.kept.lowerBound && abs(l - left.kept.upperBound) <= 2 {
            for r in right.words.indices where r <= right.kept.upperBound && abs(r - right.kept.lowerBound) <= 2 {
                let word = left.words[l], again = right.words[r]
                guard abs(word.start - again.start) <= 6_400, identity(word.text) == identity(again.text),
                      abs((left.kept.upperBound - l) - (right.kept.lowerBound - r)) <= 1 else { continue }
                // Of a word said twice, each one meets itself.
                let distance = abs(word.start - right.start), apart = abs(word.start - again.start)
                if (distance, apart) < (best?.distance ?? .max, best?.apart ?? .max) { best = (distance, apart, l, r) }
            }
        }
        guard let best else { return (left, right) }
        var left = left, right = right
        left.untimed = nil
        right.untimed = nil
        left.kept = left.kept.lowerBound..<best.left
        right.kept = best.right..<right.kept.upperBound
        return (left, right)
    }

    /// At key-up: the closed chunks as decoded, then what the previews heard in the open one. Empty for an engine that
    /// decodes slowly: its last preview is likely to lack the last words, and cleanup of it would be thrown away.
    public func speculativeText() async -> String {
        // Nothing heard yet: no wait for a model that may still be loading.
        guard !chunks.isEmpty || !committed.isEmpty || !previous.isEmpty || !settled.isEmpty || !tentative.isEmpty else { return "" }
        if let runtime = try? await engine.value, !runtime.decodesQuickly { return "" }
        guard chunksUsable, let closed = await chunkText() else { return Self.join(committedText, tentative) }
        return Self.join(closed, Self.text(openPreviewWords()))
    }

    /// The words the previews heard in the open chunk, up to `end`. A slow engine's may become the chunk's text, so they end
    /// where its decode's words do; see `decode`.
    private func openPreviewWords(before end: Int64 = .max) -> [Word] {
        (heardBefore + committed + previous).filter { $0.start >= chunkStart - 1_600 && $0.start < (slow ? end - 1_600 : end) }
    }

    /// The language to decode a doubtful chunk in: the one the previews heard most, unless the person chose one.
    private var takeLanguage: String? { options.language ?? languages.max { $0.value < $1.value }?.key }

    /// At key-up, before capture's last frames arrive: the closed chunks, then the open one decoded from the audio received
    /// so far, as the final transcript will decode it. Cleanup starts on it at once; people stop talking before they let go,
    /// so it usually has the final transcript's words. The final transcript is still decoded once capture stops.
    /// Nil without usable chunks, or when the engine decodes too slowly for it to save time: decodes run one at a time, so
    /// the final transcript would wait for this one.
    public func releaseText() async -> String? {
        guard !cancelled, chunksUsable else { return nil }
        if release == nil {
            guard received > chunkStart, let window = contextWindow(through: received), window.origin <= chunkStart else { return nil }
            let engine = engine, options = options, start = chunkStart
            release = Task {
                guard let runtime = try? await engine.value, runtime.decodesQuickly,
                      let open = try? await Self.decode(window, from: start, runtime: runtime, options: options) else { return nil }
                return open.text
            }
        }
        guard let open = await release?.value, let closed = await chunkText() else { return nil }
        return Self.join(closed, open)
    }

    /// For diagnostics: closed chunks, and how many closed at a pause.
    public func chunkDiagnostics() -> (chunks: Int, pauses: Int, chunking: Bool) {
        (chunks.count, chunks.filter(\.pause).count, chunking)
    }

    /// Up to one window of audio ending at `end`.
    private func contextWindow(through end: Int64) -> (audio: [Float], origin: Int64)? {
        let start = max(historyOrigin, end - Int64(maximumSamples))
        guard end > start, end <= historyOrigin + Int64(history.count) else { return nil }
        return (Array(history[Int(start - historyOrigin)..<Int(end - historyOrigin)]), start)
    }

    /// The words a decode of `window` places in its chunk: starting from `start` and, for a closed chunk, before `end`.
    /// Boundaries sit between words, and one shared threshold just before each assigns every word to exactly one chunk.
    /// Start times are compared, not gaps: a word's end can stretch to punctuation emitted after it, which moved gaps and
    /// repeated words at seams on real dictation. Nil without word timings.
    private static func decode(_ window: (audio: [Float], origin: Int64), from start: Int64, before end: Int64? = nil,
                               runtime: any PCMSpeechEngine, options: RecognitionOptions) async throws
        -> Piece? {
        var window = window
        var result = try await runtime.transcribe(samples: window.audio, options: options).spoken
        if result.speechPresence == .notDetected { return Piece(start: start, speech: 0) }
        // Parakeet v3 can decode a whole window with speech in it to nothing, depending on exactly where the audio ends
        // (FluidAudio #909, whose own retries skip quiet audio). Ending it a quarter second later in silence decodes it
        // again, instead of the take falling back to recognizing its whole recording. Making room for the silence may
        // only trim audio before this chunk's words, which start 100 ms before `start`, and half a second of their onset.
        // A slow engine's chunk is decoded again on its own instead; see `decodeChunk`.
        let drop = max(0, window.audio.count + blankRetrySamples - runtime.maximumWindowSamples)
        if runtime.decodesQuickly, result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           drop == 0 || window.origin + Int64(drop) <= start - 1_600 - 8_000 {
            window = (Array(window.audio.dropFirst(drop)) + [Float](repeating: 0, count: blankRetrySamples), window.origin + Int64(drop))
            result = try await runtime.transcribe(samples: window.audio, options: options)
            if result.speechPresence == .notDetected { return Piece(start: start, speech: 0) }
        }
        let speech = result.speech?.reduce(into: Int64(0)) { total, spoken in
            let from = window.origin + Int64(spoken.lowerBound * 16_000), to = window.origin + Int64(spoken.upperBound * 16_000)
            total += max(0, min(end ?? .max, to) - max(start, from))
        }
        let audioEnd = runtime.decodesQuickly ? nil : window.origin + Int64(window.audio.count)
        let words = words(result, origin: window.origin, audioEnd: audioEnd)
        // A window holding only this chunk needs no timings.
        if window.origin >= start, end == nil {
            return Piece(start: start, words: words ?? [], kept: 0..<(words?.count ?? 0),
                         untimed: result.text.trimmingCharacters(in: .whitespacesAndNewlines), speech: speech)
        }
        if words == nil, !runtime.decodesQuickly, result.text.isEmpty { return Piece(start: start, speech: speech) }
        guard let words else { return nil }
        let first = words.firstIndex { $0.start >= start - 1_600 } ?? words.count
        let last = end.flatMap { end in words.firstIndex { $0.start >= end - 1_600 } } ?? words.count
        return Piece(start: start, words: words, kept: first..<max(first, last), speech: speech)
    }

    /// Decodes a chunk. Whisper sometimes skips a stretch of speech, gives no usable word times, or takes the audio for another
    /// language and translates it, depending on where the audio starts and ends. So a slow engine's chunk without the words the
    /// previews heard is decoded once more with silence after it instead of the speech around it, in the take's language,
    /// unless the first decode is in one without spaces and may be right. That decode is kept, or the first, or the previews'
    /// words, whichever comes first without skipping speech. Nil only when the engine failed.
    private static func decodeChunk(_ window: (audio: [Float], origin: Int64), from start: Int64, before end: Int64? = nil,
                                    heard: [Word], language: String?, runtime: any PCMSpeechEngine,
                                    options: RecognitionOptions) async throws -> Piece? {
        guard !runtime.decodesQuickly else { return try await decode(window, from: start, before: end, runtime: runtime, options: options) }
        let piece = try? await decode(window, from: start, before: end, runtime: runtime, options: options)
        // Text without spaces can't be compared by its words.
        if let piece, piece.has(heard) || (unspacedLanguages.contains(language ?? "") && unspacedCharacters(piece.text) > 0) { return piece }
        try Task.checkCancellation()
        // The person may have changed to such a language. In the take's own, Whisper would translate it.
        let unspaced = piece.map { isUnspaced($0.windowText) } ?? false
        var alone: Piece?
        var audio = Array(window.audio[Int(start - window.origin)..<Int((end ?? window.origin + Int64(window.audio.count)) - window.origin)])
        audio += [Float](repeating: 0, count: min(blankRetrySamples, runtime.maximumWindowSamples - audio.count))
        // A full window that holds only the chunk would be decoded the same way again.
        if audio.count > window.audio.count || window.origin < start || end != nil {
            let options = RecognitionOptions(language: options.language ?? (unspaced ? nil : language), vocabulary: options.vocabulary)
            alone = try? await decode((audio, start), from: start, runtime: runtime, options: options)
            try Task.checkCancellation()
        }
        guard piece != nil || alone != nil else { return nil }
        if unspaced, let alone, isUnspaced(alone.windowText) { return alone }
        // Best first. One with under two thirds of the words of the fullest skipped speech.
        let partial = [alone, piece].allSatisfy { $0?.count ?? 0 == 0 } && Int64(heard.count) * 16_000 < piece?.speech ?? 0
        let hearings = [alone, piece, Piece(start: start, words: heard, kept: 0..<heard.count, partial: partial)].compactMap { $0 }
        let fullest = hearings.map(\.count).max() ?? 0
        return hearings.first { $0.count * 3 >= fullest * 2 }
    }

    /// Call only after capture and its ordered frame consumer have drained.
    public func finish() async throws -> TranscriptionResult? { try await finishWithDraft().result }

    /// Call only after capture and its ordered frame consumer have drained.
    public func finishWithDraft() async throws -> LiveEnding {
        finishing = true
        settledContinuation.finish()
        await inference?.value
        try checkCancellation()
        defer { continuation.finish() }
        if chunksUsable, let ending = try await finishChunks() { return ending }
        // Only the preview window's own decode below is limited to a window; chunks keep their own audio.
        if samples.count > maximumSamples { degrade(.decodeUnavailable, needsOriginal: true) }
        guard !samples.isEmpty else {
            return requiresFinalRecovery ? LiveEnding(nil) : LiveEnding(TranscriptionResult(text: committedText))
        }
        let trusted = !requiresFinalRecovery
        // A draft of text without spaces would only hold up the recording, which is seldom much longer to decode.
        guard trusted || (draftable && !unspaced) else { return LiveEnding(nil) }
        let runtime = try await engine.value
        try checkCancellation()
        let start = ContinuousClock.now
        let result: TranscriptionResult
        do { result = try await runtime.transcribe(samples: samples, options: options).spoken }
        catch is CancellationError { throw CancellationError() }
        catch {
            if trusted { degrade(.decodeFailed, needsOriginal: true) }
            return LiveEnding(nil)
        }
        let elapsed = Self.milliseconds(since: start)
        computeMilliseconds += elapsed
        try checkCancellation()
        let recover = { LiveEnding(nil, draft: self.draft(from: result), draftMilliseconds: elapsed) }
        guard trusted else { return recover() }
        if result.speechPresence == .notDetected {
            // An explicit no-speech result must not trigger an ungated second recognition.
            return previousText.isEmpty ? LiveEnding(TranscriptionResult(text: committedText, speechPresence: .notDetected)) : recover()
        }
        guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return recover() }
        if committed.isEmpty { return LiveEnding(TranscriptionResult(text: Self.join(settled, result.text))) }
        guard let words = words(result, origin: origin, end: received), let remainder = remainingWords(words) else {
            degrade(.overlapMismatch, needsOriginal: true)
            return recover()
        }
        return LiveEnding(TranscriptionResult(text: Self.join(settled, Self.text(committed + remainder))))
    }

    /// The closed chunks, then the open one decoded with the speech before it. Nil leaves key-up to the other paths.
    private func finishChunks() async throws -> LiveEnding? {
        let runtime = try await engine.value
        try checkCancellation()
        let start = ContinuousClock.now
        var heard = openPreviewWords()
        // The open chunk's window hears the speech before it anyway. So a slow engine's chunks that closed too shortly before
        // key-up to have been decoded join it, instead of each taking a decode first. So do those of a take without spaces.
        while slow, let last = chunks.last, decodedChunks < chunks.count || (unspaced && !heard.isEmpty), received - last.start <= Int64(maximumSamples) {
            last.piece.cancel()
            chunks.removeLast()
            chunkStart = last.start
            heard = last.heard + heard
        }
        var open: Piece?
        if received > chunkStart, let window = contextWindow(through: received), window.origin <= chunkStart {
            do {
                open = try await Self.decodeChunk(window, from: chunkStart, heard: heard, language: takeLanguage,
                                                  runtime: runtime, options: options)
            }
            catch is CancellationError { throw CancellationError() }
            catch { return nil }
        } else if received == chunkStart { open = Piece(start: chunkStart) }
        computeMilliseconds += Self.milliseconds(since: start)
        try checkCancellation()
        // Chunks are joined with spaces, and a word in a script without any may be a whole sentence, which one chunk's times can't
        // place, even one between words in another script. A quick engine hears all of the recording again nearly as soon.
        if !slow, !chunks.isEmpty {
            var pieces = [open].compactMap { $0 }
            for chunk in chunks { if let piece = await chunk.piece.value { pieces.append(piece) } }
            if pieces.contains(where: { Self.unspacedCharacters($0.windowText) > 0 }) { return LiveEnding(nil) }
        }
        guard let open, let text = await chunkText(then: open) else { return slow ? LiveEnding(nil) : nil }
        // A slow engine's chunks already took what the previews heard into account.
        if slow {
            // Only a take of one window gets another try when its speech gave no words, or just a few from the previews: the
            // recording is no longer than it.
            if chunks.isEmpty, open.partial || (text.isEmpty && open.speech != 0) { return LiveEnding(nil) }
            return LiveEnding(TranscriptionResult(text: text, speechPresence: text.isEmpty ? .notDetected : nil))
        }
        // Previews that heard words the decodes didn't keep leave the take to the other paths rather than drop them.
        if open.text.isEmpty, !openPreviewWords().isEmpty || (committed.isEmpty && previous.isEmpty && !previousText.isEmpty) { return nil }
        if text.isEmpty, !committed.isEmpty || !previousText.isEmpty || !settled.isEmpty { return nil }
        return LiveEnding(TranscriptionResult(text: text, speechPresence: text.isEmpty && open.speech == 0 ? .notDetected : nil))
    }

    /// The whole take as the window last heard it. When the window's words no longer line up with the committed
    /// ones, its own reading of the audio it holds replaces those committed words.
    private func draft(from result: TranscriptionResult) -> String? {
        guard draftable else { return nil }
        let text: String
        if let words = words(result, origin: origin, end: received), let remainder = remainingWords(words) {
            text = Self.join(settled, Self.text(committed + remainder))
        } else {
            let tail = result.speechPresence == .notDetected ? "" : result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            text = Self.join(settled, Self.join(Self.text(committed.filter { $0.end <= origin }), tail))
        }
        return text.isEmpty ? nil : text
    }

    /// Stop publishing previews immediately, while still accepting the capture's final frames.
    public func stopPreview() {
        previewStopped = true
        continuation.finish()
        settledContinuation.finish()
        // The final transcript would wait for the preview under way. A slow engine's is abandoned instead.
        guard inference != nil else { return }
        Task {
            guard let runtime = try? await engine.value, !runtime.decodesQuickly, let inference else { return }
            inference.cancel()
        }
    }

    public func cancel() async {
        cancelled = true
        inference?.cancel()
        for chunk in chunks { chunk.piece.cancel() }
        release?.cancel()
        continuation.finish()
        settledContinuation.finish()
        await inference?.value
        samples.removeAll()
    }

    private var committedText: String { Self.join(settled, Self.text(committed)) }

    private var unavailable: Bool { recoveryReason == .decodeUnavailable || recoveryReason == .modelPreviewUnavailable }

    private func scheduleIfNeeded() {
        guard !cancelled, !finishing, !previewStopped, !unavailable, inference == nil, !samples.isEmpty,
              received - lastScheduled >= (previousText.isEmpty ? 6_400 : 9_600) else { return }
        if samples.count > maximumSamples {
            // A skipped boundary starts a separate preview; original audio owns final continuity. At speaking pace, with
            // audio arriving no faster than real time since the last preview, the window keeps a third free: trimmed to a
            // full window, the next preview is past the limit again and clears what this one heard, so in fast speech
            // previews never commit a word or settle a pause again. A backlog that arrives faster than that still trims to
            // a full window, so the hard ceiling stops it.
            let keepingUp = Double(received - lastScheduled) <= Self.milliseconds(since: lastScheduledAt) * 16 * 1.5
            restartPreview(keeping: maximumSamples * (keepingUp ? 2 : 3) / 3)
        }
        let snapshot = samples
        let snapshotOrigin = origin
        let snapshotEnd = received
        let snapshotGeneration = generation
        lastScheduled = received
        lastScheduledAt = .now
        let engine = engine
        let options = options
        inference = Task { [weak self] in
            do {
                let runtime = try await engine.value
                try Task.checkCancellation()
                let start = ContinuousClock.now
                let result = try await runtime.transcribe(samples: snapshot, options: options).spoken
                try Task.checkCancellation()
                await self?.accept(result, origin: snapshotOrigin, end: snapshotEnd, generation: snapshotGeneration,
                                   milliseconds: Self.milliseconds(since: start))
            } catch {
                await self?.decodeFailed(generation: snapshotGeneration)
            }
        }
    }

    /// Starts the preview over from the latest `count` samples. A decode of it under way no longer counts. What it heard
    /// before them is kept to check the open chunk with.
    private func restartPreview(keeping count: Int) {
        degrade(.windowLimit, needsOriginal: true)
        if slow { heardBefore = openPreviewWords(before: received - Int64(count)) }
        discard(before: received - Int64(count))
        generation += 1
        previewHasGap = true
        draftable = false
        settled = ""
        committed = []
        previous = []
        previousText = ""
    }

    private func accept(_ result: TranscriptionResult, origin snapshotOrigin: Int64, end: Int64,
                        generation snapshotGeneration: Int, milliseconds: Double) {
        inference = nil
        computeMilliseconds += milliseconds
        guard !cancelled, !unavailable else { return }
        guard snapshotGeneration == generation else { scheduleIfNeeded(); return }
        consecutiveDecodeFailures = 0
        if let language = result.language { languages[language, default: 0] += 1 }
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if slow, !text.isEmpty {
            if Self.isUnspaced(text) { unspacedPreviews = min(3, unspacedPreviews + 1) } else if Self.unspacedCharacters(text) == 0 { unspacedPreviews -= 1 }
        }
        let endpoint: Bool
        if case .detected(let seconds) = result.speechPresence, seconds.isFinite, seconds >= 0,
           seconds <= Double(end - snapshotOrigin) / 16_000 {
            endpoint = end - snapshotOrigin - Int64(seconds * 16_000) >= 12_288
        } else { endpoint = false }

        if result.speechPresence == .notDetected, previousText.isEmpty,
           committed.allSatisfy({ $0.end <= snapshotOrigin }) {
            tentative = ""
            recoveryReason = previewHasGap ? .windowLimit : nil
            discard(before: max(origin, end - 8_000))
            publish()
        } else if let words = words(result, origin: snapshotOrigin, end: end) {
            if let remainder = remainingWords(words) {
                let agreement = zip(previous, remainder).prefix { old, new in
                    old.text == new.text && abs(old.end - new.end) <= 4_000
                }.count
                if endpoint, text == previousText, agreement == remainder.count {
                    let heard = committed + remainder
                    settled = Self.join(settled, Self.text(heard))
                    closeChunk(at: max(chunkStart, end - 8_000), pause: true, heard: (heardBefore + heard).filter { $0.start >= chunkStart - 1_600 })
                    committed = []
                    previous = []
                    previousText = ""
                    tentative = ""
                    // Keep onset context and any newer frames that arrived during this decode.
                    discard(before: max(origin, end - 8_000))
                } else {
                    let stable = remainder.prefix(agreement).prefix { $0.end <= end - 32_000 }
                    committed.append(contentsOf: stable)
                    previous = Array(remainder.dropFirst(stable.count))
                    previousText = text
                    tentative = Self.text(previous)
                    if let last = committed.last {
                        let overlapStart = last.end - 24_000
                        let wordStart = committed.first { $0.end > overlapStart }?.start ?? overlapStart
                        discard(before: max(origin, wordStart))
                    }
                    closeLongChunk()
                }
                recoveryReason = previewHasGap ? .windowLimit : nil
                publish()
            } else {
                // Re-decode retained audio instead of permanently latching a stale suffix.
                committed.removeAll { $0.end > snapshotOrigin }
                previous = words
                closeLongChunk()
                previousText = text
                tentative = text
                degrade(.overlapMismatch, needsOriginal: true)
            }
        } else if committed.isEmpty {
            // Whole-hypothesis agreement plus a speech endpoint can settle output without timings.
            if endpoint, !text.isEmpty, text == previousText {
                settled = Self.join(settled, text)
                closeChunk(at: max(chunkStart, end - 8_000), pause: true,
                           heard: text.split(whereSeparator: \.isWhitespace).map { Word(text: String($0), start: chunkStart, end: chunkStart) })
                previousText = ""
                tentative = ""
                discard(before: max(origin, end - 8_000))
                recoveryReason = previewHasGap ? .windowLimit : nil
            } else {
                previousText = text
                tentative = text
                recoveryReason = previewHasGap ? .windowLimit : (text.isEmpty ? nil : .timingUnavailable)
            }
            previous = []
            publish()
        } else { degrade(.timingUnavailable, needsOriginal: true) }
        scheduleIfNeeded()
    }

    /// The words of a new decode after the committed words still inside the window. A word matches across decodes
    /// within a quarter second, ignoring case and the edge punctuation its new right context can change ("it," with
    /// more speech after it, "it." at the end). Committed words keep their text.
    private func remainingWords(_ words: [Word]) -> [Word]? {
        let overlap = committed.filter { $0.end > origin }
        guard let first = overlap.first else { return words }
        guard var index = words.indices.first(where: { Self.sameWord(words[$0], first) }) else { return nil }
        for old in overlap {
            guard index < words.count, Self.sameWord(words[index], old) else { return nil }
            index += 1
        }
        return Array(words.dropFirst(index))
    }

    private static func sameWord(_ new: Word, _ old: Word) -> Bool {
        abs(new.end - old.end) <= 4_000 && identity(new.text) == identity(old.text)
    }

    private static func identity(_ word: String) -> String {
        let core = word.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols))
        return core.isEmpty ? word : core
    }

    private func discard(before position: Int64) {
        let count = min(samples.count, max(0, Int(position - origin)))
        if count > 0 { samples.removeFirst(count); origin += Int64(count) }
    }

    private func decodeFailed(generation snapshotGeneration: Int) {
        inference = nil
        // An abandoned preview isn't a failure.
        guard !cancelled, !unavailable, !Task.isCancelled else { return }
        if snapshotGeneration == generation {
            consecutiveDecodeFailures += 1
            degrade(consecutiveDecodeFailures < 3 ? .decodeFailed : .decodeUnavailable,
                    needsOriginal: consecutiveDecodeFailures >= 3)
        }
        scheduleIfNeeded()
    }

    private func degrade(_ reason: LiveRecoveryReason, needsOriginal: Bool) {
        requiresFinalRecovery = requiresFinalRecovery || needsOriginal
        guard !unavailable else { return }
        recoveryReason = reason
        if unavailable {
            inference?.cancel()
            samples.removeAll()
            draftable = false
            chunking = false
        }
        publish()
    }

    private func publish() {
        continuation.yield(LiveTranscript(committedText: committedText,
            tentativeText: (committedText.isEmpty || tentative.isEmpty ? "" : " ") + tentative,
            recoveryReason: recoveryReason))
    }

    private func checkCancellation() throws {
        guard !cancelled else { throw CancellationError() }
        try Task.checkCancellation()
    }

    private struct Word: Sendable {
        var text: String
        var start: Int64
        var end: Int64
    }

    /// What a decode heard of a chunk: all the words in its window, and which of them are the chunk's.
    private struct Piece: Sendable {
        let start: Int64
        var words: [Word] = []
        var kept = 0..<0
        /// Its text as decoded, when its window held only the chunk and none of it has been left to a neighbour.
        var untimed: String?
        /// How many samples of the chunk someone speaks in, or nil when the engine doesn't say.
        var speech: Int64?
        /// Whether no decode of it gave any words, and the previews heard under one a second of speech.
        var partial = false

        var text: String { untimed ?? LiveTranscriber.text(Array(words[kept])) }
        /// Its window's text, as its own words may be part of one that started before it.
        var windowText: String { untimed ?? LiveTranscriber.text(words) }
        var count: Int { text.split(whereSeparator: \.isWhitespace).count }

        /// Whether it has the words another decode of its audio heard, give or take two or a tenth of them. Without any words, it
        /// has them only when nobody spoke.
        func has(_ heard: [Word]) -> Bool {
            var words: [String: Int] = [:]
            for word in text.split(whereSeparator: \.isWhitespace) { words[identity(String(word)), default: 0] += 1 }
            if words.isEmpty { return heard.isEmpty && speech == 0 }
            let missing = heard.count { word in
                let word = identity(word.text)
                guard let left = words[word], left > 0 else { return true }
                words[word] = left - 1
                return false
            }
            return missing < 3 || missing * 10 <= heard.count
        }
    }

    private func words(_ result: TranscriptionResult, origin: Int64, end: Int64) -> [Word]? {
        Self.words(result, origin: origin, audioEnd: slow ? end : nil)
    }

    /// Whisper can time a word past the end of its audio, so those times are cut to `audioEnd`.
    private static func words(_ result: TranscriptionResult, origin: Int64, audioEnd: Int64?) -> [Word]? {
        var words: [Word] = []
        var boundary = true
        for token in result.tokens {
            if token.text == "<blank>" || token.text == "<pad>" { continue }
            guard token.startSeconds.isFinite, token.endSeconds.isFinite,
                  token.startSeconds >= 0, token.endSeconds >= token.startSeconds,
                  token.endSeconds <= 16 || audioEnd != nil else { return nil }
            let start = min(audioEnd ?? .max, origin + Int64(token.startSeconds * 16_000))
            let end = min(audioEnd ?? .max, origin + Int64(token.endSeconds * 16_000))
            // Timing tokens can contain normalized spaces, standalone boundaries or punctuation pieces.
            for character in token.text.replacingOccurrences(of: "▁", with: " ") {
                if character.isWhitespace { boundary = true; continue }
                if boundary || words.isEmpty { words.append(Word(text: String(character), start: start, end: end)) }
                else { words[words.count - 1].text.append(character); words[words.count - 1].end = max(words[words.count - 1].end, end) }
                boundary = false
            }
        }
        guard !words.isEmpty,
              text(words) == result.text.split(whereSeparator: \.isWhitespace).joined(separator: " ") else { return nil }
        return words
    }

    /// Silence appended when a window decodes to nothing; see `decode`.
    private static let blankRetrySamples = 4_000

    private static func text(_ words: [Word]) -> String { words.map(\.text).joined(separator: " ") }
    private static func join(_ prefix: String, _ tail: String) -> String {
        [prefix, tail].filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: .now).components
        return Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
    }
}

private extension TranscriptionResult {
    /// Without words nobody said. Whisper makes up sentences in quiet audio, and around a cough or a click the detector takes
    /// for speech. Real words lie within half a second of speech, and the fastest talkers say about six a second. So other
    /// words are dropped, and so are all of those at a stretch of speech much too short for them.
    var spoken: TranscriptionResult {
        guard let speech, !tokens.isEmpty else { return self }
        // Stretches less than a second apart count as one: a word's time can be that far off.
        var stretches: [(speech: Range<Double>, seconds: Double, words: [Range<Int>])] = []
        for next in speech {
            if let last = stretches.last, next.lowerBound - last.speech.upperBound < 1 {
                stretches[stretches.count - 1].speech = last.speech.lowerBound..<next.upperBound
                stretches[stretches.count - 1].seconds += next.upperBound - next.lowerBound
            } else { stretches.append((next, next.upperBound - next.lowerBound, [])) }
        }
        // Tokens written together stay together, or a character timed wrong would go missing from a Chinese or Japanese sentence.
        let starts = tokens.indices.filter { $0 == 0 || tokens[$0].text.first?.isWhitespace == true }
        for (start, end) in zip(starts, starts.dropFirst() + [tokens.count]) {
            if let at = stretches.firstIndex(where: { stretch in
                tokens[start..<end].contains { $0.startSeconds <= stretch.speech.upperBound + 0.5 && $0.endSeconds >= stretch.speech.lowerBound - 0.5 }
            }) { stretches[at].words.append(start..<end) }
        }
        let said = stretches.filter { Double($0.words.count) <= 2 + $0.seconds * 8 }.flatMap(\.words).flatMap { tokens[$0] }
        guard said.count < tokens.count else { return self }
        guard !said.isEmpty else {
            // Without a word anywhere near the speech, Whisper may have timed what was said wrong. Then somebody still spoke, so
            // the audio gets another decode.
            let unheard = stretches.allSatisfy(\.words.isEmpty)
            return .init(text: "", speechPresence: unheard ? speechPresence : .notDetected, dictionaryUsage: dictionaryUsage,
                         speech: unheard ? speech : nil, language: language)
        }
        return .init(text: said.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines), tokens: said,
                     speechPresence: speechPresence, dictionaryUsage: dictionaryUsage, speech: speech, language: language)
    }
}
