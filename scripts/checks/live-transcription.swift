import Foundation

actor SignalPCM: PCMSpeechEngine {
    nonisolated let identifier = "check"
    nonisolated let maximumWindowSamples = 240_000
    private let timings: Bool
    private var failures: Int
    private(set) var calls = 0
    private(set) var largestWindow = 0
    private(set) var optionsUsed: [RecognitionOptions] = []
    init(timings: Bool = true, failures: Int = 0) { self.timings = timings; self.failures = failures }
    func prepare() async throws {}
    func unload() async {}
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult { fatalError("File recovery is checked separately") }
    func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult {
        optionsUsed.append(options)
        calls += 1
        largestWindow = max(largestWindow, samples.count)
        precondition(samples.count <= maximumWindowSamples)
        if failures > 0 { failures -= 1; throw CheckError.decode }
        var pieces: [TranscriptionToken] = []
        var text: [String] = []
        var lastEnd = 0
        for (signal, word) in [(Float(0.1), "hello world."), (Float(0.2), "Second sentence."), (Float(0.3), "yeah")] {
            guard let first = samples.firstIndex(of: signal), let last = samples.lastIndex(of: signal) else { continue }
            text.append(word)
            // One timing piece deliberately contains multiple normalized word boundaries.
            pieces.append(.init(text: " " + word, startSeconds: Double(first) / 16_000,
                                endSeconds: Double(last + 1) / 16_000, confidence: 1))
            lastEnd = max(lastEnd, last + 1)
        }
        if text.isEmpty { return .init(text: "", speechPresence: .notDetected) }
        return .init(text: text.joined(separator: " "), tokens: timings ? pieces : [],
                     speechPresence: .detected(endSeconds: Double(lastEnd) / 16_000))
    }
    enum CheckError: Error { case decode }
}

actor Values {
    private(set) var values: [LiveTranscript] = []
    func add(_ value: LiveTranscript) { values.append(value) }
}

actor SlowUntimedPCM: PCMSpeechEngine {
    nonisolated let identifier = "slow-check"
    nonisolated let maximumWindowSamples = 240_000
    private let delay: Duration
    private(set) var calls = 0
    private(set) var largestWindow = 0
    init(delay: Duration) { self.delay = delay }
    func prepare() async throws {}
    func unload() async {}
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult { fatalError() }
    func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult {
        calls += 1
        largestWindow = max(largestWindow, samples.count)
        precondition(samples.count <= maximumWindowSamples)
        try await Task.sleep(for: delay)
        return .init(text: samples.last == 0.2 ? "Second sentence." : "hello world.")
    }
}

actor ScriptedPCM: PCMSpeechEngine {
    enum FinalOverlap: Sendable { case unchanged, caseOnly, punctuationOnly, interiorWord, leadingFragment }
    nonisolated let identifier = "check"
    nonisolated let maximumWindowSamples = 240_000
    private let empty: Bool
    private let finalOverlap: FinalOverlap
    private var calls = 0
    private(set) var lastWindow = 0
    init(empty: Bool = false, finalOverlap: FinalOverlap = .unchanged) { self.empty = empty; self.finalOverlap = finalOverlap }
    func prepare() async throws {}
    func unload() async {}
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult { fatalError("File path is checked separately") }
    func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult {
        precondition(samples.count <= maximumWindowSamples)
        if empty { return TranscriptionResult(text: "") }
        calls += 1
        lastWindow = samples.count
        var text = "hello world tail"
        var tokens: [TranscriptionToken] = [
            .init(text: "▁hel", startSeconds: 0, endSeconds: 0.2, confidence: 1),
            .init(text: "lo", startSeconds: 0.2, endSeconds: 0.5, confidence: 1),
            .init(text: " ", startSeconds: 0.5, endSeconds: 0.6, confidence: 1),
            .init(text: "world", startSeconds: 0.6, endSeconds: 1, confidence: 1),
            .init(text: " tail", startSeconds: 2.5, endSeconds: finalOverlap == .caseOnly ? 4 : 3, confidence: 1)
        ]
        if calls >= 3 {
            switch finalOverlap {
            case .unchanged: break
            case .caseOnly:
                text = "Hello WORLD tail"
                tokens[0] = .init(text: "▁Hel", startSeconds: 0, endSeconds: 0.2, confidence: 1)
                tokens[3] = .init(text: "WORLD", startSeconds: 0.6, endSeconds: 1, confidence: 1)
            case .punctuationOnly:
                // More speech after a word can move a sentence break; the words themselves are unchanged.
                text = "hello, world. tail"
                tokens[1] = .init(text: "lo,", startSeconds: 0.2, endSeconds: 0.5, confidence: 1)
                tokens[3] = .init(text: "world.", startSeconds: 0.6, endSeconds: 1, confidence: 1)
            case .interiorWord:
                text = "hello extra world tail"
                tokens.insert(.init(text: " extra", startSeconds: 0.52, endSeconds: 0.58, confidence: 1), at: 2)
            case .leadingFragment:
                text = "fragment hello world tail"
                tokens.insert(.init(text: " fragment", startSeconds: 0, endSeconds: 0.02, confidence: 1), at: 0)
            }
        }
        return TranscriptionResult(text: text, tokens: tokens)
    }
}


actor WordSequencePCM: PCMSpeechEngine {
 nonisolated let identifier = "sequence"
 nonisolated let maximumWindowSamples = 240_000
 func prepare() async throws {}
 func unload() async {}
 func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult { fatalError() }
 func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult {
  var tokens: [TranscriptionToken] = []
  var start = 0
  while start < samples.count {
   let marker = samples[start]
   var end = start + 1
   while end < samples.count && samples[end] == marker { end += 1 }
   let word = "word" + String(Int((marker * 100).rounded()))
   tokens.append(.init(text: " " + word, startSeconds: Double(start) / 16_000, endSeconds: Double(end) / 16_000, confidence: 1))
   start = end
  }
  return .init(text: tokens.map { $0.text }.joined().trimmingCharacters(in: .whitespaces), tokens: tokens)
 }
}

/// Words separated by short silences, too short to settle as a pause: `marker` runs are words, zeros are gaps.
/// With `frame`, times snap to a grid of that many samples from the window's start, as Parakeet's 80 ms frames do, so
/// decodes of windows that start at different places time the same word differently.
actor GappedWordsPCM: PCMSpeechEngine {
    nonisolated let identifier = "gapped"
    nonisolated let maximumWindowSamples = 240_000
    nonisolated let decodesQuickly: Bool
    private let frame: Int
    private var muted = false
    private var lost: Int?
    private var skipped: (words: ClosedRange<Int>, beside: Int, instead: String?)?
    private var overrun = 0.0
    private var collapsing: Int?
    private var inventing = false
    private var needed: Int?
    private var wavering = false
    private var mistimed = 0
    private var unspaced = 0..<0
    private(set) var misheard = 0
    private(set) var holding = false
    private(set) var held = 0
    private(set) var stopped = 0
    private(set) var calls = 0
    private(set) var largestWindow = 0
    init(frame: Int = 1, quick: Bool = true) { self.frame = frame; decodesQuickly = quick }
    /// Later decodes hear nothing, as if the last words were lost.
    func mute() { muted = true }
    /// Later decodes detect speech in this word but don't recognize it.
    func lose(_ word: Int) { lost = word }
    /// Later decodes that also hear the word `beside` miss `words`, as Whisper can skip a stretch in one window and not in
    /// another. Or they have `instead` for each, as when it takes the audio for another language, unless told which it is.
    func skip(_ words: ClosedRange<Int>, beside: Int, instead: String? = nil) { skipped = (words, beside, instead) }
    /// Later decodes time the end of their last word this many seconds late, even past the end of the audio.
    func overrun(by seconds: Double) { overrun = seconds }
    /// Later decodes that also hear this word write any word said again only once.
    func collapse(beside word: Int) { collapsing = word }
    /// Later decodes make up five words in the middle of any silence of three seconds or more.
    func invent() { inventing = true }
    /// A sound taken for speech. Each decode makes up a dozen words around it.
    static let click: Float = 0.99
    /// Later decodes that don't hear this word never end, unless cancelled.
    func hold(without word: Int) { needed = word }
    /// Every other decode ends its words 0.3 seconds late, so no two in a row agree.
    func waver() { wavering = true }
    /// The next decodes, this many, time every word two seconds late.
    func mistime(_ count: Int) { mistimed = count }
    /// Later decodes write these words as two Chinese characters each, without spaces, or translate them when told it's English.
    func unspace(_ words: Range<Int>) { unspaced = words }
    static func unspaced(_ word: Int) -> String { String(repeating: Character(UnicodeScalar(0x4E00 + word)!), count: 2) }
    /// The next decodes, this many, take the other language for the one spoken, all along.
    func mishear(_ count: Int) { misheard = count }
    /// Whether later decodes wait to be cancelled or let go.
    func hold(_ holding: Bool) { self.holding = holding }
    func prepare() async throws {}
    func unload() async {}
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult { fatalError() }
    func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult {
        largestWindow = max(largestWindow, samples.count)
        calls += 1
        if holding { held += 1 }
        while holding {
            do { try await Task.sleep(for: .milliseconds(1)) } catch { stopped += 1; throw error }
        }
        if muted { return .init(text: "", speechPresence: .notDetected) }
        let snap = { (sample: Int) in Double(Int((Double(sample) / Double(self.frame)).rounded()) * self.frame) / 16_000 }
        var tokens: [TranscriptionToken] = [], sounds: [Range<Double>] = []
        func makeUp(_ count: Int, from start: Double) {
            for index in 0..<count {
                tokens.append(.init(text: " invented", startSeconds: start + Double(index) / 10, endSeconds: start + Double(index + 1) / 10, confidence: 1))
            }
        }
        var start = 0
        while start < samples.count {
            let marker = samples[start]
            var end = start + 1
            while end < samples.count && samples[end] == marker { end += 1 }
            if marker == 0, inventing, end - start >= 48_000 { makeUp(5, from: Double(start + end) / 32_000) }
            if marker != 0 { sounds.append(Double(start) / 16_000..<Double(end) / 16_000) }
            if marker == Self.click { makeUp(12, from: max(0, Double(start) / 16_000 - 0.5)) } else if marker != 0 {
                tokens.append(.init(text: " word" + String(Int((marker * 100).rounded())), startSeconds: snap(start),
                                    endSeconds: max(snap(start), snap(end)) + (wavering && calls % 2 == 0 ? 0.3 : 0), confidence: 1))
            }
            start = end
        }
        let presence = sounds.last.map { SpeechPresence.detected(endSeconds: $0.upperBound) } ?? .notDetected
        if presence == .notDetected { return .init(text: "", speechPresence: .notDetected) }
        if let needed, !tokens.contains(where: { $0.text == " word\(needed)" }) { while true { try await Task.sleep(for: .milliseconds(1)) } }
        func hears(_ word: Int) -> Bool { tokens.contains { $0.text == " word\(word)" } }
        if let skipped, hears(skipped.beside), skipped.instead == nil || options.language == nil {
            tokens = tokens.compactMap { token in
                guard skipped.words.contains(where: { token.text == " word\($0)" }) else { return token }
                return skipped.instead.map { .init(text: " " + $0, startSeconds: token.startSeconds, endSeconds: token.endSeconds, confidence: 1) }
            }
        }
        if let collapsing, hears(collapsing) {
            var said: Set<String> = []
            tokens.removeAll { !said.insert($0.text).inserted }
        }
        if overrun > 0, let last = tokens.popLast() {
            tokens.append(.init(text: last.text, startSeconds: last.startSeconds, endSeconds: last.endSeconds + overrun, confidence: 1))
        }
        if mistimed > 0 {
            mistimed -= 1
            tokens = tokens.map { .init(text: $0.text, startSeconds: $0.startSeconds + 2, endSeconds: $0.endSeconds + 2, confidence: 1) }
        }
        if let lost { tokens.removeAll { $0.text == " word\(lost)" } }
        if misheard > 0 || !unspaced.isEmpty {
            var spaced = true
            var end = 0.0
            tokens = tokens.map { token in
                if token.startSeconds > end + 0.2 { spaced = true }
                end = token.endSeconds
                guard let word = Int(token.text.drop { !$0.isNumber }), misheard > 0 ? unspaced.isEmpty : unspaced.contains(word) else { spaced = true; return token }
                defer { spaced = options.language == "en" }
                return .init(text: options.language == "en" ? " translated" : (spaced ? " " : "") + Self.unspaced(word), startSeconds: token.startSeconds, endSeconds: token.endSeconds, confidence: 1)
            }
            misheard = max(0, misheard - 1)
        }
        let chinese = tokens.count { $0.text.unicodeScalars.contains { $0.value >= 0x4E00 } } * 2 > tokens.count
        let text = tokens.map { $0.text }.joined().trimmingCharacters(in: .whitespaces)
        return .init(text: text, tokens: tokens, speechPresence: presence, speech: decodesQuickly ? nil : sounds,
                     language: decodesQuickly ? nil : chinese ? "zh" : "en")
    }
}

/// A slow engine as Whisper is one: one decode at a time, first come first served, that stops part way when cancelled.
/// `script` says what each decode hears, nil for one that fails; the last entry repeats. The decode numbered `holding`,
/// and any after it, waits for `letGo`, so key-up lands inside it however slowly the machine runs.
actor QueuedPCM: PCMSpeechEngine {
    nonisolated let identifier = "queued"
    nonisolated let maximumWindowSamples = 240_000
    nonisolated let decodesQuickly: Bool
    private let script: [String?]
    private var holding: Int
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var started = 0
    private(set) var finished = 0
    init(_ script: [String?], holding: Int = 0, quick: Bool = false) { self.script = script; self.holding = holding; decodesQuickly = quick }
    func letGo() { holding = .max }
    /// Whether the engine is free, or gets free within five seconds.
    func comesFree() async throws -> Bool {
        for _ in 0..<1_000 where busy { try await Task.sleep(for: .milliseconds(5)) }
        return !busy && waiters.isEmpty
    }
    func prepare() async throws {}
    func unload() async {}
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult { fatalError() }
    func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult {
        if busy { await withCheckedContinuation { waiters.append($0) } } else { busy = true }
        defer { if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() } }
        try Task.checkCancellation()
        let number = started
        started += 1
        while number >= holding { try await Task.sleep(for: .milliseconds(1)) }
        finished += 1
        guard let text = script[min(number, script.count - 1)] else { throw SignalPCM.CheckError.decode }
        let tokens = text.split(separator: " ").enumerated().map { index, word in
            TranscriptionToken(text: " " + word, startSeconds: Double(index) / 10, endSeconds: Double(index + 1) / 10, confidence: 1)
        }
        let end = Double(samples.count) / 16_000
        return .init(text: text, tokens: tokens, speechPresence: .detected(endSeconds: end), speech: decodesQuickly ? nil : [0..<end])
    }
}

@main
struct LiveTranscriptionCheck {
    static func verify(_ condition: Bool, _ message: String) { precondition(condition, message) }
    /// Waits up to five seconds, so a check that can't pass fails by name instead of hanging.
    static func wait(_ message: String, until condition: () async -> Bool) async throws {
        for _ in 0..<1_000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        verify(await condition(), message)
    }
    static func feed(_ signal: Float, seconds: Double, live: LiveTranscriber, position: inout Int64) async throws {
        var remaining = Int(seconds * 16_000)
        while remaining > 0 {
            let count = min(6_400, remaining)
            await live.append([Float](repeating: signal, count: count), at: position)
            position += Int64(count)
            remaining -= count
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    static func main() async throws {
        let runtime = SignalPCM()
        let live = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { runtime })
        let values = Values()
        let collector = Task { for await value in live.updates { await values.add(value) } }
        var position: Int64 = 0
        try await feed(0, seconds: 10, live: live, position: &position)
        verify(await values.values.allSatisfy { $0.committedText.isEmpty && $0.tentativeText.isEmpty }, "Quiet delayed onset fabricated text")
        try await feed(0.1, seconds: 1.2, live: live, position: &position)
        try await feed(0, seconds: 9, live: live, position: &position)
        verify(await values.values.contains { $0.committedText == "hello world." && $0.tentativeText.isEmpty }, "Sentence did not settle during the pause")
        try await feed(0.2, seconds: 1.2, live: live, position: &position)
        try await feed(0, seconds: 12, live: live, position: &position)
        let final = try await live.finish()
        await collector.value
        verify(final?.text == "hello world. Second sentence.", "Long pauses lost or duplicated speech")
        verify(await values.values.contains { $0.committedText == "hello world. Second sentence." }, "Second sentence only appeared at release")
        verify(!(await live.requiresFinalRecovery), "Normal pauses needlessly required full-file catch-up")
        verify(await runtime.largestWindow <= 240_000, "Retained resource bound exceeded")

        let preferred = RecognitionOptions(language: "pl", vocabulary: ["Postgres", "CodeRabbit"])
        let languageRuntime = SignalPCM()
        let languageLive = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { languageRuntime }, options: preferred)
        var languagePosition: Int64 = 0
        try await feed(0.1, seconds: 1.2, live: languageLive, position: &languagePosition)
        _ = try await languageLive.finish()
        let used = await languageRuntime.optionsUsed
        verify(!used.isEmpty && used.allSatisfy { $0 == preferred }, "Preview and final window did not preserve language and dictionary")

        let batchRuntime = SignalPCM()
        let batchOnly = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { batchRuntime }, options: preferred, previewAvailable: false)
        await batchOnly.append([Float](repeating: 0.1, count: 480_000), at: 0)
        verify(try await batchOnly.finish() == nil, "Batch-only model lost original-file recovery")
        verify(await batchOnly.requiresFinalRecovery, "Batch-only model did not request file recovery")
        verify(await batchRuntime.calls == 0, "Batch-only model decoded or buffered live windows")

        let sequence = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { WordSequencePCM() }, maximumWindowSamples: 96_000)
        var sequencePosition: Int64 = 0
        for word in 1...80 { try await feed(Float(word) / 100, seconds: 0.4, live: sequence, position: &sequencePosition) }
        let sequenceResult = try await sequence.finish()
        verify(sequenceResult?.text == (1...80).map { "word" + String($0) }.joined(separator: " "), "Continuous speech lost or duplicated words at retained boundaries")
        verify(!(await sequence.requiresFinalRecovery), "Continuous timed speech fell back instead of advancing")

        // Speech with only short gaps never settles a pause, yet each chunk closes between words as it nears a window and
        // is decoded in the background, so key-up decodes only the last one and nothing is lost or repeated.
        let gappedRuntime = GappedWordsPCM()
        let gapped = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { gappedRuntime })
        var gappedPosition: Int64 = 0
        for word in 1...40 {
            try await feed(Float(word) / 100, seconds: 0.4, live: gapped, position: &gappedPosition)
            try await feed(0, seconds: 0.2, live: gapped, position: &gappedPosition)
        }
        let gappedFinal = try await gapped.finish()
        let chunked = await gapped.chunkDiagnostics()
        verify(gappedFinal?.text == (1...40).map { "word" + String($0) }.joined(separator: " "), "Chunked speech lost or repeated words")
        verify(chunked.chunks >= 1 && chunked.chunking, "Long speech without pauses did not close a chunk between words")
        verify(await gappedRuntime.largestWindow <= 240_000, "A chunk decode exceeded one window")

        // At key-up the audio received so far decodes as the final transcript will, so cleanup can start while capture
        // closes; with nothing said after key-up, both have the same words.
        let keyUpRuntime = GappedWordsPCM()
        let keyUpLive = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { keyUpRuntime })
        var keyUpPosition: Int64 = 0
        for word in 1...6 {
            try await feed(Float(word) / 100, seconds: 0.4, live: keyUpLive, position: &keyUpPosition)
            try await feed(0, seconds: 0.2, live: keyUpLive, position: &keyUpPosition)
        }
        await keyUpLive.stopPreview()
        let keyUpText = await keyUpLive.releaseText()
        try await feed(0, seconds: 0.1, live: keyUpLive, position: &keyUpPosition)
        let keyUpFinal = try await keyUpLive.finish()
        verify(keyUpText != nil && keyUpText == keyUpFinal?.text, "The key-up decode differed from the final transcript of the same words")
        let batchKeyUp = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { keyUpRuntime }, previewAvailable: false)
        await batchKeyUp.append([Float](repeating: 0.01, count: 16_000), at: 0)
        verify(await batchKeyUp.releaseText() == nil, "A take without live chunks drafted at key-up")

        // Each decode times words on its own 80 ms grid, so the same word's start differs between decodes; a short word
        // beside a boundary must still land in exactly one chunk.
        let jitteredRuntime = GappedWordsPCM(frame: 1_280)
        let jittered = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { jitteredRuntime })
        var jitteredPosition: Int64 = 0
        for word in 1...40 {
            try await feed(Float(word) / 100, seconds: word.isMultiple(of: 2) ? 0.06 : 0.4, live: jittered, position: &jitteredPosition)
            try await feed(0, seconds: 0.15, live: jittered, position: &jitteredPosition)
        }
        let jitteredFinal = try await jittered.finish()
        verify(jitteredFinal?.text == (1...40).map { "word" + String($0) }.joined(separator: " "), "Differently timed decodes lost or repeated a word at a chunk boundary")
        verify(await jittered.chunkDiagnostics().chunks >= 1, "Jittered speech never closed a chunk")

        // Words the previews heard after a pause, which the key-up decode loses, send the take to the original recording
        // instead of ending on the earlier chunk alone.
        let lossyRuntime = GappedWordsPCM()
        let lossy = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { lossyRuntime })
        var lossyPosition: Int64 = 0
        for word in 1...3 {
            try await feed(Float(word) / 100, seconds: 0.4, live: lossy, position: &lossyPosition)
            try await feed(0, seconds: 0.2, live: lossy, position: &lossyPosition)
        }
        try await feed(0, seconds: 9, live: lossy, position: &lossyPosition)
        try await Task.sleep(for: .milliseconds(100))
        verify(await lossy.chunkDiagnostics().pauses == 1, "The pause did not close a chunk")
        for word in 4...5 {
            try await feed(Float(word) / 100, seconds: 0.4, live: lossy, position: &lossyPosition)
            try await feed(0, seconds: 0.2, live: lossy, position: &lossyPosition)
            try await Task.sleep(for: .milliseconds(50))
        }
        await lossyRuntime.mute()
        verify(try await lossy.finish() == nil, "Key-up dropped words the previews heard after the last pause")

        for variation in [ScriptedPCM.FinalOverlap.unchanged, .caseOnly, .punctuationOnly, .interiorWord, .leadingFragment] {
            let script = ScriptedPCM(finalOverlap: variation)
            let revised = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { script })
            let revisedValues = Values()
            let revisedCollector = Task { for await value in revised.updates { await revisedValues.add(value) } }
            await revised.append([Float](repeating: 0.1, count: 64_000), at: 0)
            try await Task.sleep(for: .milliseconds(20))
            await revised.append([Float](repeating: 0.1, count: 9_600), at: 64_000)
            try await Task.sleep(for: .milliseconds(20))
            if variation == .caseOnly {
                await revised.append([Float](repeating: 0.1, count: 9_600), at: 73_600)
                try await Task.sleep(for: .milliseconds(20))
            }
            let final = try await revised.finishWithDraft().result
            await revisedCollector.value
            // Key-up decodes everything since the last pause in one window, so its reading is the final text however
            // the previews' seams lined up, including a word they heard differently (interiorWord).
            let reading = ["hello world tail", "Hello WORLD tail", "hello, world. tail", "hello extra world tail", "fragment hello world tail"]
            let index = [ScriptedPCM.FinalOverlap.unchanged, .caseOnly, .punctuationOnly, .interiorWord, .leadingFragment].firstIndex(of: variation)!
            verify(final?.text == reading[index], "Key-up did not take the whole segment's reading")
            verify(await script.lastWindow == (variation == .caseOnly ? 83_200 : 73_600), "Key-up decoded a tail instead of everything since the pause")
            if variation == .punctuationOnly {
                verify(!(await revised.requiresFinalRecovery), "Punctuation moving at the seam required original-file recovery")
            }
            if variation == .caseOnly {
                let snapshots = await revisedValues.values
                verify(snapshots.last?.committedText == "hello world", "Case-only overlap regressed or recased committed text")
                verify(snapshots.allSatisfy { $0.recoveryReason == nil }, "Case-only overlap needlessly required recovery")
                verify(!(await revised.requiresFinalRecovery), "Case-only overlap required original-file recovery")
            }
        }

        // Whole-hypothesis agreement can settle at an endpoint without invented token timings.
        let untimed = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { SignalPCM(timings: false) })
        var untimedPosition: Int64 = 0
        try await feed(0.3, seconds: 0.4, live: untimed, position: &untimedPosition)
        try await feed(0, seconds: 9, live: untimed, position: &untimedPosition)
        verify(try await untimed.finish()?.text == "yeah", "Untimed short speech was lost")

        // Same runtime, fresh live sessions: quiet and short words cannot carry over.
        for signal in [Float(0), Float(0.3), Float(0), Float(0.3)] {
            let reset = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { runtime })
            var resetPosition: Int64 = 0
            try await feed(signal, seconds: 0.4, live: reset, position: &resetPosition)
            verify(try await reset.finish()?.text == (signal == 0 ? "" : "yeah"), "Warm/cold reset or legitimate short word failed")
        }

        let retry = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { SignalPCM(failures: 1) })
        let retryValues = Values()
        let retryCollector = Task { for await value in retry.updates { await retryValues.add(value) } }
        var retryPosition: Int64 = 0
        try await feed(0.1, seconds: 1.2, live: retry, position: &retryPosition)
        try await feed(0, seconds: 3, live: retry, position: &retryPosition)
        verify(try await retry.finish()?.text == "hello world.", "Recoverable decode froze the session")
        await retryCollector.value
        verify(await retryValues.values.contains { $0.recoveryReason == .decodeFailed }, "Decode failure was silent")
        verify(await retryValues.values.contains { $0.recoveryReason == nil && !$0.committedText.isEmpty }, "Preview never recovered")

        let brokenRuntime = SignalPCM(failures: 20)
        let broken = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { brokenRuntime })
        let brokenValues = Values()
        let brokenCollector = Task { for await value in broken.updates { await brokenValues.add(value) } }
        var brokenPosition: Int64 = 0
        try await feed(0.1, seconds: 32, live: broken, position: &brokenPosition)
        verify(await brokenRuntime.calls == 3, "Persistent failure retried without a bound")
        verify(try await broken.finish() == nil, "Persistent failure did not request original-file recovery")
        await brokenCollector.value
        verify(await brokenValues.values.last?.recoveryReason == .decodeUnavailable, "Later frames replaced terminal failure with recovering")

        let slowRuntime = SlowUntimedPCM(delay: .milliseconds(20))
        let slow = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { slowRuntime })
        let slowValues = Values()
        let slowCollector = Task { for await value in slow.updates { await slowValues.add(value) } }
        var slowPosition: Int64 = 0
        try await feed(0.1, seconds: 20, live: slow, position: &slowPosition)
        try await feed(0.2, seconds: 8, live: slow, position: &slowPosition)
        verify(try await slow.finish() == nil, "Skipped window invented final transcript continuity")
        await slowCollector.value
        let slowSnapshots = await slowValues.values
        let overflowIndex = slowSnapshots.firstIndex { $0.recoveryReason == .windowLimit }
        verify(overflowIndex != nil, "Slow untimed check did not reach window advancement")
        let resumed = slowSnapshots.dropFirst(overflowIndex ?? slowSnapshots.count)
        verify(resumed.allSatisfy { !$0.tentativeText.isEmpty }, "Window advancement blanked the visible preview")
        verify(resumed.contains { $0.tentativeText == "Second sentence." && $0.committedText.isEmpty && $0.recoveryReason == .windowLimit },
               "Slow decode did not progress after overflow or stitched across skipped audio")
        verify(await slowRuntime.calls <= 35, "Overflow started repeated catch-up inference")
        verify(await slowRuntime.largestWindow <= 240_000, "Pending audio reached the engine beyond its limit")

        // A decode that can't finish while the backlog grows: the ceiling stops it at 18 s of pending audio however fast this
        // machine feeds frames. With a 100 ms decode, a slower machine fed less per decode and never reached the ceiling.
        let ceilingRuntime = SlowUntimedPCM(delay: .seconds(30))
        let ceiling = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { ceilingRuntime })
        let ceilingValues = Values()
        let ceilingCollector = Task { for await value in ceiling.updates { await ceilingValues.add(value) } }
        var ceilingPosition: Int64 = 0
        try await feed(0.1, seconds: 30, live: ceiling, position: &ceilingPosition)
        let stoppedCalls = await ceilingRuntime.calls
        verify(stoppedCalls <= 5, "Hard ceiling kept starting full-window inference")
        verify(await ceilingValues.values.last?.recoveryReason == .decodeUnavailable, "Hard memory ceiling did not stop live preview explicitly")
        try await feed(0.2, seconds: 10, live: ceiling, position: &ceilingPosition)
        verify(await ceilingRuntime.calls == stoppedCalls, "Later frames restarted a terminal ceiling stop")
        verify(try await ceiling.finish() == nil, "Ceiling stop lost original-file recovery")
        await ceilingCollector.value
        verify(await ceilingValues.values.last?.recoveryReason == .decodeUnavailable, "Terminal ceiling reason was overwritten")

        let overflow = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { runtime }, maximumWindowSamples: 6_400)
        await overflow.append([Float](repeating: 0.1, count: 12_800), at: 0)
        let overflowEnding = try await overflow.finishWithDraft()
        verify(overflowEnding.result == nil, "Skipped window did not require original audio")
        verify(overflowEnding.draft == nil, "A window that dropped audio drafted the take")

        let releaseRuntime = SlowUntimedPCM(delay: .milliseconds(100))
        let released = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { releaseRuntime })
        let releaseValues = Values()
        let releaseCollector = Task { for await value in released.updates { await releaseValues.add(value) } }
        await released.append([Float](repeating: 0.1, count: 6_400), at: 0)
        await released.stopPreview()
        await released.append([Float](repeating: 0.2, count: 9_600), at: 6_400)
        verify(try await released.finish()?.text == "Second sentence.", "Stopping preview dropped capture's final frames")
        await releaseCollector.value
        verify(await releaseValues.values.isEmpty, "Release replayed pending live previews")
        verify(await releaseRuntime.calls == 2, "Release decoded a queued preview before final recognition")

        // With a slow engine only the final transcript is decoded at key-up: the preview under way is stopped, nothing is
        // decoded or cleaned up early, and the engine is free afterwards. Previews that failed before don't matter.
        for earlier in [["first words"], [nil, nil]] as [[String?]] {
            let slowKeyUp = QueuedPCM(earlier + ["stale", "the final words"], holding: earlier.count)
            let slowTake = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { slowKeyUp })
            let slowValues = Values()
            let slowCollector = Task { for await value in slowTake.updates { await slowValues.add(value) } }
            var slowPosition: Int64 = 0
            for number in 0...earlier.count {
                try await feed(0.1, seconds: 0.8, live: slowTake, position: &slowPosition)
                try await wait("Preview \(number) never started or ended") {
                    number < earlier.count ? await slowKeyUp.finished > number : await slowKeyUp.started > number
                }
            }
            await slowTake.stopPreview()
            verify(try await slowKeyUp.comesFree(), "The preview under way at key-up kept the engine")
            verify(await slowKeyUp.finished == earlier.count, "The preview under way at key-up was decoded to its end")
            await slowKeyUp.letGo()
            verify(await slowTake.releaseText() == nil, "A slow engine decoded an early text at key-up")
            verify(await slowTake.speculativeText().isEmpty, "Words from before an abandoned preview went to cleanup")
            await slowTake.append([Float](repeating: 0.1, count: 1_600), at: slowPosition)
            verify(try await slowTake.finish()?.text == "the final words", "An abandoned preview changed the final transcript")
            await slowCollector.value
            verify(!(await slowValues.values.contains { $0.tentativeText.contains("stale") }), "An abandoned preview reached the screen")
            verify(await slowKeyUp.finished == earlier.count + 1, "Key-up decoded more than the final transcript")
            verify(try await slowKeyUp.comesFree(), "Key-up left the engine held")
        }

        // Nobody knows what an abandoned preview would have heard, so a final decode without words isn't trusted.
        let silentKeyUp = QueuedPCM(["yes", ""])
        let silentTake = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { silentKeyUp })
        await silentTake.append([Float](repeating: 0.1, count: 9_600), at: 0)
        try await wait("A short take's preview never started") { await silentKeyUp.started > 0 }
        await silentTake.stopPreview()
        verify(try await silentKeyUp.comesFree(), "The preview of a short take kept the engine")
        await silentKeyUp.letGo()
        verify(try await silentTake.finish() == nil, "A short take whose preview was abandoned ended without its words")

        // After a pause closed a chunk, the window at key-up still holds its speech. When none came after it, the closed chunk
        // is the take, and an abandoned preview of the quiet since changes nothing. When a word came since but wasn't
        // recognized, only what follows the pause is decoded again, and the words before it stay whatever that hears.
        for (word, again) in [(nil, false), (4, true), (4, false)] as [(Int?, Bool)] {
            let pausedRuntime = GappedWordsPCM(quick: false)
            let paused = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { pausedRuntime })
            let settled = Values()
            let settledCollector = Task {
                for await text in paused.settledTexts { await settled.add(.init(committedText: text, tentativeText: "", recoveryReason: nil)) }
            }
            var pausedPosition: Int64 = 0
            for word in 1...3 {
                try await feed(Float(word) / 100, seconds: 0.4, live: paused, position: &pausedPosition)
                try await feed(0, seconds: 0.2, live: paused, position: &pausedPosition)
            }
            for _ in 0..<8 where await paused.chunkDiagnostics().pauses == 0 {
                let before = await pausedRuntime.calls
                try await feed(0, seconds: 0.8, live: paused, position: &pausedPosition)
                try await wait("A preview of the pause never started") { await pausedRuntime.calls > before }
                try await Task.sleep(for: .milliseconds(20))
            }
            // The chunk has its text, so the only decode held below is the preview.
            try await wait("The pause before key-up did not close a chunk") { await !settled.values.isEmpty }
            await pausedRuntime.hold(true)
            if let word {
                if again { await pausedRuntime.skip(word...word, beside: 3) } else { await pausedRuntime.lose(word) }
                try await feed(Float(word) / 100, seconds: 0.4, live: paused, position: &pausedPosition)
            }
            try await feed(0, seconds: 0.8, live: paused, position: &pausedPosition)
            try await wait("The preview after the pause never started") { await pausedRuntime.held > 0 }
            await paused.stopPreview()
            try await wait("The preview after the pause was not abandoned") { await pausedRuntime.stopped > 0 }
            verify(await paused.speculativeText().isEmpty, "A slow engine's preview words went to cleanup")
            let before = await pausedRuntime.calls
            await pausedRuntime.hold(false)
            let ending = try await paused.finish()
            verify(await pausedRuntime.calls == before + (word == nil ? 1 : 2), "The end of a take after a pause was decoded too often")
            verify(ending?.text == "word1 word2 word3" + (again ? " word4" : ""), "The end of a take after a pause cost the words before it, or its own")
            await settledCollector.value
        }

        // A quick engine's preview is kept: it is about to end, and may still close the open chunk.
        for seconds in [1, 14.5] {
            let kept = QueuedPCM(["some words"], quick: true)
            let keptTake = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { kept })
            await keptTake.append([Float](repeating: 0.1, count: Int(seconds * 16_000)), at: 0)
            try await wait("A preview to be kept never started") { await kept.started > 0 }
            await keptTake.stopPreview()
            try await Task.sleep(for: .milliseconds(20))
            await kept.letGo()
            verify(try await keptTake.finish()?.text == "some words", "A kept preview changed the final transcript")
            verify(await kept.finished == 2, "A preview that should finish was abandoned")
        }

        try await checkSlowChunks()
        try await checkUnspacedText()

        let discontinuous = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { runtime })
        await discontinuous.append([0.1], at: 1)
        let gap = try await discontinuous.finishWithDraft()
        verify(gap.result == nil, "Missing frame was accepted")
        verify(gap.draft == nil, "A window with missing frames drafted the take")
        let cancelled = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { runtime })
        await cancelled.append([Float](repeating: 0.1, count: 6_400), at: 0)
        await cancelled.cancel()
        do { _ = try await cancelled.finish(); preconditionFailure("Cancelled stream produced text") }
        catch is CancellationError {}
        print("Live regression checks passed: long pauses, continuous speech, slow untimed overflow progress, terminal ceiling/failure, overlap/punctuation/fragments, whole segments at key-up, chunks between words, a slow engine's chunks, drafts, reset, ordering and cancellation.")
    }

    /// Words of 0.4 s with nothing between them, as Whisper times speech, each louder than the one before. A full window
    /// (word 37 or 38) closes at its quietest second half, 7.6 s after the chunk starts: for the first one, after word 19.
    static func speak(_ words: some Sequence<Int>, to live: LiveTranscriber, position: inout Int64) async throws {
        for word in words { try await feed(Float(word) / 100, seconds: 0.4, live: live, position: &position) }
    }
    /// Waits until the engine has had nothing new to decode for a moment.
    static func idle(_ runtime: GappedWordsPCM) async throws {
        var calls = -1
        while await runtime.calls != calls { calls = await runtime.calls; try await Task.sleep(for: .milliseconds(50)) }
    }
    static func text(_ words: some Sequence<Int>) -> String { words.map { "word\($0)" }.joined(separator: " ") }

    /// Text without spaces can't be put together from chunks, so a long take of it goes to the recording, and at key-up nothing
    /// is decoded first. Anything else keeps its chunks.
    static func checkUnspacedText() async throws {
        func take(_ count: Int, unspaced: Range<Int>, mishearing misheard: Int? = nil, times: Int = 1, until: Int? = nil, pausing pause: Int? = nil,
                  mistimed: Bool = false) async throws -> (text: String?, chunking: Bool, decodes: Int) {
            let runtime = GappedWordsPCM(quick: false), live = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { runtime })
            await runtime.unspace(unspaced)
            if mistimed { await runtime.mistime(.max) }
            var position: Int64 = 0
            for word in 1...count {
                if word == misheard { try await idle(runtime); await runtime.mishear(times) }
                try await speak([word], to: live, position: &position)
                // Every preview there is time for comes back, so the first ones are the ones misheard.
                if times > 1, await runtime.misheard > 0 { try await idle(runtime) }
                // The chunks closed by now are decoded before the take ends.
                if word == 80 { try await idle(runtime) }
                if word == until { await runtime.mishear(0) }
                if word == pause {
                    for _ in 0..<4 { try await feed(0, seconds: 0.8, live: live, position: &position); try await idle(runtime) }
                }
            }
            try await idle(runtime)
            verify(await runtime.misheard == 0, "No preview was misheard")
            await live.stopPreview()
            let calls = await runtime.calls, chunking = await live.chunkDiagnostics().chunking
            return (try await live.finish()?.text, chunking, await runtime.calls - calls)
        }
        func unspaced(_ words: ClosedRange<Int>) -> String { words.map(GappedWordsPCM.unspaced).joined() }

        let long = try await take(90, unspaced: 1..<91)
        verify(long.text == nil, "A long take without spaces was put together from chunks")
        verify(long.decodes == 0, "A long take without spaces was decoded before it went to the recording")
        // A chunk closes after word 38, inside the first text without spaces. From 56 on, only the open chunk has enough of it.
        for start in [37, 50, 56, 74] {
            let changed = try await take(90, unspaced: start..<91)
            verify(changed.text == nil, "A take that changed to a language without spaces was put together from chunks")
            verify(changed.decodes == 0 || start >= 56, "A take that changed to a language without spaces was decoded before it went to the recording")
        }

        // A quick engine closes chunks at pauses too, and joining those would put spaces into the text.
        for (count, unspaced) in [(20, 1..<91), (60, 1..<11), (60, 12..<14)] {
            let quick = GappedWordsPCM(), quickTake = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { quick })
            // In the longer ones only the first piece is without spaces, long closed by key-up, or a few characters amid words.
            await quick.unspace(unspaced)
            var position: Int64 = 0
            for word in 1...count {
                try await speak([word], to: quickTake, position: &position)
                if word % 10 == 0, word < count { for _ in 0..<2 { try await feed(0, seconds: 0.8, live: quickTake, position: &position); try await idle(quick) } }
            }
            try await idle(quick)
            await quickTake.stopPreview()
            verify(await quickTake.chunkDiagnostics().chunks > 0, "No chunk of a quick engine's take closed")
            verify(await quickTake.chunkDiagnostics().chunking, "A quick engine's take gave up its chunks")
            let ending = try await quickTake.finishWithDraft()
            verify(ending.result == nil && ending.draft == nil, "A quick engine's take without spaces was put together from chunks")
        }

        // Previews that disagree leave a draft to decode, which would come first.
        let disagreeing = try await take(45, unspaced: 8..<91, mishearing: 24, times: 4)
        verify(disagreeing.text == nil && disagreeing.decodes == 0, "A draft of a take without spaces was decoded before the recording")
        verify(!(try await take(90, unspaced: 38..<57, mishearing: 39, times: 99, until: 75).chunking), "Previews that translated what was said were believed")
        // Right after the window fills, no chunk has been decoded yet, but the previews know.
        let early = GappedWordsPCM(quick: false), earlyTake = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { early })
        await early.unspace(1..<91)
        var earlyPosition: Int64 = 0
        try await speak(1...36, to: earlyTake, position: &earlyPosition)
        try await idle(early)
        await early.hold(true)
        try await speak(37...42, to: earlyTake, position: &earlyPosition)
        await earlyTake.stopPreview()
        let ended = Values()
        let ending = Task { await ended.add(.init(committedText: try await earlyTake.finish()?.text ?? "recording", tentativeText: "", recoveryReason: nil)) }
        try await wait("A take without spaces just over a window waited for a decode before it went to the recording") { await !ended.values.isEmpty }
        try await ending.value
        verify(await ended.values.first?.committedText == "recording", "A take without spaces just over a window was put together from chunks")

        for misheard in [5, 30, 60] {
            let stray = try await take(90, unspaced: 0..<0, mishearing: misheard)
            verify(stray.text == text(1...90) && stray.chunking, "A preview in the wrong language cost a take its chunks")
        }
        // Nor do the first ones, once the rest are right. The other way round, the take still goes to the recording.
        let start = try await take(90, unspaced: 0..<0, mishearing: 1, times: 12)
        verify(start.text == text(1...90) && start.chunking, "First previews in the wrong language cost a take its chunks")
        for times in [6, 20] {
            verify(try await take(90, unspaced: 1..<91, mishearing: 1, times: times).text == nil, "A long take without spaces that started out misheard was put together from chunks")
        }
        // Not even when it is the only one before the window is full.
        let only = GappedWordsPCM(quick: false), onlyTake = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { only })
        await only.mishear(1)
        let words = (1...8).flatMap { [Float](repeating: Float($0) / 100, count: 6_400) }
        await onlyTake.append(words, at: 0)
        try await wait("The only preview never came back") { await only.misheard == 0 }
        try await idle(only)
        await only.hold(true)
        var onlyPosition = Int64(words.count)
        try await speak(9...40, to: onlyTake, position: &onlyPosition)
        await only.hold(false)
        try await speak(41...60, to: onlyTake, position: &onlyPosition)
        verify(await onlyTake.chunkDiagnostics().chunking, "One preview in the wrong language decided")
        verify(try await onlyTake.finish()?.text == text(1...60), "One preview in the wrong language cost words")

        let name = try await take(90, unspaced: 40..<42)
        verify(name.text == "\(text(1...39)) \(unspaced(40...41)) \(text(42...90))" && name.chunking, "A name without spaces cost a take its chunks")

        // In one window, the text is the window's own, whatever the previews heard and however its characters are timed.
        for (misheard, pause, mistimed) in [(nil, nil, false), (29, nil, false), (nil, 10, false), (nil, nil, true)] as [(Int?, Int?, Bool)] {
            let short = try await take(30 - (pause == nil ? 0 : 10), unspaced: 1..<31, mishearing: misheard, pausing: pause, mistimed: mistimed)
            verify(short.text == (pause == nil ? unspaced(1...30) : "\(unspaced(1...10)) \(unspaced(11...20))"), "A short take without spaces lost its window's text")
            verify(short.decodes == 1, "A short take without spaces was decoded more than once")
        }
    }

    /// A slow engine's long takes: each chunk still closes, and every word comes out once, or the take goes to the recording.
    static func checkSlowChunks() async throws {
        func take(quick: Bool = false, frame: Int = 5_600) -> (GappedWordsPCM, LiveTranscriber) {
            let runtime = GappedWordsPCM(frame: frame, quick: quick)
            return (runtime, LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { runtime }))
        }

        // Without a gap to close at, a full window closes at its quietest moment, inside a word that each decode times
        // differently. A quick engine's previews carry such speech.
        for (quick, frame) in [(false, 5_200), (false, 5_600), (true, 5_200)] {
            let (runtime, live) = take(quick: quick, frame: frame)
            var position: Int64 = 0
            try await speak(1...90, to: live, position: &position)
            let final = try await live.finish(), chunks = await live.chunkDiagnostics()
            verify(final?.text == text(1...90), "Speech without gaps lost or repeated words")
            verify(chunks.chunking != quick && (chunks.chunks >= 3) != quick, "A full window without gaps was not split for a slow engine only")
            verify(await runtime.largestWindow <= 240_000, "A split chunk's decode exceeded one window")
        }

        // A take that just fills one window isn't split.
        let (_, full) = take()
        var fullPosition: Int64 = 0
        try await speak(1...37, to: full, position: &fullPosition)
        try await feed(0.38, seconds: 0.2, live: full, position: &fullPosition)
        verify(fullPosition == 240_000, "The take doesn't fill one window")
        verify(await full.chunkDiagnostics().chunks == 0, "A take that fits one window was split")
        verify(try await full.finish()?.text == text(1...38), "A take that fills one window lost words")

        // When the second chunk's decode skips the words on both sides of the boundary, the first keeps the ones it heard.
        let (skipping, skippingTake) = take(frame: 1)
        var skippingPosition: Int64 = 0
        try await speak(1...38, to: skippingTake, position: &skippingPosition)
        try await idle(skipping)
        await skipping.skip(15...21, beside: 30)
        try await speak(39...50, to: skippingTake, position: &skippingPosition)
        verify(try await skippingTake.finish()?.text == "\(text(1...19)) \(text(22...50))", "Words skipped after a boundary took the ones before it along")

        // Times past the end of the audio are cut to it.
        let (late, lateTake) = take()
        await late.overrun(by: 15)
        var latePosition: Int64 = 0
        try await speak(1...90, to: lateTake, position: &latePosition)
        try await idle(late)
        let lateCalls = await late.calls
        verify(try await lateTake.finish()?.text == text(1...90), "A word timed past the audio's end was lost")
        verify(!(await lateTake.requiresFinalRecovery), "Previews lost their place over a word timed past the audio's end")
        verify(await late.calls == lateCalls + 1, "A word timed past the audio's end made key-up decode more than the open chunk")

        // Previews that fall behind start over; chunks keep the whole take.
        let (behind, behindTake) = take()
        var behindPosition: Int64 = 0
        try await speak(1...10, to: behindTake, position: &behindPosition)
        try await wait("No preview came back") { await behind.calls > 1 }
        await behind.hold(true)
        try await speak(11...80, to: behindTake, position: &behindPosition)
        await behind.hold(false)
        try await speak(81...90, to: behindTake, position: &behindPosition)
        verify(try await behindTake.finish()?.text == text(1...90), "Previews that fell behind lost the live chunks")

        // A word said twice where two chunks meet comes out twice. The slightly louder one is the same word to the engine.
        let (_, twiceTake) = take(frame: 1)
        var twicePosition: Int64 = 0
        try await speak(1...19, to: twiceTake, position: &twicePosition)
        try await feed(0.191, seconds: 0.4, live: twiceTake, position: &twicePosition)
        try await speak(21...50, to: twiceTake, position: &twicePosition)
        verify(try await twiceTake.finish()?.text == "\(text(1...19)) word19 \(text(21...50))", "A word said twice at a seam was repeated or lost")

        // A seam moves two words at most, so a chunk keeps its own words however the next one's decode heard them.
        let (rewording, rewordingTake) = take(frame: 1)
        let previews = Values(), previewing = Task { for await update in rewordingTake.updates { await previews.add(update) } }
        var rewordingPosition: Int64 = 0
        try await speak(1...38, to: rewordingTake, position: &rewordingPosition)
        try await idle(rewording)
        await rewording.skip(15...22, beside: 30, instead: "other")
        try await speak(39...50, to: rewordingTake, position: &rewordingPosition)
        // Three other words are few enough only once the previews heard thirty.
        try await wait("The previews never heard the end of the take") { await previews.values.last?.tentativeText.contains("word49") == true }
        verify(try await rewordingTake.finish()?.text == "\(text(1...19)) other other other \(text(23...50))", "A chunk's words gave way to the next one's context")
        previewing.cancel()

        // One doubtful chunk is settled by itself, whatever is wrong with it, and never costs the recording. Skipped or
        // translated only beside later speech, it is decoded alone. Skipped alone too, the previews' words are kept.
        for (words, beside, instead) in [(1...19, 21, nil), (4...16, 21, nil), (1...19, 21, "other"), (4...16, 1, nil), (1...19, 1, nil),
                                         (1...19, 1, "other")] as [(ClosedRange<Int>, Int, String?)] {
            let (runtime, live) = take(frame: 1)
            var position: Int64 = 0
            try await speak(1...37, to: live, position: &position)
            try await idle(runtime)
            await runtime.skip(words, beside: beside, instead: instead)
            try await speak(38...90, to: live, position: &position)
            verify(await live.chunkDiagnostics().chunks > 1, "The doubtful chunk was not in the middle")
            verify(try await live.finish()?.text == text(1...90), "A doubtful chunk lost words, or cost the whole take")
        }

        // The same for the last chunk, still open at key-up: one more decode of it, and no more.
        for words in [39...48, 42...47] {
            let (runtime, live) = take(frame: 1)
            var position: Int64 = 0
            try await speak(1...49, to: live, position: &position)
            try await idle(runtime)
            await runtime.skip(words, beside: 15)
            let calls = await runtime.calls
            verify(try await live.finish()?.text == text(1...49), "Words missing at key-up were lost, or cost the whole take")
            verify(await runtime.calls <= calls + 2, "Key-up decoded more than the open chunk")
        }

        // A chunk that closed just before key-up is decoded with the open one, not first by itself. Words the previews heard in
        // either are still missed.
        let (closing, closingTake) = take(frame: 1)
        var closingPosition: Int64 = 0
        try await speak(1...20, to: closingTake, position: &closingPosition)
        try await feed(0, seconds: 0.3, live: closingTake, position: &closingPosition)
        try await speak(21...23, to: closingTake, position: &closingPosition)
        try await idle(closing)
        await closing.hold(without: 24)
        try await speak(24...30, to: closingTake, position: &closingPosition)
        try await wait("The chunk before key-up never closed") { await closingTake.chunkDiagnostics().chunks == 1 }
        await closing.skip(2...14, beside: 1)
        await closingTake.stopPreview()
        let ended = Values()
        let ending = Task {
            let text = try await closingTake.finish()?.text
            await ended.add(.init(committedText: text ?? "", tentativeText: "", recoveryReason: nil))
        }
        try await wait("Key-up waited for the chunk before the open one") { await !ended.values.isEmpty }
        try await ending.value
        verify(await ended.values.first?.committedText == text(1...30), "Chunks joined at key-up lost words")

        // A last chunk that gives no words leaves the ones before it alone.
        let (quietEnd, quietEndTake) = take(frame: 1)
        var quietEndPosition: Int64 = 0
        try await speak(1...38, to: quietEndTake, position: &quietEndPosition)
        try await idle(quietEnd)
        await quietEndTake.stopPreview()
        await quietEnd.skip(20...50, beside: 38)
        let endCalls = await quietEnd.calls
        verify(try await quietEndTake.finish()?.text.hasPrefix(text(1...19)) == true, "An empty last chunk cost the whole take")
        verify(await quietEnd.calls <= endCalls + 2, "An empty last chunk was decoded too often")

        // Said again is not said once: "turn left, turn left" isn't "turn left".
        let (repeating, repeatingTake) = take(frame: 1)
        let refrain = Array(1...4) + [5, 6, 5, 6, 5, 6, 5, 6, 5, 6] + Array(7...60)
        var repeatingPosition: Int64 = 0
        try await speak(refrain.prefix(37), to: repeatingTake, position: &repeatingPosition)
        try await idle(repeating)
        await repeating.collapse(beside: 14)
        try await speak(refrain.dropFirst(37), to: repeatingTake, position: &repeatingPosition)
        verify(try await repeatingTake.finish()?.text == text(refrain), "Words said again were lost")

        // What previews heard before they started over still tells that a chunk lacks it. These never settle on a word, so
        // they start over once with a chunk open, whose first words only the ones before that heard.
        let (restarted, restartedTake) = take(frame: 1)
        await restarted.waver()
        var restartedPosition: Int64 = 0
        for word in 1...55 {
            // Audio that comes in no faster than it is spoken; see `scheduleIfNeeded`.
            if word == 38 || word == 53 { try await Task.sleep(for: .milliseconds(600)) }
            try await speak([word], to: restartedTake, position: &restartedPosition)
            try await idle(restarted)
        }
        await restarted.skip(20...24, beside: 40)
        try await speak(56...70, to: restartedTake, position: &restartedPosition)
        verify(try await restartedTake.finish()?.text == text(1...70), "Words only an earlier preview heard were lost")

        // Nothing is made up out of silence, or out of a sound that isn't speech.
        for click in [false, true] {
            let (runtime, live) = take(frame: 1)
            var position: Int64 = 0
            await runtime.invent()
            try await speak(1...30, to: live, position: &position)
            for _ in 0..<3 {
                try await feed(0, seconds: 9, live: live, position: &position)
                if click { try await feed(GappedWordsPCM.click, seconds: 0.2, live: live, position: &position) }
            }
            try await feed(0, seconds: 4, live: live, position: &position)
            verify(try await live.finish()?.text == text(1...30), "Words were made up while nobody spoke")
        }

        // Someone talking fast isn't making them up.
        let (_, hurried) = take(frame: 1)
        var hurriedPosition: Int64 = 0
        for word in 1...60 { try await feed(Float(word) / 100, seconds: 0.15, live: hurried, position: &hurriedPosition) }
        verify(try await hurried.finish()?.text == text(1...60), "Fast speech was dropped")

        // Nor does the recording get to make them up when there was nothing else.
        let (_, clickOnly) = take(frame: 1)
        var clickPosition: Int64 = 0
        for sound in [0, GappedWordsPCM.click, 0] { try await feed(sound, seconds: sound == 0 ? 2 : 0.2, live: clickOnly, position: &clickPosition) }
        verify(try await clickOnly.finish()?.text == "", "A click was sent to the recording for its words")

        // A word timed far from where it was said still was said: it is decoded again, and then left to the recording.
        for (count, expected) in [(1, "word1"), (100, nil)] as [(Int, String?)] {
            let (runtime, live) = take(frame: 1)
            var position: Int64 = 0
            if expected == nil { await runtime.mistime(count) }
            for sound in [0, 0.01, 0] as [Float] { try await feed(sound, seconds: sound == 0 ? 1 : 0.4, live: live, position: &position) }
            try await idle(runtime)
            await live.stopPreview()
            await runtime.mistime(count)
            verify(try await live.finish()?.text == expected, "A word timed away from the speech was lost")
        }

        // When no decode of a short take gives any words, it has the previews' words, unless they heard only the start of it.
        for (previewed, expected) in [(5, text(1...5)), (1, nil)] as [(Int, String?)] {
            let (runtime, live) = take(frame: 1)
            var position: Int64 = 0
            try await speak(1...previewed, to: live, position: &position)
            try await idle(runtime)
            await live.stopPreview()
            await runtime.skip(1...9, beside: 1)
            try await speak((previewed + 1)..<6, to: live, position: &position)
            verify(try await live.finish()?.text == expected, "A short take without decoded words lost what the previews heard, or most of the rest")
        }

        // An engine that stops working leaves the take to the recording.
        let broken = QueuedPCM(["some words", nil])
        let brokenTake = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { broken })
        await broken.letGo()
        var brokenPosition: Int64 = 0
        try await speak(1...45, to: brokenTake, position: &brokenPosition)
        verify(try await brokenTake.finish() == nil, "A take whose engine failed was trusted")

        // Samples past full scale are cut to it, for every engine. Those that aren't numbers, and missing ones, go to the recording.
        for quick in [false, true] {
            for (sample, skippedSamples, heard) in [(Float(1.02), 0, "word100"), (-30, 0, "word-100"), (.nan, 0, nil), (.infinity, 0, nil),
                                                    (0.9, 1_600, nil)] as [(Float, Int64, String?)] {
                let (runtime, live) = take(quick: quick)
                var position: Int64 = 0
                // A quick engine's chunks close at gaps between words.
                func say(_ words: ClosedRange<Int>) async throws {
                    for word in words {
                        if quick { try await feed(0, seconds: 0.2, live: live, position: &position) }
                        try await speak([word], to: live, position: &position)
                    }
                }
                try await say(1...10)
                try await wait("No preview came back") { await runtime.calls > 1 }
                position += skippedSamples
                try await feed(sample, seconds: 0.4, live: live, position: &position)
                try await say(11...60)
                let final = try await live.finish(), chunks = await live.chunkDiagnostics()
                verify(final?.text == heard.map { "\(text(1...10)) \($0) \(text(11...60))" }, "Damaged audio was trusted, or a loud moment was not")
                verify(chunks.chunking == (heard != nil), "A loud moment ended chunking, or damaged audio didn't")
            }
        }

        // Silence closes chunks without words, and cancelling midway ends the take.
        let (_, silent) = take()
        var silentPosition: Int64 = 0
        try await feed(0, seconds: 40, live: silent, position: &silentPosition)
        let silence = try await silent.finish()
        verify(silence?.text == "" && silence?.speechPresence == .notDetected, "A long silence was not recognized as one")
        let (stopping, stopped) = take()
        var stoppedPosition: Int64 = 0
        try await speak(1...37, to: stopped, position: &stoppedPosition)
        await stopping.hold(true)
        try await speak(38...45, to: stopped, position: &stoppedPosition)
        await stopped.cancel()
        do { _ = try await stopped.finish(); preconditionFailure("A cancelled long take produced text") }
        catch is CancellationError {}
    }
}
