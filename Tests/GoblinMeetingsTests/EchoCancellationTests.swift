import Foundation
import GoblinEngines
import Synchronization
import Testing
@testable import GoblinMeetings

/// A tone wherever `ranges` say, silence elsewhere: the chunker only needs energy, and the scripted engine supplies words.
/// Plain loops over the ranges: a closure per sample is slow enough unoptimized to hold up other tests on a small machine.
private func tone(_ ranges: [ClosedRange<Double>], seconds: Double, frequency: Double = 220) -> [Float] {
    var samples = [Float](repeating: 0, count: Int(seconds * MeetingAudio.sampleRate))
    for range in ranges {
        var index = max(0, Int(range.lowerBound * MeetingAudio.sampleRate) - 1)
        while index < samples.count {
            let time = Double(index) / MeetingAudio.sampleRate
            if time > range.upperBound { break }
            if time >= range.lowerBound { samples[index] = Float(sin(2 * .pi * frequency * time) * 0.3) }
            index += 1
        }
    }
    return samples
}

/// The other side of the 10 s call below: talking at 1–3 s and 6–8 s.
private let otherSide = tone([1.0...3.0, 6.0...8.0], seconds: 10)

/// What the person said into the microphone: one line at 4–5 s.
private let ownSpeech = tone([4.0...5.0], seconds: 10, frequency: 330)

/// A 10 s call on loudspeakers. The other side talks at 1–3 s and 6–8 s; the person at 4–5 s. The microphone hears the
/// person and, 40 ms late and quieter, the other side, and the live transcript took the echo at 6 s for the person's
/// words, heard differently enough that the text filter keeps it.
private func loudspeakerCall(in root: URL, systemSeconds: Double = 10) throws -> URL {
    let directory = try Fixtures.meeting(in: root, name: "call", seconds: 10, segments: [
        Fixtures.segment(.system, "hello there everyone", at: 1.0), Fixtures.segment(.microphone, "yes please", at: 4.1),
        Fixtures.segment(.system, "shall we start", at: 6.0), Fixtures.segment(.microphone, "shell we stark", at: 6.05),
    ])
    let system = systemSeconds == 10 ? otherSide : tone([1.0...3.0, 6.0...8.0], seconds: systemSeconds)
    var microphone = ownSpeech
    for index in 640..<microphone.count where index - 640 < system.count { microphone[index] += 0.2 * system[index - 640] }
    try Fixtures.writeWAV(system, to: directory.appendingPathComponent(MeetingStorage.audioFile(.system)))
    try Fixtures.writeWAV(microphone, to: directory.appendingPathComponent(MeetingStorage.audioFile(.microphone)))
    return directory
}

/// Options with a fake canceller that hands back the person's own speech, and the scripted engine to transcribe it.
private func cancelling(_ canceller: MeetingEchoCanceller? = { microphone, _, _ in Array(ownSpeech.prefix(microphone.count)) },
                        transcribed: Collected? = nil) -> MeetingPostProcessOptions {
    var options = Fixtures.options(spans: [])
    options.echoCanceller = canceller
    options.transcribeLater = { chunks, recognition in
        transcribed?.add(chunks)
        return try await MeetingTranscriber.transcribeAll(chunks, engine: ScriptedEngine(), options: recognition)
    }
    return options
}

private func report(_ directory: URL) throws -> PostProcessReport {
    try JSONDecoder.meeting.decode(PostProcessReport.self, from: Data(contentsOf: directory.appendingPathComponent(MeetingStorage.reportFile)))
}

private func shown(_ turns: [TranscriptTurn]) -> [String] { turns.map { "\($0.speaker): \($0.text)" } }

/// What the speech model was given.
private final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [SpeechChunk] = []
    var value: [SpeechChunk] { lock.withLock { chunks } }
    func add(_ more: [SpeechChunk]) { lock.withLock { chunks += more } }
}

private struct CancellerBroke: Error, LocalizedError { var errorDescription: String? { "the model wouldn't load" } }

@Test func aCallsMicrophoneLinesComeFromItsEchoCancelledAudio() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try loudspeakerCall(in: root)
    let transcribed = Collected()
    let turns = try await MeetingStore(root: root, options: cancelling(transcribed: transcribed)).process(directory.lastPathComponent)

    // The echo the live transcript gave the person is gone, and so is their live line: both come from the cleaned audio.
    #expect(shown(turns) == ["Them: hello there everyone", "You: alpha1 beta1", "Them: shall we start"])
    // Cut by the live transcript's chunker, from the cleaned audio, on the session's timeline.
    let chunks = transcribed.value
    #expect(chunks.map(\.startSample) == SpeechChunker.chunks(of: ownSpeech, track: .microphone).map(\.startSample))
    #expect(chunks.map(\.samples.count) == SpeechChunker.chunks(of: ownSpeech, track: .microphone).map(\.samples.count))
    #expect(chunks.allSatisfy { $0.track == .microphone })
    let you = try #require(turns.first { $0.speaker == "You" }), chunk = try #require(chunks.first)
    #expect(you.start >= chunk.startSeconds && you.end <= chunk.startSeconds + Double(chunk.samples.count) / MeetingAudio.sampleRate)

    // Kept beside the live segments, so the transcript's source can be read and a render needs nothing again.
    let saved = try MeetingPostProcessor.loadSegments(directory.appendingPathComponent(MeetingStorage.echoCancelledSegmentsFile))
    #expect(saved.map(\.text) == ["alpha1 beta1"])
    #expect(saved.allSatisfy { $0.track == .microphone })
    let processed = try report(directory)
    #expect(processed.echoCancelled == true)
    #expect(processed.liveMicrophoneWords == 5)
    #expect(processed.echoCancelledMicrophoneWords == 2)
    #expect(processed.echoCancelSeconds != nil && processed.echoTranscribeSeconds != nil)
    #expect(shown(try MeetingPostProcessor.render(directory: directory)) == shown(turns))
}

@Test func echoCancellationLeavesTheRecordingsFilesAsTheyWere() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try loudspeakerCall(in: root)
    let recorded = [MeetingStorage.audioFile(.microphone), MeetingStorage.audioFile(.system), MeetingStorage.segmentsFile,
                    MeetingStorage.sessionFile]
    func contents() throws -> [Data] { try recorded.map { try Data(contentsOf: directory.appendingPathComponent($0)) } }
    let before = try contents()
    _ = try await MeetingStore(root: root, options: cancelling()).process(directory.lastPathComponent)
    #expect(try contents() == before)
}

@Test func theCancellerHearsTheSystemTrackAtTheMicrophonesLength() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    // The system track stopped 2 s before the microphone did.
    let directory = try loudspeakerCall(in: root, systemSeconds: 8)
    let heard = Mutex<(microphone: Int, reference: [Float])>((0, []))
    let options = cancelling { microphone, reference, _ in
        heard.withLock { $0 = (microphone.count, reference) }
        return Array(ownSpeech.prefix(microphone.count))
    }
    _ = try await MeetingStore(root: root, options: options).process(directory.lastPathComponent)
    let (microphone, reference) = heard.withLock { $0 }
    let system = try WAVFile.readSamples(directory.appendingPathComponent(MeetingStorage.audioFile(.system)))
    #expect(microphone == 160_000)
    #expect(reference.count == microphone)
    #expect(Array(reference.prefix(system.count)) == system)
    #expect(reference.dropFirst(system.count).allSatisfy { $0 == 0 })
}

/// The transcript a run gives with the live microphone lines, as before echo cancellation.
private func liveTranscript(in root: URL) async throws -> [String] {
    let directory = try loudspeakerCall(in: root.appendingPathComponent("live", isDirectory: true))
    return shown(try await MeetingStore(root: directory.deletingLastPathComponent(), options: Fixtures.options(spans: []))
        .process(directory.lastPathComponent))
}

@Test func aCancellerThatFailsLeavesTheLiveMicrophoneLines() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let live = try await liveTranscript(in: root)
    #expect(live == ["Them: hello there everyone", "You: yes please", "Them: shall we start", "You: shell we stark"])

    for canceller: MeetingEchoCanceller in [{ @Sendable _, _, _ in throw CancellerBroke() },
                                            { @Sendable microphone, _, _ in Array(microphone.dropLast()) }] {
        let meetings = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let directory = try loudspeakerCall(in: meetings)
        let lines = Mutex<[String]>([])
        let turns = try await MeetingStore(root: meetings, options: cancelling(canceller))
            .process(directory.lastPathComponent) { line in lines.withLock { $0.append(line) } }
        #expect(shown(turns) == live)
        #expect(lines.withLock { $0 }.filter { $0.hasPrefix("echo cancellation failed") }.count == 1)
        #expect(try report(directory).echoCancelled == false)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(MeetingStorage.echoCancelledSegmentsFile).path))
    }
}

@Test func aSpeechModelThatFailsOnTheCleanedAudioLeavesTheLiveMicrophoneLines() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let live = try await liveTranscript(in: root)
    let directory = try loudspeakerCall(in: root)
    var options = cancelling()
    options.transcribeLater = { _, _ in throw CancellerBroke() }
    let turns = try await MeetingStore(root: root, options: options).process(directory.lastPathComponent)
    #expect(shown(turns) == live)
    #expect(try report(directory).echoCancelled == false)
}

@Test func withoutASpeechModelOrWithEchoCancellationOffTheTranscriptIsAsBefore() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let live = try await liveTranscript(in: root)
    let called = Counter()
    let canceller: MeetingEchoCanceller = { microphone, _, _ in called.increment(); return microphone }

    var noEngine = cancelling(canceller)
    noEngine.transcribeLater = nil
    var off = cancelling(canceller)
    off.cancelsEcho = false
    for options in [noEngine, off] {
        let meetings = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let directory = try loudspeakerCall(in: meetings)
        #expect(shown(try await MeetingStore(root: meetings, options: options).process(directory.lastPathComponent)) == live)
        let processed = try report(directory)
        #expect(processed.echoCancelled == nil && processed.liveMicrophoneWords == nil)
    }
    #expect(called.value == 0)
    // A test's options, with a diarizer of its own, never fetch the real canceller.
    #expect(Fixtures.options(spans: []).echoCanceller == nil)
}

@Test func aConversationInTheRoomIsntEchoCancelled() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try loudspeakerCall(in: root)
    let url = directory.appendingPathComponent(MeetingStorage.sessionFile)
    var info = try JSONDecoder.meetingDates.decode(MeetingSessionInfo.self, from: Data(contentsOf: url))
    info.kind = .inPerson
    try JSONEncoder.pretty.encode(info).write(to: url)
    let called = Counter()
    _ = try await MeetingStore(root: root, options: cancelling { microphone, _, _ in called.increment(); return microphone })
        .process(directory.lastPathComponent)
    #expect(called.value == 0)
    #expect(!MeetingPostProcessor.cancelsEcho(in: directory))
}

@Test func echoCancellationRunsWhileTheVoicesAreToldApart() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try loudspeakerCall(in: root)
    // The canceller doesn't return until the diarizer has started, and the diarizer notes whether the canceller was
    // still running then: one after the other, in either order, never sets `overlapped`.
    let cancelling = Mutex(false), diarizing = Mutex(false), overlapped = Mutex(false)
    var options = MeetingPostProcessOptions(preset: "offline", diarizer: { _, _ in
        // Waits a while for the canceller to start: it only does before this returns if the two run at once.
        for _ in 0..<3_000 where !cancelling.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
        overlapped.withLock { $0 = cancelling.withLock { $0 } }
        diarizing.withLock { $0 = true }
        return DiarizationResult(spans: [])
    }, dictationSpans: { _ in [] }, echoCanceller: { microphone, _, _ in
        cancelling.withLock { $0 = true }
        // Bounded, so running one after the other fails the test rather than hanging it.
        for _ in 0..<3_000 where !diarizing.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
        cancelling.withLock { $0 = false }
        return Array(ownSpeech.prefix(microphone.count))
    })
    options.transcribeLater = { chunks, recognition in try await MeetingTranscriber.transcribeAll(chunks, engine: ScriptedEngine(), options: recognition) }
    _ = try await MeetingStore(root: root, options: options).process(directory.lastPathComponent)
    #expect(overlapped.withLock { $0 })
}

@Test func cancellingTheRunStillStopsIt() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try loudspeakerCall(in: root)
    await #expect(throws: CancellationError.self) {
        try await MeetingPostProcessor.run(directory: directory, options: cancelling { _, _, _ in throw CancellationError() })
    }
}

@Test func theEchoCancelledLinesStayWhenTheAudioIsGone() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try loudspeakerCall(in: root)
    let id = directory.lastPathComponent
    let first = try await MeetingStore(root: root, options: cancelling()).process(id)
    // Try Again after the audio was deleted: nothing can be cancelled again, so what the first run heard stands.
    let store = MeetingStore(root: root, options: cancelling())
    try await store.deleteAudio(id)
    let again = try await store.process(id)
    #expect(shown(again) == shown(first))
    #expect(try report(directory).echoCancelled == true)
    #expect(try report(directory).echoCancelSeconds == nil)
}

@Test func anExportedFixtureKeepsTheEchoCancelledLines() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try loudspeakerCall(in: root)
    let store = MeetingStore(root: root, options: cancelling())
    _ = try await store.process(directory.lastPathComponent)
    let destination = root.appendingPathComponent("fixture", isDirectory: true)
    let files = try await store.exportFixture(directory.lastPathComponent, to: destination)
    #expect(files.contains(MeetingStorage.echoCancelledSegmentsFile))
}

@Test func downloadsSideBySideReportOneFractionThatNeverGoesBack() {
    let reported = Mutex<[Double?]>([])
    let downloads = CombinedDownload { fraction in reported.withLock { $0.append(fraction) } }
    let speaker = downloads.part("speaker", bytes: 300), echo = downloads.part("echo", bytes: 100)
    speaker(0)
    echo(0)
    echo(0.5)
    echo(nil)
    speaker(0.5)
    speaker(nil)
    #expect(reported.withLock { $0 } == [0, 0, 0.125, 0.25, 0.625, nil])
}

/// GoblinEngines' tests check that the pinned files are this bundle.
@Test func theEchoCancellerLoadsTheBundleThatsPinned() {
    #expect(MeetingEchoModel.bundleName == "localvqe-v1.3-4.8M-256ms.mlmodelc")
    #expect(MeetingEchoModel.files.manifestID == "localvqe-v1.3-256ms")
    #expect(MeetingEchoModel.files.downloadBytes > 19_000_000)
}

/// A canceller that subtracts the reference and hands its output back one hop late, as LocalVQE does; it breaks on its
/// `breaksAt`th call.
private actor DelayedSubtraction {
    private var pending: [Float] = []
    private var calls = 0
    private let breaksAt: Int?
    init(breaksAt: Int? = nil) { self.breaksAt = breaksAt }

    func enhance(_ microphone: [Float], _ reference: [Float]) throws -> [Float] {
        calls += 1
        if let breaksAt, calls >= breaksAt { throw CancellerBroke() }
        pending += zip(microphone, reference).map { $0 - $1 }
        let ready = max(0, pending.count - 256)
        defer { pending.removeFirst(ready) }
        return Array(pending.prefix(ready))
    }

    func flush() -> [Float] { defer { pending = [] }; return pending }

    nonisolated var stream: LiveEchoStream {
        LiveEchoStream(enhance: { try await self.enhance($0, $1) }, flush: { await self.flush() })
    }
}

private final class Heard<Item>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Item] = []
    var value: [Item] { lock.withLock { items } }
    func add(_ item: Item) { lock.withLock { items.append(item) } }
}

/// To within what the recording's 16 bits round off: the live canceller hears the values the recording holds.
private func sameChunks(_ got: [SpeechChunk], _ expected: [SpeechChunk]) -> Bool {
    got.count == expected.count && zip(got, expected).allSatisfy { got, expected in
        got.startSample == expected.startSample && got.samples.count == expected.samples.count
            && zip(got.samples, expected.samples).allSatisfy { abs($0 - $1) < 1e-4 }
    }
}

@Test func theLiveTranscriptHearsTheMicrophoneWithTheCallTakenOutOnTheSameTimeline() async {
    let own = tone([1.0...2.0, 4.0...5.0], seconds: 6, frequency: 330)
    let call = tone([2.5...3.5], seconds: 6)
    let heard = zip(own, call).map { $0 + $1 }
    let chunks = Heard<SpeechChunk>()
    let canceller = LiveEchoCanceller(load: { DelayedSubtraction().stream }, log: { _ in }, onChunk: chunks.add)
    // The call's track arrives in bigger, later pieces than the microphone's, as a tap and a mic do.
    var microphone = 0, system = 0
    while microphone < heard.count || system < call.count {
        if microphone < heard.count {
            canceller.microphone(Array(heard[microphone..<min(microphone + 1_000, heard.count)]))
            microphone += 1_000
        }
        if microphone > system + 3_000 || microphone >= heard.count, system < call.count {
            canceller.system(Array(call[system..<min(system + 3_000, call.count)]))
            system += 3_000
        }
    }
    await canceller.finish()
    #expect(sameChunks(chunks.value, SpeechChunker.chunks(of: own, track: .microphone)))
}

@Test func theMicrophonesSpeakerModelGetsTheCleanedAudioWholeAndInOrderOrTheMicAsHeard() async {
    let own = tone([1.0...2.0, 4.0...5.0], seconds: 6, frequency: 330)
    let call = tone([2.5...3.5], seconds: 6)
    let heard = zip(own, call).map { $0 + $1 }
    // With the call taken out, whole and in order from the session's first sample, so its voices land on the lines.
    let cleaned = Heard<[Float]>()
    let canceller = LiveEchoCanceller(load: { DelayedSubtraction().stream }, log: { _ in }, onSamples: cleaned.add, onChunk: { _ in })
    for start in stride(from: 0, to: heard.count, by: 1_600) {
        canceller.microphone(Array(heard[start..<min(start + 1_600, heard.count)]))
        canceller.system(Array(call[start..<min(start + 1_600, call.count)]))
    }
    await canceller.finish()
    let samples = cleaned.value.flatMap { $0 }
    #expect(samples.count == own.count)
    #expect(zip(samples, own).allSatisfy { abs($0 - $1) < 1e-4 })

    // As heard when the canceller isn't there, still every sample once.
    let raw = Heard<[Float]>()
    let without = LiveEchoCanceller(load: { nil }, log: { _ in }, onSamples: raw.add, onChunk: { _ in })
    without.microphone(heard)
    await without.finish()
    #expect(raw.value.flatMap { $0 } == heard)
}

@Test func aStalledCallTrackPairsWithSilenceAndAMissingOrBrokenCancellerPassesTheMicrophoneThrough() async {
    // The microphone waits for the call's sound as far as it has come, and goes on against silence when told it stalled.
    var pairing = EchoPairing()
    pairing.addMicrophone([Float](repeating: 0.1, count: 48_000))
    pairing.addReference([Float](repeating: 0.2, count: 16_000))
    #expect(pairing.take(all: false)?.reference == [Float](repeating: 0.2, count: 16_000))
    #expect(pairing.take(all: false) == nil)
    #expect(pairing.take(all: true)?.reference == [Float](repeating: 0, count: 32_000))

    // The canceller breaks partway: the transcript gets the same speech chunks, at the same samples, as from the
    // microphone as heard.
    let heard = tone([1.0...2.0, 4.0...5.0], seconds: 6, frequency: 330)
    let chunks = Heard<SpeechChunk>()
    let log = Heard<String>()
    let canceller = LiveEchoCanceller(load: { DelayedSubtraction(breaksAt: 8).stream }, log: log.add, onChunk: chunks.add)
    for start in stride(from: 0, to: heard.count, by: 1_600) {
        canceller.microphone(Array(heard[start..<min(start + 1_600, heard.count)]))
        canceller.system([Float](repeating: 0, count: min(1_600, heard.count - start)))
    }
    await canceller.finish()
    #expect(sameChunks(chunks.value, SpeechChunker.chunks(of: heard, track: .microphone)))
    #expect(log.value.contains { $0.hasPrefix("live echo cancellation stopped") })

    // Not downloaded: as heard from the start.
    let unloaded = Heard<SpeechChunk>()
    let without = LiveEchoCanceller(load: { nil }, log: { _ in }, onChunk: unloaded.add)
    without.microphone(heard)
    await without.finish()
    #expect(sameChunks(unloaded.value, SpeechChunker.chunks(of: heard, track: .microphone)))
}

// MARK: The cleaned microphone kept from the call

/// A finished 6 s call recorded through the real recorders and live canceller, whose cleaned microphone is kept when
/// the canceller held up. The other side stops a second before the end, and the microphone clips once.
private func recordedCall(in root: URL, name: String = "call", breaksAt: Int? = nil, loads: Bool = true, keeping: Bool = true,
                          log: Heard<String> = Heard()) async throws -> URL {
    let directory = try Fixtures.meeting(in: root, name: name, seconds: 6, segments: [Fixtures.segment(.system, "hello there everyone", at: 2.5)])
    let call = tone([2.5...3.5], seconds: 5)
    var heard = tone([1.0...2.0, 4.0...5.0], seconds: 6, frequency: 330)
    for index in call.indices { heard[index] += call[index] }
    heard[20_000] = 1.4
    let echo = LiveEchoCanceller(load: { loads ? DelayedSubtraction(breaksAt: breaksAt).stream : nil }, keepingIn: keeping ? directory : nil,
                                 log: log.add, onChunk: { _ in })
    let microphone = try TrackRecorder(track: .microphone, directory: directory, sessionStart: 0, onChunk: nil,
                                       onSamples: { echo.microphone($0) }, onEvent: { _ in })
    let system = try TrackRecorder(track: .system, directory: directory, sessionStart: 0, onChunk: nil,
                                   onSamples: { echo.system($0) }, onEvent: { _ in })
    for start in stride(from: 0, to: heard.count, by: 1_600) {
        // The microphone dropped out for 0.4 s, which the recorder fills with silence.
        guard !(8_000..<14_400).contains(start) else { continue }
        let host = Double(start) / MeetingAudio.sampleRate
        microphone.append(CapturedBuffer(samples: Array(heard[start..<start + 1_600]), sampleRate: 16_000, hostSeconds: host))
    }
    for start in stride(from: 0, to: call.count, by: 1_600) {
        system.append(CapturedBuffer(samples: Array(call[start..<start + 1_600]), sampleRate: 16_000,
                                     hostSeconds: Double(start) / MeetingAudio.sampleRate))
    }
    _ = microphone.finish()
    _ = system.finish()
    await echo.finish()
    return directory
}

private func track(_ track: MeetingTrack, _ directory: URL) throws -> [Float] {
    try WAVFile.readSamples(directory.appendingPathComponent(MeetingStorage.audioFile(track)))
}

private func hasCleaned(_ directory: URL) -> Bool { FileManager.default.fileExists(atPath: CleanedMicrophone.url(in: directory).path) }

/// What the canceller gives for the two tracks after the call, as the live one is tested.
private let subtracting: MeetingEchoCanceller = { microphone, reference, _ in zip(microphone, reference).map { $0 - $1 } }

private func load(_ directory: URL) throws -> [Float]? {
    CleanedMicrophone.load(from: directory, microphone: try track(.microphone, directory), system: try track(.system, directory), log: { _ in })
}

@Test func theMicrophoneCancelledDuringTheCallIsUsedInsteadOfCancellingItAgain() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try await recordedCall(in: root)
    // The very samples the pass after the call makes from the two WAVs, in a file no more open than they are.
    let expected = try await subtracting(track(.microphone, directory), track(.system, directory) + [Float](repeating: 0, count: 16_000), { _ in })
    #expect(try load(directory) == expected)
    func permissions(_ url: URL) throws -> Int? { try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }
    #expect(try permissions(CleanedMicrophone.url(in: directory)) == permissions(directory.appendingPathComponent(MeetingStorage.audioFile(.microphone))))

    let runs = Counter(), transcribed = Collected()
    let turns = try await MeetingStore(root: root, options: cancelling({ runs.increment(); return try await subtracting($0, $1, $2) },
                                                                       transcribed: transcribed)).process("call")
    #expect(runs.value == 0)
    // Gone once it has done its work, and the recording is still there.
    #expect(!hasCleaned(directory))
    #expect(try track(.microphone, directory).count == 96_000)
    #expect(try report(directory).echoCancelled == true)

    // Without it: cancelled after the call, with the same transcript from the same speech.
    let plain = try await recordedCall(in: root, name: "plain", keeping: false)
    let again = Collected()
    let slow = try await MeetingStore(root: root, options: cancelling({ runs.increment(); return try await subtracting($0, $1, $2) },
                                                                      transcribed: again)).process("plain")
    #expect(runs.value == 1)
    #expect(shown(turns) == shown(slow))
    #expect(transcribed.value.map(\.startSample) == again.value.map(\.startSample))
    #expect(transcribed.value.map(\.samples) == again.value.map(\.samples))
}

@Test func aCleanedMicrophoneThatIsntExactlyThisRecordingsIsNeverUsed() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try await recordedCall(in: root)
    let microphone = try track(.microphone, directory), system = try track(.system, directory)
    let url = CleanedMicrophone.url(in: directory), whole = try Data(contentsOf: url)
    func loads(_ data: Data, microphone heard: [Float]? = nil, system call: [Float]? = nil, model: String = MeetingEchoModel.files.identity) throws -> Bool {
        try data.write(to: url)
        let used = CleanedMicrophone.load(from: directory, microphone: heard ?? microphone, system: call ?? system, model: model, log: { _ in }) != nil
        // One that can't be used goes at once.
        #expect(hasCleaned(directory) == used)
        return used
    }
    #expect(try loads(whole))
    // The app went before the seal was written, whether or not every sample was.
    #expect(try !loads(Data(count: CleanedMicrophone.sealBytes) + whole.dropFirst(CleanedMicrophone.sealBytes)))
    #expect(try !loads(whole.prefix(10_000)))
    #expect(try !loads(Data()))
    #expect(try !loads(whole.dropLast(4)))
    #expect(try !loads(whole + Data(count: 4)))
    // One bit of the file, or the smallest step in one sample of either track, is another recording.
    var damaged = whole
    damaged[whole.count / 2] ^= 1
    #expect(try !loads(damaged))
    var other = microphone
    other[50_000] += 1 / 32_768
    #expect(try !loads(whole, microphone: other))
    other = system
    other[50_000] += 1 / 32_768
    #expect(try !loads(whole, system: other))
    #expect(try !loads(whole, microphone: Array(microphone.dropLast())))
    #expect(try !loads(whole, system: []))
    #expect(try !loads(whole, model: "another model"))
    // Call audio the microphone's end cuts off was never cancelled either way.
    #expect(try loads(whole, system: system + [Float](repeating: 0, count: 16_000) + [0.5]))
}

@Test func aCancellerThatWasNeverOnOrStoppedPartwayKeepsNoCleanedMicrophone() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let log = Heard<String>()
    for directory in [try await recordedCall(in: root, name: "off", loads: false), try await recordedCall(in: root, name: "stopped", breaksAt: 2, log: log)] {
        #expect(!hasCleaned(directory))
        let runs = Counter()
        _ = try await MeetingStore(root: root, options: cancelling { runs.increment(); return try await subtracting($0, $1, $2) })
            .process(directory.lastPathComponent)
        #expect(runs.value == 1)
    }
    #expect(log.value.contains { $0.contains("not kept") })
}

@Test func callAudioTheCancellerDidntPairKeepsTheCleanedMicrophoneFromBeingUsed() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let microphone = tone([0.2...1.8], seconds: 2, frequency: 330)
    func recorded(_ samples: [Float]) -> [Float] { samples.map { WAVFile.sample(WAVFile.stored($0)) } }
    /// The call's track goes quiet for longer than the canceller waits, then its second half turns up.
    func used(late: [Float]) async throws -> Bool {
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cleaned = Heard<[Float]>()
        let echo = LiveEchoCanceller(load: { DelayedSubtraction().stream }, keepingIn: directory, log: { _ in }, onSamples: cleaned.add,
                                     onChunk: { _ in })
        echo.system([Float](repeating: 0.1, count: 16_000))
        echo.microphone(Array(microphone.prefix(16_000)))
        try await Task.sleep(for: .seconds(LiveEchoCanceller.stallSeconds + 0.2))
        echo.microphone(Array(microphone.dropFirst(16_000)))
        // The microphone must have gone on against silence before the rest comes.
        for _ in 0..<500 where cleaned.value.reduce(0, { $0 + $1.count }) < 31_000 { try await Task.sleep(for: .milliseconds(20)) }
        echo.system(late)
        await echo.finish()
        return CleanedMicrophone.load(from: directory, microphone: recorded(microphone),
                                      system: recorded([Float](repeating: 0.1, count: 16_000) + late), log: { _ in }) != nil
    }
    #expect(try await !used(late: [Float](repeating: 0.1, count: 16_000)))
    // Late silence is what stood in for it: nothing was missed.
    #expect(try await used(late: [Float](repeating: 0, count: 16_000)))

    // The microphone was gone for longer than the call's sound is held, so some of it was let go unpaired.
    let directory = root.appendingPathComponent("gone", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let echo = LiveEchoCanceller(load: { DelayedSubtraction().stream }, keepingIn: directory, log: { _ in }, onChunk: { _ in })
    let call = [Float](repeating: 0.1, count: EchoPairing.maximumReference + EchoPairing.trimStep + 16_000)
    let silence = [Float](repeating: 0, count: call.count)
    echo.system(call)
    echo.microphone(silence)
    await echo.finish()
    #expect(CleanedMicrophone.load(from: directory, microphone: silence, system: recorded(call), log: { _ in }) == nil)
}

@Test func theCleanedMicrophoneGivesWayWhenTheDiskFillsUp() throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    var free: Int64 = CleanedMicrophone.minimumFreeBytes
    var log: [String] = []
    let writer = try #require(CleanedMicrophone.Writer(directory: root, free: { _ in free }, log: { log.append($0) }))
    let second = [Float](repeating: 0.1, count: 16_000)
    writer.heard(second, reference: second)
    writer.append(second)
    #expect(hasCleaned(root))
    free -= 1
    writer.heard(second, reference: second)
    writer.append(second)
    #expect(!hasCleaned(root))
    // It doesn't come back, whole-looking, when there's space again.
    free += 1
    writer.heard(second, reference: second)
    writer.append(second)
    writer.finish()
    #expect(!hasCleaned(root))
    #expect(log.count == 1)
    // Nowhere to write it: no writer, and nothing thrown at the recording.
    #expect(CleanedMicrophone.Writer(directory: root.appendingPathComponent("missing"), log: { _ in }) == nil)
}

@Test func theCleanedMicrophoneStaysForTryAgainAndGoesWithTheAudio() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    // Processing fails: it's kept, counted as audio and used when it's tried again.
    let retried = try await recordedCall(in: root, name: "retried")
    var failing = cancelling { _, _, _ in throw CancellerBroke() }
    failing.diarizer = { _, _ in throw CancellerBroke() }
    await #expect(throws: CancellerBroke.self) { try await MeetingStore(root: root, options: failing).process("retried") }
    #expect(hasCleaned(retried))
    let runs = Counter()
    let store = MeetingStore(root: root, options: cancelling { runs.increment(); return try await subtracting($0, $1, $2) })
    let tracks = (96_000 + 80_000) * 2 + 2 * 44
    #expect(await store.audioBytes() == tracks + 96_000 * 4 + CleanedMicrophone.sealBytes)
    // A fixture to replay doesn't carry it: it's made from the tracks that are there.
    let fixture = root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + "-fixture", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: fixture) }
    #expect(try await !store.exportFixture("retried", to: fixture).contains(MeetingStorage.cleanedMicrophoneFile))
    _ = try await store.process("retried")
    #expect(runs.value == 0)
    #expect(!hasCleaned(retried))
    #expect(await store.audioBytes() == tracks)
    // Processed again later: cancelled from the recording.
    _ = try await store.process("retried")
    #expect(runs.value == 1)

    let deleted = try await recordedCall(in: root, name: "deleted")
    try await store.deleteAudio("deleted")
    #expect(!hasCleaned(deleted))
}

@Test func aCleanedMicrophoneLeftBehindGoesAtLaunch() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MeetingStore(root: root, options: cancelling())
    func left(_ name: String, daysAgo: Double, _ change: (URL) throws -> Void = { _ in }) throws -> URL {
        let directory = try Fixtures.meeting(in: root, name: name, startedAt: Date().addingTimeInterval(-daysAgo * 86_400))
        try Data(count: 1_000).write(to: CleanedMicrophone.url(in: directory))
        try change(directory)
        return directory
    }
    func failed(_ directory: URL, starred: Bool = false) throws {
        var metadata = MeetingMetadata()
        metadata.failure = "it broke"
        metadata.starred = starred
        try metadata.write(directory)
    }
    // Finished, but the app went before it was deleted.
    let finished = try left("finished", daysAgo: 1) { try Data("[]".utf8).write(to: $0.appendingPathComponent(MeetingStorage.transcriptFile)) }
    let failedToday = try left("failed today", daysAgo: 1) { try failed($0) }
    let failedStarred = try left("failed and starred", daysAgo: 8) { try failed($0, starred: true) }
    let withoutTrack = try left("track gone", daysAgo: 1) {
        try failed($0)
        try FileManager.default.removeItem(at: $0.appendingPathComponent(MeetingStorage.audioFile(.microphone)))
    }
    let waiting = try left("still to process", daysAgo: 1)
    let recording = try left("recording", daysAgo: 0)
    await store.setRecording("recording", true)
    // Even with the developer flag that keeps the recordings themselves.
    #expect(await store.applyRetention(keepAudio: true).isEmpty)
    #expect([finished, failedToday, failedStarred, withoutTrack, waiting, recording].map(hasCleaned) == [false, true, false, false, true, true])
    #expect(FileManager.default.fileExists(atPath: failedStarred.appendingPathComponent(MeetingStorage.audioFile(.microphone)).path))
}

@Test func aRecordingTheAppDidntFinishIsCancelledFromItsTracks() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    // Killed while recording: no end in session.json, and a cleaned microphone without its seal.
    let killed = try await recordedCall(in: root, name: "killed")
    var info = try #require(MeetingStore.session(killed))
    info.endedAt = nil
    try JSONEncoder.pretty.encode(info).write(to: killed.appendingPathComponent(MeetingStorage.sessionFile))
    // Killed while Stop drained the canceller: the recording ended, but the cleaned microphone never got its seal.
    let draining = try await recordedCall(in: root, name: "draining")
    for directory in [killed, draining] {
        let file = try FileHandle(forWritingTo: CleanedMicrophone.url(in: directory))
        try file.write(contentsOf: Data(count: CleanedMicrophone.sealBytes))
        try file.close()
        try Fixtures.age(directory)
    }
    let runs = Counter()
    let store = MeetingStore(root: root, options: cancelling { runs.increment(); return try await subtracting($0, $1, $2) })
    #expect(Set(await store.repairUnfinished()) == ["killed", "draining"])
    #expect(runs.value == 2)
    #expect(!hasCleaned(killed) && !hasCleaned(draining))
    #expect(try report(killed).echoCancelled == true && report(draining).echoCancelled == true)
}
