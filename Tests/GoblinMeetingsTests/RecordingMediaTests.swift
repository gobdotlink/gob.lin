import AVFoundation
import Foundation
import GoblinEngines
import Synchronization
import Testing
@testable import GoblinMeetings

private let rate = MeetingAudio.sampleRate

/// Silence with a second of tone at each of `bursts`, 16 kHz.
private func tones(at bursts: [Double], seconds: Double, level: Float = 0.3) -> [Float] {
    var samples = Fixtures.silence(seconds: seconds)
    for burst in bursts {
        for index in 0..<Int(rate) { samples[Int(burst * rate) + index] = level * sin(2 * .pi * 220 * Float(index) / Float(rate)) }
    }
    return samples
}

/// A 64×32 movie shown turned on its side, with `sound` starting `delay` seconds in and `more` on a track of its own;
/// no sound track without them.
private func movie(in directory: URL, sound: [Float]? = nil, delay: Double = 0, more: [Float]? = nil) async throws -> URL {
    let url = directory.appendingPathComponent("clip.mov")
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let picture = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.jpeg, AVVideoWidthKey: 64, AVVideoHeightKey: 32])
    picture.transform = CGAffineTransform(rotationAngle: .pi / 2)
    let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: picture, sourcePixelBufferAttributes: nil)
    writer.add(picture)
    let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true)!
    let tracks = [sound, more].compactMap { $0 }.map { (sound: $0, input: AVAssetWriterInput(mediaType: .audio, outputSettings: format.settings)) }
    for track in tracks { writer.add(track.input) }
    // Each track is written whole before the next, so none may wait for the others to keep up.
    for input in [picture] + tracks.map(\.input) { input.expectsMediaDataInRealTime = true }
    guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    writer.startSession(atSourceTime: .zero)
    for second in 0..<6 {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 32, kCVPixelFormatType_32BGRA, nil, &pixels)
        while !picture.isReadyForMoreMediaData {
            guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            try await Task.sleep(for: .milliseconds(2))
        }
        guard frames.append(try #require(pixels), withPresentationTime: CMTime(value: CMTimeValue(second), timescale: 1)) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }
    picture.markAsFinished()
    for (sound, track) in tracks {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sound.count)))
        buffer.frameLength = buffer.frameCapacity
        for (index, sample) in sound.enumerated() { buffer.int16ChannelData![0][index] = Int16(sample * 32_767) }
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(rate)),
                                        presentationTimeStamp: CMTime(seconds: delay, preferredTimescale: CMTimeScale(rate)), decodeTimeStamp: .invalid)
        let samples = try CMSampleBuffer(dataBuffer: nil, dataReady: false, formatDescription: format.formatDescription,
                                         numSamples: sound.count, sampleTimings: [timing], sampleSizes: []) { _ in noErr }
        try samples.setDataBuffer(fromAudioBufferList: buffer.audioBufferList)
        while !track.isReadyForMoreMediaData {
            guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            try await Task.sleep(for: .milliseconds(2))
        }
        guard track.append(samples) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        track.markAsFinished()
    }
    writer.endSession(atSourceTime: CMTime(value: 6, timescale: 1))
    await writer.finishWriting()
    guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    return url
}

/// Hears "word" wherever sound starts after quiet, at the time it starts.
private final class OnsetEngine: PCMSpeechEngine, @unchecked Sendable {
    let identifier = "onsets"
    let maximumWindowSamples = 16_000 * 15
    let hasTimes: Bool
    let calls = Mutex<[Int]>([])
    init(hasTimes: Bool = true) { self.hasTimes = hasTimes }

    func prepare() async throws {}
    func unload() async {}
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult { TranscriptionResult(text: "") }
    func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult {
        calls.withLock { $0.append(samples.count) }
        #expect(samples.count <= maximumWindowSamples && samples.allSatisfy { abs($0) <= 1 })
        var onsets: [Double] = [], quiet = 8_000
        for (index, sample) in samples.enumerated() {
            if abs(sample) < 0.001 { quiet += 1; continue }
            if quiet >= 4_000 { onsets.append(Double(index) / rate) }
            quiet = 0
        }
        return TranscriptionResult(text: onsets.map { _ in "word" }.joined(separator: " "), tokens: hasTimes ? onsets.map {
            TranscriptionToken(text: "▁word", startSeconds: $0, endSeconds: $0 + 0.5, confidence: 1)
        } : [])
    }
}

private func transcribe(_ url: URL, engine: OnsetEngine = OnsetEngine(), diarizer: MeetingDiarizer? = nil,
                        pause: @escaping RecordingPause = {}) async throws -> RecordingTranscript {
    try await RecordingTranscriber.transcribe(url, facts: RecordingMedia.inspect(url), engine: engine, options: .init(), diarizer: diarizer,
                                              pause: pause, progress: { _ in }, log: { _ in })
}

@Test func aSilentClipIsAVideoAsItIsShown() async throws {
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let facts = try await RecordingMedia.inspect(movie(in: directory))
    #expect(facts.hasVideo && !facts.hasAudio)
    #expect((facts.width, facts.height) == (32, 64))
    #expect(abs(facts.duration - 6) < 0.1)
}

@Test func whatAFileHoldsDecidesNotItsName() async throws {
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    func file(_ name: String, _ data: Data) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }
    let clip = try Data(contentsOf: await movie(in: directory))
    #expect(try await RecordingMedia.inspect(file("clip.mp3", clip)).hasVideo)
    #expect(try await RecordingMedia.inspect(file("clip", clip)).hasVideo)

    func refusal(_ url: URL) async -> RecordingError? {
        do { _ = try await RecordingMedia.inspect(url); return nil } catch { return error as? RecordingError }
    }
    #expect(await refusal(directory) == .notAFile(directory.lastPathComponent))
    #expect(await refusal(directory.appendingPathComponent("gone.mov")) == .mediaMissing("gone.mov"))
    #expect(try await refusal(file("text.mp4", Data("only some words".utf8))) == .unsupported("text.mp4", nil))
    #expect(try await refusal(file("empty.mov", Data())) == .nothingToPlay("empty.mov"))
    #expect(try await refusal(file("cut.mov", clip.prefix(clip.count / 2))) == .damaged("cut.mov", at: nil))
    #expect(try await refusal(file("web.webm", Data([0x1A, 0x45, 0xDF, 0xA3]) + Data("....webm".utf8))) == .unsupported("web.webm", "WebM media"))
}

@Test func soundThatStartsLateKeepsItsPlaceInTheMovie() async throws {
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    // The track starts 3 s in, and the tone half a second into the track.
    let transcript = try await transcribe(movie(in: directory, sound: tones(at: [0.5], seconds: 2), delay: 3))
    #expect(transcript.turns.count == 1)
    #expect(abs(try #require(transcript.turns.first).start - 3.5) < 0.05)
}

@Test func soundOnTwoTracksIsHeardTogether() async throws {
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = try await transcribe(movie(in: directory, sound: tones(at: [0.5], seconds: 5), more: tones(at: [3.5], seconds: 5)))
    let starts = transcript.turns.flatMap(\.words).map(\.start)
    #expect(starts.count == 2 && abs(starts[0] - 0.5) < 0.05 && abs(starts[1] - 3.5) < 0.05, "\(starts)")
}

@Test func samplesGoAtTheirOwnTimes() {
    var clock = RecordingAudioReader.Clock()
    func drain() -> [[Float]] { var blocks: [[Float]] = []; while let block = clock.next() { blocks.append(block) }; return blocks }
    // A hole comes as silence no more than a second at a time.
    clock.place([1, 1], at: 2.5)
    #expect(drain().map(\.count) == [16_000, 16_000, 8_000, 2])
    // Rounding isn't a hole, and samples already given out aren't given again.
    clock.place([Float](repeating: 1, count: 1_000), at: 2.5 + 10 / rate)
    #expect(drain().map(\.count) == [1_000])
    clock.place([Float](repeating: 1, count: 1_000), at: 2.5)
    #expect(drain().map(\.count) == [0])
    #expect(clock.position == 41_002)
}

@Test func wordsKeepTheirTimesAndTheEngineIsAskedForOneWindowAtATime() async throws {
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("memo.wav")
    let bursts = [8.0, 11, 14, 17, 20, 23, 26, 29, 58.5]
    // −57 dB: far below what the call's chunker takes for speech.
    try Fixtures.writeWAV(tones(at: bursts, seconds: 60, level: 0.002), to: url)
    let engine = OnsetEngine(), pauses = Counter()
    let transcript = try await transcribe(url, engine: engine, pause: {
        // Asked before each call, so there's always been one more pause than calls.
        #expect(pauses.value >= engine.calls.withLock { $0.count })
        pauses.increment()
    })
    let words = transcript.turns.flatMap(\.words)
    #expect(words.count == bursts.count)
    for (word, burst) in zip(words, bursts) { #expect(abs(word.start - burst) < 0.05) }
    #expect(transcript.hasWordTimes)
    #expect(engine.calls.withLock { $0.count } < bursts.count)
}

@Test func withoutWordTimesALineHasItsChunksTime() async throws {
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("memo.wav")
    try Fixtures.writeWAV(tones(at: [3, 12], seconds: 15), to: url)
    let engine = OnsetEngine(hasTimes: false), pauses = Counter()
    let transcript = try await transcribe(url, engine: engine, pause: { pauses.increment() })
    #expect(!transcript.hasWordTimes)
    #expect(transcript.turns.count == 2)
    for (turn, burst) in zip(transcript.turns, [3.0, 12]) {
        #expect(turn.words.isEmpty && turn.start <= burst && turn.end >= burst + 1)
    }
    #expect(pauses.value >= engine.calls.withLock { $0.count })
}

@Test func voicesAreNumberedAndLosingThemNeverLosesTheWords() async throws {
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("interview.wav")
    try Fixtures.writeWAV(tones(at: [1, 10, 19], seconds: 21), to: url)
    let split = try await transcribe(url, diarizer: { _, _ in
        DiarizationResult(spans: [DiarizedSpan(speaker: 5, start: 1, end: 2), DiarizedSpan(speaker: 2, start: 10, end: 11), DiarizedSpan(speaker: 5, start: 19, end: 20)])
    })
    #expect(split.turns.map(\.speaker) == ["Speaker 1", "Speaker 2", "Speaker 1"])
    #expect(split.turns.map(\.label) == ["Speaker 1", "Speaker 2", "Speaker 1"])
    #expect(split.speakersNote == nil)

    struct Broken: Error {}
    let whole = try await transcribe(url, diarizer: { _, _ in throw Broken() })
    #expect(whole.labels == ["Speaker 1"])
    #expect(whole.turns.flatMap(\.words).count == 3)
    #expect(whole.speakersNote != nil)

    // Cancelling is never taken for a voice failure.
    await #expect(throws: CancellationError.self) { _ = try await transcribe(url, diarizer: { _, _ in throw CancellationError() }) }
}

@Test func aNarratorsLongTurnIsDividedAtSentences() {
    // Ninety seconds, a word a second, a sentence every ten.
    let words = (0..<90).map { TranscriptWord(text: $0 % 10 == 9 ? "end." : "word", start: Double($0), end: Double($0) + 0.9) }
    let turn = TranscriptTurn(speaker: "Speaker 1", label: "Speaker 1", track: .system, start: 0, end: 90, text: words.map(\.text).joined(separator: " "), words: words)
    let passages = RecordingTranscriber.passages(turn)
    #expect(passages.map(\.start) == [0, 30, 60])
    #expect(passages.map(\.end) == [29.9, 59.9, 90])
    #expect(passages.flatMap(\.words).count == 90 && passages.map(\.text).joined(separator: " ") == turn.text)
    var untimed = turn
    untimed.words = []
    #expect(RecordingTranscriber.passages(untimed) == [untimed])
}

@Test func aLoneWordWithoutATimeDoesntCostTheOthersTheirs() {
    func line(_ text: String, _ start: Double, _ words: [TranscriptWord]) -> TranscriptSegment {
        TranscriptSegment(track: .system, start: start, end: start + 1, text: text, words: words, decodeMilliseconds: 0)
    }
    let first = line("Hello.", 0, [TranscriptWord(text: "Hello.", start: 0.1, end: 0.9)]), lone = line("And", 2, [])
    let timed = RecordingTranscriber.timed([first, lone])
    #expect(timed[0] == first)
    #expect(timed[1].words == [TranscriptWord(text: "And", start: 2, end: 3)])
    // An engine without word times still claims none.
    #expect(RecordingTranscriber.timed([lone, lone]) == [lone, lone])
}

@Test func stereoAt48kKeepsBothChannelsOnThePlaybackClock() async throws {
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("stereo.wav")
    let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 144_000))
    buffer.frameLength = buffer.frameCapacity
    for channel in 0..<2 {
        for frame in 0..<144_000 {
            let audible = (24_000..<48_000).contains(frame - channel * 48_000)
            buffer.floatChannelData![channel][frame] = audible ? 0.3 * sin(Float(frame) * 0.03) : 0
        }
    }
    var settings = format.settings
    settings[AVLinearPCMIsNonInterleaved] = false
    try AVAudioFile(forWriting: url, settings: settings).write(from: buffer)
    var reader = try await RecordingAudioReader.open(url)
    var samples: [Float] = []
    while let block = try reader.next() { samples += block }
    try #require(abs(samples.count - 48_000) < 16)
    for second in 0..<2 {
        let start = second * 16_000
        #expect(samples[start + 1_000...start + 6_000].allSatisfy { abs($0) < 0.001 })
        #expect(samples[start + 9_000...start + 14_000].contains { abs($0) > 0.05 })
    }
}

@Test func anImportYieldsToAMeetingAndRetriesOnceItEnds() async throws {
    let gate = SpeechPriorityGate()
    let speech = OnsetEngine()
    actor Meeting {
        var active = true
        func check() -> Bool { defer { active = false }; return active }
    }
    let meeting = Meeting()
    let engine = MeetingSpeechEngine(gate: gate, dictationEngine: { speech }, shouldYield: { await meeting.check() })
    _ = try await engine.transcribe(samples: [0], options: .init())
    #expect(gate.snapshot.backgroundJobs == 2)
    #expect(speech.calls.withLock { $0 } == [1])
}

@Test(.timeLimit(.minutes(1))) func aMeetingCanJoinAndLeaveAnImportsDownload() async throws {
    final class Store: SpeechModelAcquiring {
        let directory = FileManager.default.temporaryDirectory
        let calls = Mutex(0)
        let (release, finish) = AsyncStream<Void>.makeStream()
        func ensureAvailable(progress: @escaping @Sendable (SpeechModelPreparationProgress) -> Void) async throws -> SpeechModelCacheUse {
            calls.withLock { $0 += 1 }
            progress(.init(phase: .downloading, fractionCompleted: 0.4))
            for await _ in release {}
            try Task.checkCancellation()
            return .installed
        }
        func removeCachedModel() async throws {}
    }
    let store = Store(), fallback = MeetingModelInstaller()
    let (events, report) = AsyncStream<Double>.makeStream()
    var updates = events.makeAsyncIterator()
    let importing = Task { try await fallback.install(store) { if let value = $0 { report.yield(value) } } }
    defer { store.finish.finish() }
    #expect(await updates.next() == 0.4)
    let meeting = Task { try await fallback.install(store) { if let value = $0 { report.yield(value) } } }
    #expect(await updates.next() == 0.4)
    meeting.cancel()
    await #expect(throws: CancellationError.self) { try await meeting.value }
    store.finish.finish()
    try await importing.value
    #expect(store.calls.withLock { $0 } == 1)
}
