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
