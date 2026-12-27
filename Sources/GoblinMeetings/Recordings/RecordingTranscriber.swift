import Foundation
import GoblinEngines

public enum RecordingTranscriber {
    /// The media's words on its own clock. An empty transcript means nobody spoke. Throws only when the sound can't be
    /// read or the speech engine can't run; when voices can't be told apart the words still come back, with a note.
    public static func transcribe(_ url: URL, facts: RecordingMediaFacts, engine: any PCMSpeechEngine, options: RecognitionOptions,
                                  diarizer: MeetingDiarizer?, pause: @escaping RecordingPause,
                                  progress: @escaping @Sendable (RecordingProgress) -> Void,
                                  log: @escaping @Sendable (String) -> Void) async throws -> RecordingTranscript {
        // Opened first, so a file that can't be read says so before a model loads or downloads.
        var audio = try await RecordingAudioReader.open(url)
        progress(RecordingProgress(stage: .transcript, detail: "Getting the speech model ready"))
        try await pause()
        try await engine.prepare()

        let started = Date()
        let paused = PausingEngine(engine: engine, pause: pause)
        var chunker = SpeechChunker(track: .system)
        var segments: [TranscriptSegment] = []
        var batch: [SpeechChunk] = [], batched = 0, reported = 0.0
        var isReading = true
        while isReading {
            // Asked here as well as before each call: a long silence or music gives the engine nothing to do.
            try await pause()
            let samples = try audio.next()
            isReading = samples != nil
            for chunk in (samples.map { chunker.feed($0.map { $0 * boost }) } ?? chunker.finish()).map(levelled) {
                let added = MeetingTranscriber.gap + chunk.samples.count
                if batched + added > engine.maximumWindowSamples, !batch.isEmpty {
                    segments += try await lines(batch, engine: paused, options: options)
                    (batch, batched) = ([], 0)
                }
                batch.append(chunk)
                batched += added
            }
            if audio.seconds - reported >= 10 {
                reported = audio.seconds
                progress(RecordingProgress(stage: .transcript, fraction: facts.duration > 0 ? min(1, reported / facts.duration) : nil))
            }
        }
        if !batch.isEmpty { segments += try await lines(batch, engine: paused, options: options) }
        try Task.checkCancellation()
        segments = timed(segments)
        log(String(format: "transcribed %.0f s of sound into %d lines in %.1f s", audio.seconds, segments.count, Date().timeIntervalSince(started)))
        var told: Voices = ([], nil)
        if !segments.isEmpty {
            progress(RecordingProgress(stage: .transcript, detail: "Telling the voices apart"))
            told = try await voices(url, seconds: audio.seconds, diarizer: diarizer, pause: pause, log: log)
        }
        return transcript(segments, voices: told, engine: engine.identifier)
    }

    #if os(macOS)
    /// Whether the voices can be told apart while Cohere Transcribe works. With 8 GB of memory both at once would fill it.
    /// And their model's download has a progress of its own and doesn't stop when asked, so the first time it comes after
    /// the words, which then don't wait for it, whether they fail, are stopped or there are none.
    private static var fitsVoicesAlongside: Bool {
        ProcessInfo.processInfo.physicalMemory >= 16 << 30 && MeetingSpeakerModel.files(preset: MeetingPostProcessOptions.defaultPreset).isDownloaded
    }

    /// The same with Cohere Transcribe, which finds the speech and cuts the sound by itself. It runs outside gob.lin, so
    /// the voices can be told apart meanwhile instead of after it (`together`; nil decides by what fits).
    static func transcribe(_ url: URL, facts: RecordingMediaFacts, cohere: CohereTranscriber, diarizer: MeetingDiarizer?,
                           together: Bool? = nil,
                           pause: @escaping RecordingPause, progress: @escaping @Sendable (RecordingProgress) -> Void,
                           log: @escaping @Sendable (String) -> Void) async throws -> RecordingTranscript {
        progress(RecordingProgress(stage: .transcript, detail: "Getting the speech model ready"))
        let started = Date()
        // One that may be too long waits until its sound has been measured. Leaving here early, for a stop or because there
        // are no words, stops this too.
        let early = (together ?? fitsVoicesAlongside) && facts.duration > 0 && facts.duration <= longestForVoices
        async let alongside: Voices? = early ? voices(url, seconds: facts.duration, diarizer: diarizer, pause: pause, log: log) : nil
        let heard: CohereTranscriber.Heard, seconds: Double
        do { (heard, seconds) = try await listen(to: url, facts: facts, with: cohere, pause: pause, progress: progress, log: log) } catch let failure as CohereTranscriber.Failure {
            log("Cohere Transcribe: \(failure.reason)")
            guard cohere.neural != nil else { throw failure }
            // The Neural Engine is the likelier cause, and the GPU does the same work alone.
            do { (heard, seconds) = try await listen(to: url, facts: facts, with: cohere.onGPUAlone, pause: pause, progress: progress, log: log) } catch let failure as CohereTranscriber.Failure {
                log("Cohere Transcribe, on the GPU alone: \(failure.reason)")
                throw failure
            }
        }
        log(String(format: "transcribed %.0f s of sound into %d parts in %.1f s", seconds, heard.segments.count, Date().timeIntervalSince(started)))
        var told: Voices = ([], nil)
        if !heard.segments.isEmpty {
            progress(RecordingProgress(stage: .transcript, detail: "Telling the voices apart"))
            if let done = try await alongside { told = done } else {
                told = try await voices(url, seconds: seconds, diarizer: diarizer, pause: pause, log: log)
            }
        }
        var transcript = transcript(heard.segments, voices: told, engine: cohere.identifier)
        if heard.missing > 0 {
            transcript.missingNote = heard.missing > seconds / 10
                ? "I missed a lot of this. Cohere Transcribe knows 14 languages; for others, switch to Parakeet in Settings › Advanced and add it again."
                : "I may have missed a few words where there was a lot to write down at once."
        }
        return transcript
    }

    private static func listen(to url: URL, facts: RecordingMediaFacts, with cohere: CohereTranscriber, pause: RecordingPause,
                               progress: @escaping @Sendable (RecordingProgress) -> Void,
                               log: @escaping @Sendable (String) -> Void) async throws -> (CohereTranscriber.Heard, Double) {
        var audio = try await RecordingAudioReader.open(url)
        let heard = try await cohere.transcribe(&audio, pause: pause, progress: { seconds in
            progress(RecordingProgress(stage: .transcript, fraction: facts.duration > 0 ? min(1, seconds / facts.duration) : nil))
        }, log: log)
        return (heard, audio.seconds)
    }
    #endif

    /// Who talked when, and what to say if that couldn't be told.
    private typealias Voices = (spans: [DiarizedSpan], note: String?)

    /// The lines as a transcript: who said what, in paragraphs.
    private static func transcript(_ segments: [TranscriptSegment], voices: Voices, engine: String) -> RecordingTranscript {
        RecordingTranscript(turns: turns(segments, spans: voices.spans), engine: engine, hasWordTimes: segments.allSatisfy { !$0.words.isEmpty },
                            speakersNote: voices.note)
    }

    /// How much louder the chunker hears a recording (18 dB). It takes sound for speech above a level that suits a call:
    /// a quiet voice memo lost words at −55 dB and every word at −60, and with this keeps them all down to −65. The
    /// noise of a room is still told from speech by how far below it stays.
    private static let boost: Float = 8

    /// A chunk brought back into range after the boost: as it was or louder, never clipped. The engine's own check for
    /// speech misses quiet words too, so a quiet chunk keeps what it gained.
    private static func levelled(_ chunk: SpeechChunk) -> SpeechChunk {
        let peak = chunk.samples.reduce(1) { max($0, abs($1)) }
        return SpeechChunk(track: chunk.track, startSample: chunk.startSample, samples: chunk.samples.map { $0 / peak })
    }

    /// One pass of the engine over chunks that fit its window.
    private static func lines(_ chunks: [SpeechChunk], engine: PausingEngine, options: RecognitionOptions) async throws -> [TranscriptSegment] {
        try await MeetingTranscriber.transcribe(chunks, engine: engine, options: options).map { line in
            // An engine without word times leaves every word at its chunk's start. The line then takes its chunk's time,
            // and claims no word times.
            guard line.start == line.end, let chunk = chunks.first(where: { $0.startSeconds == line.start }) else { return line }
            var line = line
            line.end = line.start + Double(chunk.samples.count) / MeetingAudio.sampleRate
            line.words = []
            return line
        }
    }

    /// An engine that times its words can still give a lone one, such as "And", no length, which looks like having no
    /// times at all. It takes its line's, so one word doesn't cost the lines around it theirs.
    static func timed(_ lines: [TranscriptSegment]) -> [TranscriptSegment] {
        guard lines.contains(where: { !$0.words.isEmpty }) else { return lines }
        return lines.map { line in
            guard line.words.isEmpty else { return line }
            var line = line
            let words = line.text.split(whereSeparator: \.isWhitespace), each = (line.end - line.start) / Double(max(1, words.count))
            line.words = words.enumerated().map { index, word in
                TranscriptWord(text: String(word), start: line.start + Double(index) * each, end: line.start + Double(index + 1) * each)
            }
            return line
        }
    }

    /// The longest recording whose voices are told apart. The speaker model takes the whole track at once, at about
    /// 200 KB for each second of it, and may have an eighth of the Mac's memory: 90 minutes with 8 GB, 3 hours with 16.
    static let longestForVoices = min(4 * 3_600, Double(ProcessInfo.processInfo.physicalMemory) / 8 / 200_000)

    /// Who talked when. Whatever goes wrong here costs the voices, never the words.
    private static func voices(_ url: URL, seconds: Double, diarizer: MeetingDiarizer?, pause: RecordingPause,
                               log: @escaping @Sendable (String) -> Void) async throws -> Voices {
        let unsplit = "I couldn't tell the voices apart, so every line has the same speaker."
        guard let diarizer else { return ([], unsplit) }
        let tooLong = "It's too long for me to tell the voices apart, so every line has the same speaker."
        guard seconds <= longestForVoices else { return ([], tooLong) }
        let limit = Int(longestForVoices * MeetingAudio.sampleRate)
        do {
            // Decoded again rather than kept from the first pass, which can take hours when it keeps giving way.
            var audio = try await RecordingAudioReader.open(url)
            var samples: [Float] = []
            samples.reserveCapacity(Int((seconds + 1) * MeetingAudio.sampleRate))
            while let block = try audio.next() {
                guard block.count <= limit - samples.count else { return ([], tooLong) }
                samples += block
                try await pause()
            }
            // Too short to hold two voices, as for a meeting.
            guard samples.count > Int(MeetingAudio.sampleRate) else { return ([], nil) }
            let spans = try await diarizer(samples, log).spans.sorted { $0.start < $1.start }
            try Task.checkCancellation()
            return (spans, spans.isEmpty ? unsplit : nil)
        } catch where error is CancellationError || Task.isCancelled {
            throw CancellationError()
        } catch {
            log("voices not told apart: \(type(of: error))")
            return ([], unsplit)
        }
    }

    /// Paragraphs by voice, "Speaker 1", "Speaker 2"… in the order they first spoke, spelled with the person's dictionary.
    static func turns(_ segments: [TranscriptSegment], spans: [DiarizedSpan]) -> [TranscriptTurn] {
        // Under placeholders until smoothing has settled who said what, so a voice smoothed away takes no number.
        var turns = MeetingPostProcessor.turns(MeetingPostProcessor.attributed(segments, spans: spans), track: .system) {
            MeetingPostProcessor.microphoneVoiceLabel($0 ?? 0)
        }
        turns = MeetingPostProcessor.numberVoices(MeetingPostProcessor.smoothFlicker(turns))
        let vocabulary = MeetingVocabulary(dictionary: MeetingVocabulary.dictionary(), names: [])
        return MeetingPostProcessor.merge(turns, by: \.speaker, joining: .paragraphs).flatMap(passages).map(vocabulary.correct)
    }

    /// How long a narrator goes on before the next sentence starts a new paragraph.
    private static let passage = 25.0

    /// In a conversation the voices taking turns give a time every so often. One person can fill a whole recording, so
    /// what they say is divided at the ends of sentences, and there's always a time near the words someone wants to
    /// hear. Left whole without a time for each word.
    static func passages(_ turn: TranscriptTurn) -> [TranscriptTurn] {
        let words = turn.text.split(whereSeparator: \.isWhitespace)
        guard words.count == turn.words.count else { return [turn] }
        var starts = [0]
        for index in words.indices.dropLast() where words[index].last.map({ ".?!…。？！".contains($0) }) == true
            && turn.words[index].end - turn.words[starts.last!].start >= passage && turn.end - turn.words[index].end >= passage / 2 {
            starts.append(index + 1)
        }
        guard starts.count > 1 else { return [turn] }
        return zip(starts, starts.dropFirst() + [words.count]).map { from, to in
            TranscriptTurn(speaker: turn.speaker, label: turn.label, track: turn.track, start: from == 0 ? turn.start : turn.words[from].start,
                           end: to == words.count ? turn.end : turn.words[to - 1].end, text: words[from..<to].joined(separator: " "),
                           words: Array(turn.words[from..<to]))
        }
    }
}

/// Asks to go on before every call, including the extra ones `MeetingTranscriber` makes for an engine without word times.
private struct PausingEngine: PCMSpeechEngine {
    let engine: any PCMSpeechEngine
    let pause: RecordingPause
    var identifier: String { engine.identifier }
    var maximumWindowSamples: Int { engine.maximumWindowSamples }

    func prepare() async throws { try await engine.prepare() }
    func unload() async { await engine.unload() }

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult {
        try await pause()
        return try await engine.transcribe(request)
    }

    func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult {
        try await pause()
        return try await engine.transcribe(samples: samples, options: options)
    }
}
