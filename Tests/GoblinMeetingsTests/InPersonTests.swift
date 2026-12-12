import Foundation
import GoblinEngines
import Testing
@testable import GoblinMeetings

/// A conversation in the room: no system track, and the voices are split on the microphone.
@Test func inPersonMeetingSplitsVoicesOnTheMicrophone() async throws {
    let root = try Fixtures.temporaryDirectory()
    let directory = root.appendingPathComponent("chat", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var info = MeetingSessionInfo(title: "Conversation", source: "In person", target: "microphone only",
                                  startedAt: Date(timeIntervalSince1970: 1_800_000_000))
    info.kind = .inPerson
    info.endedAt = info.startedAt.addingTimeInterval(10)
    try JSONEncoder.pretty.encode(info).write(to: directory.appendingPathComponent(MeetingStorage.sessionFile))
    try Fixtures.writeSegments([
        Fixtures.segment(.microphone, "shall we look at the plan", at: 0.5),
        Fixtures.segment(.microphone, "yes the launch is friday", at: 4.5),
    ], to: directory)
    try Fixtures.writeWAV(Fixtures.silence(seconds: 10), to: directory.appendingPathComponent(MeetingStorage.audioFile(.microphone)))
    let spans = [DiarizedSpan(speaker: 0, start: 0.3, end: 2.5), DiarizedSpan(speaker: 1, start: 4.3, end: 6.5)]

    let turns = try await MeetingPostProcessor.run(directory: directory, options: Fixtures.options(spans: spans))

    #expect(turns.map(\.speaker) == ["Speaker 1", "Speaker 2"])
    #expect(turns.allSatisfy { $0.track == .microphone })
    #expect(!turns.contains { $0.speaker == MeetingPostProcessor.microphoneLabel })
}

/// Audio deleted after a failed run: Try Again still writes the transcript from the lines, under one voice.
@Test func inPersonMeetingProcessesAfterItsAudioIsDeleted() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appendingPathComponent("chat", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var info = MeetingSessionInfo(title: "Conversation", source: "In person", target: "microphone only",
                                  startedAt: Date(timeIntervalSince1970: 1_800_000_000))
    info.kind = .inPerson
    info.endedAt = info.startedAt.addingTimeInterval(10)
    try JSONEncoder.pretty.encode(info).write(to: directory.appendingPathComponent(MeetingStorage.sessionFile))
    try Fixtures.writeSegments([Fixtures.segment(.microphone, "shall we look at the plan", at: 0.5)], to: directory)
    let calls = Counter()

    let turns = try await MeetingPostProcessor.run(directory: directory, options: Fixtures.options(spans: [], calls: calls))

    #expect(turns.map(\.text) == ["shall we look at the plan"])
    #expect(calls.value == 0)
    #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent(MeetingStorage.transcriptFile).path))
}

@Test func inPersonTargetDescribesItselfAndCallsDecodeWithoutAKind() throws {
    #expect(SystemAudioTarget.none.description == "microphone only")
    let old = #"{"title":"Old call","source":"Zoom","target":"app","startedAt":"2026-11-15T10:00:00Z","maximumBacklog":0,"decodeMilliseconds":[]}"#
    let decoded = try JSONDecoder.meetingDates.decode(MeetingSessionInfo.self, from: Data(old.utf8))
    #expect(decoded.kind == nil)
}

/// A capture the app brings, as an iPhone does: it delivers what the test hands it.
private final class BroughtMicrophone: MeetingAudioSource, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (CapturedBuffer) -> Void)?
    private var stopCount = 0
    var stops: Int { lock.withLock { stopCount } }

    func start(onEvent: @escaping @Sendable (String) -> Void, onProblem: @escaping @Sendable (MeetingCaptureProblem) -> Void,
               handler: @escaping @Sendable (CapturedBuffer) -> Void) throws {
        lock.withLock { self.handler = handler }
    }

    func stop() { lock.withLock { handler = nil; stopCount += 1 } }

    func deliver(_ buffer: CapturedBuffer) { lock.withLock { handler }?(buffer) }
}

/// The whole in-person path as an app without the Mac's captures runs it: its own microphone at its own sample rate,
/// then Stop and processing.
@Test func aConversationIsRecordedFromAMicrophoneTheAppBrings() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let microphone = BroughtMicrophone()
    let session = try MeetingSession(title: "Conversation", source: "In person", microphone: microphone,
                                     engine: ScriptedEngine(), root: root, onSegment: { _ in })
    try await session.start()
    let base = HostClock.now
    for n in 0..<30 {
        microphone.deliver(CapturedBuffer(samples: [Float](repeating: 0.3, count: 4_800), sampleRate: 48_000,
                                          hostSeconds: base + Double(n) * 0.1))
    }
    let info = await session.stop()

    #expect(microphone.stops == 1)
    #expect(info.kind == .inPerson && info.target == SystemAudioTarget.none.description)
    #expect(info.system == nil)
    #expect(!FileManager.default.fileExists(atPath: session.directory.appendingPathComponent(MeetingStorage.audioFile(.system)).path))
    // Three seconds at 48 kHz land as three seconds at 16 kHz, after the moment it took the first buffer to arrive.
    let recorded = Double(info.microphone?.samples ?? 0) / MeetingAudio.sampleRate - (info.microphone?.paddedLeadSeconds ?? 0)
    #expect(abs(recorded - 3) < 0.05)

    let store = MeetingStore(root: root, options: Fixtures.options(spans: [DiarizedSpan(speaker: 0, start: 0, end: 4)]))
    let turns = try await store.process(session.directory.lastPathComponent)
    #expect(!turns.isEmpty && turns.allSatisfy { $0.track == .microphone && $0.speaker == "Speaker 1" })
}

/// A speech model that hears the first chunk and never gets through the next, as one slower than the conversation
/// (or still downloading) is at the moment the app is killed.
private final class BehindEngine: PCMSpeechEngine, @unchecked Sendable {
    let identifier = "behind"
    let maximumWindowSamples = 16_000 * 30
    private let lock = NSLock()
    private var calls = 0
    private var released = false

    func release() { lock.withLock { released = true } }
    func prepare() async throws {}
    func unload() async {}
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult { TranscriptionResult(text: "") }

    func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult {
        // Timed to the chunk's end, as the meeting's speech model times every word.
        if lock.withLock({ calls += 1; return calls }) == 1 {
            return TranscriptionResult(text: "heard live", tokens: [TranscriptionToken(text: "▁heard live", startSeconds: 0, endSeconds:
                Double(samples.count) / MeetingAudio.sampleRate, confidence: 1)])
        }
        while !lock.withLock({ released }) { try await Task.sleep(for: .milliseconds(5)) }
        return TranscriptionResult(text: "")
    }
}

/// The app is killed mid-recording with speech still waiting for the speech model. The audio was kept, so the repair
/// at the next launch transcribes what the live transcript never got to, once, and leaves its lines alone.
@Test func aRecordingKilledWithSpeechStillQueuedEndsWithThatSpeechInItsTranscript() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let microphone = BroughtMicrophone(), engine = BehindEngine(), heardLive = Counter()
    let session = try MeetingSession(title: "Conversation", source: "In person", microphone: microphone, engine: engine,
                                     root: root, onSegment: { _ in heardLive.increment() })
    try await session.start()
    // Three stretches of speech with a pause between them; the kill comes in the middle of the third.
    let base = HostClock.now
    var sent = 0
    for (level, seconds) in [(0, 0.5), (0.3, 2), (0, 1), (0.3, 2), (0, 1), (0.3, 2)] as [(Float, Double)] {
        let samples = [Float](repeating: level, count: Int(seconds * MeetingAudio.sampleRate))
        microphone.deliver(CapturedBuffer(samples: samples, sampleRate: MeetingAudio.sampleRate,
                                          hostSeconds: base + Double(sent) / MeetingAudio.sampleRate))
        sent += samples.count
    }
    let audio = session.directory.appendingPathComponent(MeetingStorage.audioFile(.microphone))
    for _ in 0..<400 where MeetingStore.audioBytes(audio) < 44 + sent * 2 || heardLive.value == 0 {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(MeetingStore.audioBytes(audio) >= 44 + sent * 2 && heardLive.value == 1)
    // Killed: nothing is stopped or closed, and the next launch comes later.
    try Fixtures.age(session.directory)

    var options = Fixtures.options(spans: [DiarizedSpan(speaker: 0, start: 0, end: 9)])
    options.transcribeLater = { chunks, recognition in
        try await MeetingTranscriber.transcribeAll(chunks, engine: ScriptedEngine(), options: recognition)
    }
    let store = MeetingStore(root: root, options: options)
    let id = session.directory.lastPathComponent
    #expect(await store.repairUnfinished() == [id])
    let summary = try await store.summary(id)
    #expect(summary.state == .ready && summary.wasInterrupted)
    let lines = try MeetingPostProcessor.loadSegments(session.directory.appendingPathComponent(MeetingStorage.segmentsFile))
    #expect(lines.map(\.text) == ["heard live", "alpha1 beta1", "alpha2 beta2"])
    #expect(try await store.detail(id).turns.map(\.text).joined(separator: " ") == "heard live alpha1 beta1 alpha2 beta2")
    // Processing it again finds nothing more to transcribe.
    _ = try await store.process(id)
    #expect(try MeetingPostProcessor.loadSegments(session.directory.appendingPathComponent(MeetingStorage.segmentsFile)).count == 3)

    engine.release()
    _ = await session.stop()
}

/// Cut again after the kill, the audio can fall into other chunks than it did live: a call's microphone is heard live
/// with the echo taken out, and the file keeps it raw. A chunk that runs on past the last line heard live, or past a
/// chunk already left for after the call, has that rest transcribed; the line heard live stays as it was.
@Test func speechPastTheLastLineOrAChunkAlreadyLeftIsRecoveredWhereTheCutsMoved() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appendingPathComponent("call", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    // Speech from 0.5 to 2.5 s and, after a pause too short to cut at, on to 4.5 s; then 6 to 8 s.
    var samples: [Float] = []
    for (level, seconds) in [(0, 0.5), (0.3, 2), (0, 0.3), (0.3, 1.7), (0, 1.5), (0.3, 2), (0, 2)] as [(Float, Double)] {
        samples += [Float](repeating: level, count: Int(seconds * MeetingAudio.sampleRate))
    }
    try Fixtures.writeWAV(samples, to: directory.appendingPathComponent(MeetingStorage.audioFile(.microphone)))
    let cuts = SpeechChunker.chunks(of: samples, track: .microphone)
    try #require(cuts.count == 2)
    // Live, the first stretch was cut at 2.5 s and heard; the second was left, cut 0.3 s shorter than it is now.
    try Fixtures.writeSegments([TranscriptSegment(track: .microphone, start: 0.5, end: 2.5, text: "heard live", words: [],
                                                  decodeMilliseconds: 0)], to: directory)
    let left = DeferredChunk(track: .microphone, startSample: cuts[1].startSample, sampleCount: cuts[1].samples.count - 4_800)
    try (JSONEncoder().encode(left) + Data([0x0A])).write(to: directory.appendingPathComponent(MeetingStorage.deferredFile))
    var info = MeetingSessionInfo(title: "Call", source: "Call", target: "microphone", startedAt: Date(timeIntervalSince1970: 1_800_000_000))
    info.transcriptOpen = true

    var tracks = MeetingPostProcessor.Tracks(directory: directory)
    try MeetingPostProcessor.deferUntranscribed(session: info, tracks: &tracks, log: { _ in })
    let heard = 40_001, end = cuts[0].startSample + cuts[0].samples.count
    #expect(MeetingPostProcessor.deferredChunks(directory) == [
        DeferredChunk(track: .microphone, startSample: heard, sampleCount: end - heard),
        left,
        DeferredChunk(track: .microphone, startSample: left.startSample + left.sampleCount, sampleCount: 4_800),
    ])

    var options = Fixtures.options(spans: [])
    options.transcribeLater = { chunks, recognition in
        try await MeetingTranscriber.transcribeAll(chunks, engine: ScriptedEngine(), options: recognition)
    }
    // This pass already decoded the track during repair. A new attempt should see a deletion.
    try FileManager.default.removeItem(at: directory.appendingPathComponent(MeetingStorage.audioFile(.microphone)))
    var retry = MeetingPostProcessor.Tracks(directory: directory)
    #expect(try retry.samples(.microphone).isEmpty)
    let count = try await MeetingPostProcessor.transcribeDeferred(session: info, options: options, tracks: &tracks, log: { _ in })
    #expect(count == 3)
    let lines = try MeetingPostProcessor.loadSegments(directory.appendingPathComponent(MeetingStorage.segmentsFile))
    #expect(lines.map(\.text) == ["heard live", "alpha1 beta1", "alpha2 beta2", "alpha3 beta3"])
}

/// A Stop that can't save what the live transcript left (a full disk) keeps the recording open to the repair, which
/// cuts that speech from the audio again.
@Test func aStopWhoseWritesFailedLeavesTheSpeechToBeRecovered() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let microphone = BroughtMicrophone(), engine = BehindEngine()
    let session = try MeetingSession(title: "Conversation", source: "In person", microphone: microphone, engine: engine,
                                     root: root, onSegment: { _ in })
    try await session.start()
    // deferred.jsonl won't open.
    try FileManager.default.createDirectory(at: session.directory.appendingPathComponent(MeetingStorage.deferredFile),
                                            withIntermediateDirectories: true)
    let base = HostClock.now
    var sent = 0
    for level in [0.3, 0, 0.3, 0, 0.3] as [Float] {
        let samples = [Float](repeating: level, count: 32_000)
        microphone.deliver(CapturedBuffer(samples: samples, sampleRate: MeetingAudio.sampleRate,
                                          hostSeconds: base + Double(sent) / MeetingAudio.sampleRate))
        sent += samples.count
    }
    let info = await session.stop(transcriptDeadline: .milliseconds(200))
    #expect(info.transcriptOpen == true)
    engine.release()
}
