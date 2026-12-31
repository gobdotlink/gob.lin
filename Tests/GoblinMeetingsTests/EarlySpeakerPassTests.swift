import Foundation
import GoblinEngines
import Synchronization
import Testing
@testable import GoblinMeetings

/// Stands in for the speaker model: hears speaker 0 in every 10 ms louder than 0.5, and counts the samples it's given.
private final class CountingModel: Sendable {
    let loads = Mutex(0)
    let given = Mutex<[Int]>([])
    let breaks = Mutex(false)

    func pass() -> SpeakerPass {
        loads.withLock { $0 += 1 }
        return SpeakerPass { [self] samples in
            guard let samples else { return [] }
            if breaks.withLock({ $0 }) { throw Broken() }
            given.withLock { $0.append(samples.count) }
            let frames = samples.count / 160
            var probabilities = [Float](repeating: 0, count: frames * 8)
            for frame in 0..<frames where samples[frame * 160] > 0.5 { probabilities[frame * 8] = 1 }
            return probabilities
        }
    }
}

private struct Broken: Error {}

private let piece = EarlySpeakerPass.piece

/// Talk and silence in turn, a second and a half each, differently for each `seed`.
private func track(_ samples: Int, seed: Int = 0) -> [Float] {
    (0..<samples).map { ($0 / 24_000 + seed) % 2 == 0 ? 0.8 : 0.1 }
}

private func early(_ model: CountingModel, gate: SpeechPriorityGate = SpeechPriorityGate(),
                   preset: String = MeetingPostProcessOptions.defaultPreset) -> EarlySpeakerPass {
    EarlySpeakerPass(gate: gate, preset: preset) { model.pass() }
}

/// What today's pass answers, on a model of its own, and how many tracks it was asked for.
private func whole(_ asked: Counter) -> MeetingDiarizer {
    { samples, _ in
        asked.increment()
        return DiarizationResult(spans: try await CountingModel().pass().finish(samples))
    }
}

/// Until the model has heard this much of `track`, for ten seconds at most.
private func hears(_ samples: Int, of track: MeetingTrack = .system, _ early: EarlySpeakerPass) async throws {
    for _ in 0..<2_000 where early.heard[track] != samples { try await Task.sleep(for: .milliseconds(5)) }
    #expect(early.heard[track] == samples)
}

private func expectSame(_ early: EarlySpeakerPass, _ samples: [Float], fromTheStart: Int) async throws {
    let asked = Counter()
    let spans = try await early.continuing(whole(asked))(samples, { _ in }).spans
    #expect(try await spans == CountingModel().pass().finish(samples))
    #expect(!spans.isEmpty)
    #expect(asked.value == fromTheStart)
}

@Test func aCallsVoicesCarryOnFromWhatWasHeardDuringIt() async throws {
    let model = CountingModel(), early = early(model)
    let system = track(piece * 2 + 50_000), microphone = track(piece + 7_000, seed: 1)
    for start in stride(from: 0, to: system.count, by: 1_600) {
        early.append(Array(system[start..<min(start + 1_600, system.count)]), to: .system)
        if start < microphone.count { early.append(Array(microphone[start..<min(start + 1_600, microphone.count)]), to: .microphone) }
    }
    try await hears(piece * 2, early)
    try await hears(piece, of: .microphone, early)
    model.given.withLock { $0 = [] }

    try await expectSame(early, microphone, fromTheStart: 0)
    try await expectSame(early, system, fromTheStart: 0)
    // Only the ends were left, and each track had a model of its own.
    #expect(model.given.withLock { $0 } == [7_000, 50_000])
    #expect(model.loads.withLock { $0 } == 2)
    // What was heard is used once: asked again, it's heard from the start.
    try await expectSame(early, system, fromTheStart: 1)
}

@Test func aTrackThatDiffersInOneSampleIsHeardFromItsStart() async throws {
    let early = early(CountingModel())
    let system = track(piece + 1_000), microphone = track(piece + 1_000, seed: 1)
    early.append(system, to: .system)
    early.append(microphone, to: .microphone)
    try await hears(piece, early)
    try await hears(piece, of: .microphone, early)

    var other = system
    other[piece - 1] = other[piece - 1].nextUp
    try await expectSame(early, other, fromTheStart: 1)
    // One that ends sooner than what was heard, too.
    try await expectSame(early, Array(system[..<(piece - 160)]), fromTheStart: 1)
    // The other track still carries on.
    try await expectSame(early, microphone, fromTheStart: 0)
}

@Test func nothingIsHeardDuringADictationAndItIsCaughtUpAfter() async throws {
    let gate = SpeechPriorityGate(), model = CountingModel(), early = early(model, gate: gate)
    let system = track(piece * 3)
    let take = gate.beginForeground()
    early.append(system, to: .system)
    try await Task.sleep(for: .milliseconds(50))
    #expect(model.loads.withLock { $0 } == 0)
    gate.endForeground(take)
    try await hears(piece * 3, early)
}

/// The microphone's model was ready but had heard nothing by Stop, which is how any track begins.
@Test func aPassThatHeardNothingIsntTakenForOneThatDid() async throws {
    let gate = SpeechPriorityGate(), model = CountingModel()
    let early = EarlySpeakerPass(gate: gate, preset: MeetingPostProcessOptions.defaultPreset) {
        if model.loads.withLock({ $0 }) == 1 { gate.beginForeground() }
        return model.pass()
    }
    let system = track(piece + 1_000)
    early.append(system, to: .system)
    try await hears(piece, early)
    early.append(track(piece, seed: 1), to: .microphone)
    try await hears(0, of: .microphone, early)
    model.given.withLock { $0 = [] }
    try await expectSame(early, system, fromTheStart: 0)
    #expect(model.given.withLock { $0 } == [1_000])
}

/// Stop doesn't wait for a dictation: what the model hadn't heard by then is heard after it.
@Test func stoppingDuringADictationLeavesTheRestForLater() async throws {
    let gate = SpeechPriorityGate(), early = early(CountingModel(), gate: gate)
    let system = track(piece * 2)
    early.append(Array(system[..<piece]), to: .system)
    try await hears(piece, early)
    gate.beginForeground()
    early.append(Array(system[piece...]), to: .system)
    early.stop()
    try await expectSame(early, system, fromTheStart: 0)
}

@Test func fallingFiveMinutesBehindKeepsNoMoreSoundAndStillCounts() async throws {
    let gate = SpeechPriorityGate(), model = CountingModel(), early = early(model, gate: gate)
    let system = track(piece + EarlySpeakerPass.mostWaiting + 3_200)
    early.append(Array(system[..<piece]), to: .system)
    try await hears(piece, early)
    let take = gate.beginForeground()
    early.append(Array(system[piece..<(system.count - 1_600)]), to: .system)
    early.append(Array(system[(system.count - 1_600)...]), to: .system)
    gate.endForeground(take)
    // At most the piece whose turn had come is heard.
    try await expectSame(early, system, fromTheStart: 0)
}

@Test func aModelThatFailsDuringTheCallLeavesTodaysPass() async throws {
    let model = CountingModel(), early = early(model)
    let system = track(piece * 2)
    early.append(Array(system[..<piece]), to: .system)
    try await hears(piece, early)
    model.breaks.withLock { $0 = true }
    early.append(Array(system[piece...]), to: .system)
    for _ in 0..<2_000 where !early.heard.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    try await expectSame(early, system, fromTheStart: 1)
}

@Test func aModelThatFailsAfterStopStartsAgain() async throws {
    let model = CountingModel(), early = early(model)
    let system = track(piece + 1_000)
    early.append(system, to: .system)
    try await hears(piece, early)
    model.breaks.withLock { $0 = true }
    try await expectSame(early, system, fromTheStart: 1)
}

@Test func whatWasHeardGoesWithTheCall() async throws {
    weak var left: EarlySpeakerPass?
    do {
        let early = early(CountingModel())
        left = early
        early.append(track(piece * 2), to: .system)
        early.stop()
    }
    for _ in 0..<2_000 where left != nil { try await Task.sleep(for: .milliseconds(5)) }
    #expect(left == nil)
}

/// A capture the test plays into a recording.
private final class PlayedSource: MeetingAudioSource, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (CapturedBuffer) -> Void)?

    func start(onEvent: @escaping @Sendable (String) -> Void, onProblem: @escaping @Sendable (MeetingCaptureProblem) -> Void,
               handler: @escaping @Sendable (CapturedBuffer) -> Void) throws {
        lock.withLock { self.handler = handler }
    }

    func stop() { lock.withLock { handler = nil } }
    func deliver(_ buffer: CapturedBuffer) { lock.withLock { handler }?(buffer) }
}

/// The whole path, in the room and on a call: what the model hears while recording is how the file processing reads
/// begins, to the bit, so processing hears only the end; a run with another preset takes nothing from it.
@Test(arguments: [true, false]) func aRecordingIsHeardAsItsFileKeepsIt(inPerson: Bool) async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = CountingModel(), early = early(model)
    let microphone = PlayedSource(), system = PlayedSource()
    // Handed over from an offer, so no real device is opened.
    let offer = OfferBuffer(microphone: microphone, system: inPerson ? nil : system, probe: nil, engine: nil)
    offer.start()
    await offer.whenStarted()
    let session = try MeetingSession(title: "Recording", source: "Test",
                                     target: inPerson ? .none : .app(bundleIDs: ["us.zoom.xos"], processes: []),
                                     engine: ScriptedEngine(), root: root, speakerPass: early, onSegment: { _ in }, onEvent: { _ in })
    try await session.start(handingOver: offer)
    let base = HostClock.now
    for second in 0..<30 {
        // Values a 16-bit file can't hold exactly.
        let samples = (0..<16_000).map { Float(second % 3 == 0 ? 0.7 : 0.2) + Float($0 % 1_000) * 1.7e-5 }
        // Three seconds are missing after the tenth, as when the device changes.
        let host = base + Double(second < 10 ? second : second + 3)
        for source in [microphone, system] {
            source.deliver(CapturedBuffer(samples: samples, sampleRate: MeetingAudio.sampleRate, hostSeconds: host))
        }
    }
    try await hears(piece, of: inPerson ? .microphone : .system, early)
    _ = await session.stop()
    #expect(early.heard.count == 1)

    let asked = Counter()
    var options = Fixtures.options(spans: [])
    options.diarizer = whole(asked)
    let store = MeetingStore(root: root, options: options)
    let id = session.directory.lastPathComponent
    try await store.process(id, speakerPass: EarlySpeakerPass(gate: SpeechPriorityGate(), preset: "fast32") { throw Broken() })
    #expect(asked.value == 1)
    let spans = try Data(contentsOf: session.directory.appendingPathComponent(MeetingStorage.diarizationFile))
    try await store.process(id, speakerPass: session.speakerPass)
    #expect(asked.value == 1)
    #expect(try Data(contentsOf: session.directory.appendingPathComponent(MeetingStorage.diarizationFile)) == spans)
}
