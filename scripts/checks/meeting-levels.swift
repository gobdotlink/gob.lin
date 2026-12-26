import Combine
import Foundation
@testable import GoblinApp
import GoblinEngines
import GoblinMeetings

/// Ticks a recording fed by a synthetic mic. A tick where only the levels moved must leave `MeetingsController`'s own
/// observers (Settings, the popover, the Sidekick, the menu bar) alone, and still move the meters; one where anything
/// else changed must reach them. Opens no window and never touches a microphone.
@main
private struct MeetingLevelsCheck {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("goblin-levels-\(UUID().uuidString)", isDirectory: true)
        let suite = "app.goblin.meeting-levels-check." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let meetings = MeetingsController(defaults: defaults, servicesEnabled: false, speechModels: SpeechModelService(defaults: defaults),
                                          gate: SpeechPriorityGate(), root: root)
        let microphone = SyntheticMicrophone()
        let session = try MeetingSession(title: "Levels", source: "In person", microphone: microphone, engine: SilentEngine(),
                                         root: root, onSegment: { _ in })
        try await session.start()
        var recording = MeetingsController.Recording(title: "Levels", app: "Zoom", startedAt: Date())
        recording.lines = [MeetingLine(id: UUID(), speaker: "Them", start: 1, text: "Hello.")]
        meetings.preview(recording, session: session)

        var published = 0
        let watching = meetings.objectWillChange.sink { published += 1 }
        defer { watching.cancel() }
        let sidekick = SidekickLevels()
        let feeding = meetings.levels.$reading.dropFirst().sink { sidekick.push(microphone: $0.microphone, system: $0.system) }
        defer { feeding.cancel() }

        // Only the levels move: the meters get each one, in order, and nothing else hears of it.
        var expected: [Double] = []
        for level in stride(from: Float(-40), through: -12, by: 4) {
            try await microphone.play(level, into: session)
            meetings.tick()
            precondition(abs(meetings.levels.reading.microphone - level) < 0.1, "The meters must get the level the mic has now")
            expected.append(SidekickModel.meter(meetings.levels.reading.microphone))
        }
        precondition(sidekick.microphone == expected.suffix(5), "The meters show the last five levels, oldest first")
        precondition(published == 0, "A tick that only moves the levels must not redraw every view of the controller")

        // Neither does a mic that stops delivering, however long it lasts.
        for _ in 0..<20 { meetings.tick() }
        precondition(published == 0, "A quiet tick must not redraw every view of the controller")

        // Anything else a tick reads still arrives: here the session, which has its mic, clears a loss and a mute.
        recording.microphoneLost = true
        recording.muted = true
        meetings.preview(.recording(recording))
        published = 0
        meetings.tick()
        precondition(published == 1 && meetings.recording?.microphoneLost == false && meetings.recording?.muted == nil,
                     "A change in what's heard must reach the views on the next tick")

        // The countdown counts from the moment the app let go of the mic, with no tick in between.
        recording.microphoneLost = false
        recording.muted = nil
        recording.releasedSince = Date()
        meetings.preview(.recording(recording))
        let released = recording.releasedSince!
        meetings.tick()
        precondition(meetings.recording?.autoStopRemaining(at: released.addingTimeInterval(13)) == 47)
        precondition(meetings.isRecording, "It must not stop before the countdown ends")

        // And the recording stops by itself on the first tick after it, though nothing else changed.
        recording.releaseTimeout = 0
        meetings.preview(.recording(recording))
        meetings.tick()
        guard case .processing = meetings.phase else { preconditionFailure("A finished countdown must stop the recording") }
        print("Meeting level checks passed.")
    }
}

/// Hands over the buffers the check asks for; captures nothing.
private final class SyntheticMicrophone: MeetingAudioSource, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (CapturedBuffer) -> Void)?
    private var next = HostClock.now

    func start(onEvent: @escaping @Sendable (String) -> Void, onProblem: @escaping @Sendable (MeetingCaptureProblem) -> Void,
               handler: @escaping @Sendable (CapturedBuffer) -> Void) throws {
        lock.withLock { self.handler = handler }
    }

    func stop() { lock.withLock { handler = nil } }

    /// One buffer at `level` dBFS, waiting until the session has it.
    func play(_ level: Float, into session: MeetingSession) async throws {
        let (handler, start) = lock.withLock {
            defer { next += 0.032 }
            return (self.handler, next)
        }
        handler?(CapturedBuffer(samples: [Float](repeating: pow(10, level / 20), count: 512), sampleRate: 16_000, hostSeconds: start))
        let deadline = ContinuousClock.now + .seconds(5)
        while abs(session.levels.microphone - level) > 0.1 {
            precondition(ContinuousClock.now < deadline, "The session never heard the synthetic mic")
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

private struct SilentEngine: PCMSpeechEngine {
    let identifier = "silent"
    let maximumWindowSamples = 16_000 * 30
    func prepare() async throws {}
    func unload() async {}
    func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult { .init(text: "") }
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult { .init(text: "") }
}
