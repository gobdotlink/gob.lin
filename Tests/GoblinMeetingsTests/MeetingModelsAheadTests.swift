import Foundation
@testable import GoblinEngines
@testable import GoblinMeetings
import Synchronization
import Testing

/// What a test switches, and what happened.
private final class Mac: @unchecked Sendable {
    struct State {
        var speechHere = false, network = true, dictating = false, onCall = false
        var free: Int64? = 500_000_000_000, speechBytesHere: Int64 = 0
        /// Voice models that are here, whoever got them.
        var voicesHere: Set<String> = []
        var askedAboutCall = false
        /// What each speech download does; the last goes on for any after it.
        var downloads: [Download] = [.arrives]
        var events: [String] = []
    }
    enum Download { case arrives, arrivesAsACallBegins, hangs, fails }
    let state = Mutex(State())
    private let suite = "models-ahead-\(UUID().uuidString)"
    let defaults: UserDefaults
    let installer = MeetingModelInstaller()

    init() { defaults = UserDefaults(suiteName: suite)! }
    deinit { defaults.removePersistentDomain(forName: suite) }

    func set(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }
    func note(_ event: String) { set { $0.events.append(event) } }
    var events: [String] { state.withLock { $0.events } }
    /// Waits for `events` to be these, then a moment more in which nothing else may happen.
    func expect(_ expected: [String], _ location: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<500 where events != expected { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(60))
        #expect(events == expected, sourceLocation: location)
    }

    func ahead() -> MeetingModelsAhead {
        let speech = SpeechModelRuntime(engine: Engine(mac: self), store: Store(mac: self))
        let voices = ["live", "after", "echo"].map { name in
            MeetingModelsAhead.Step(bytes: 100_000_000, isDone: { self.state.withLock { $0.voicesHere.contains(name) } }, mayRun: { true }) { progress in
                self.note(name)
                progress(1)
                self.set { $0.voicesHere.insert(name) }
            }
        }
        return MeetingModelsAhead(defaults: defaults, speech: speech, speechIsHere: { self.state.withLock { $0.speechHere } },
                                  speechBytesHere: { self.state.withLock { $0.speechBytesHere } }, installer: installer,
                                  voices: voices, hasNetwork: { self.state.withLock { $0.network } }, isDictating: { self.state.withLock { $0.dictating } },
                                  isOnCall: { self.state.withLock { $0.askedAboutCall = true; return $0.onCall } }, freeSpace: { self.state.withLock { $0.free } },
                                  looks: .milliseconds(5), waits: .milliseconds(5))
    }

    var isNeeded: Bool { MeetingModelsAhead.isNeeded(defaults: defaults) { state.withLock { $0.speechHere } } }

    struct Store: SpeechModelAcquiring {
        let mac: Mac
        let directory = FileManager.default.temporaryDirectory
        func ensureAvailable(progress: @escaping @Sendable (SpeechModelPreparationProgress) -> Void) async throws -> SpeechModelCacheUse {
            let next: Download? = mac.state.withLock { state in
                if state.speechHere { return nil }
                state.events.append("speech")
                return state.downloads.count > 1 ? state.downloads.removeFirst() : state.downloads[0]
            }
            guard let next else { return .cached }
            progress(.init(phase: .downloading, fractionCompleted: 0.4))
            switch next {
            case .arrives: mac.set { $0.speechHere = true }
            case .arrivesAsACallBegins: mac.set { $0.speechHere = true; $0.onCall = true }
            case .fails: throw URLError(.networkConnectionLost)
            case .hangs:
                do { try await Task.sleep(for: .seconds(60)) } catch {
                    mac.note("speech stopped")
                    throw error
                }
            }
            return .installed
        }
        func removeCachedModel() async throws {}
    }

    struct Engine: PCMSpeechEngine {
        let mac: Mac
        let identifier = "fake", maximumWindowSamples = 240_000
        func prepare() async throws { mac.note("compile") }
        func unload() async { mac.note("unload") }
        func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult { throw SpeechRuntimeError.modelNotInstalled }
        func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult { throw SpeechRuntimeError.modelNotInstalled }
    }
}

private let everything = ["speech", "compile", "unload", "live", "after", "echo"]

@Test(.timeLimit(.minutes(1))) func aFirstCallsModelsComeSpeechFirstAndTheSpeechEngineIsUnloaded() async throws {
    let mac = Mac(), shown = Mutex<[MeetingModelsAhead.Progress?]>([])
    #expect(mac.isNeeded)
    try await mac.ahead().run { progress in shown.withLock { $0.append(progress) } }
    #expect(mac.events == everything)
    #expect(!mac.isNeeded)
    let fractions = shown.withLock { $0 }.compactMap { $0?.fraction }
    #expect(fractions == fractions.sorted() && fractions.last == 1)
    #expect(shown.withLock { $0.last } == .some(nil))
    // Nor does anything show between two of the four downloads, where a model compiles or the next one waits.
    #expect(shown.withLock { $0 }.split(separator: nil).count == 4)
    // With the speech model here and the others still to come, the size says only those.
    mac.set { $0.voicesHere = [] }
    let rest = Mutex<Set<Int64>>([])
    mac.defaults.set("speech", forKey: MeetingModelsAhead.stageKey)
    try await mac.ahead().run { if let bytes = $0?.bytes { _ = rest.withLock { $0.insert(bytes) } } }
    #expect(rest.withLock { $0 } == [300_000_000])
}

@Test(.timeLimit(.minutes(1))) func aResumedDownloadCountsOnlyWhatIsLeft() async throws {
    let mac = Mac(), shown = Mutex<[MeetingModelsAhead.Progress]>([])
    // The first progress says 40%, all of it from before.
    let speech = SpeechModelCatalog.parakeet.downloadBytes, here = speech * 2 / 5
    mac.set { $0.speechBytesHere = here }
    try await mac.ahead().run { if let progress = $0 { shown.withLock { $0.append(progress) } } }
    let all = shown.withLock { $0 }, left = speech - here
    #expect(all.allSatisfy { $0.bytes == left + 300_000_000 })
    #expect(all.first!.fraction < 0.001 && all.last!.fraction == 1)
    #expect(abs(all[1].fraction - Double(left + 100_000_000) / Double(left + 300_000_000)) < 0.001)
}

@Test(.timeLimit(.minutes(1))) func itsYesLastsUntilEverythingIsHere() async throws {
    let mac = Mac(), agreed = { MeetingModelsAhead.isAgreed(defaults: mac.defaults) }
    // Missing models aren't a yes.
    #expect(mac.isNeeded && !agreed())
    MeetingModelsAhead.agree(defaults: mac.defaults)
    #expect(agreed())
    mac.set { $0.downloads = [.fails, .arrivesAsACallBegins] }
    await #expect(throws: URLError.self) { try await mac.ahead().run { _ in } }
    #expect(agreed())
    let second = Task { try await mac.ahead().run { _ in } }
    try await mac.expect(["speech", "speech"])
    second.cancel()
    await #expect(throws: CancellationError.self) { try await second.value }
    // Turning it on again doesn't forget how far it was.
    MeetingModelsAhead.agree(defaults: mac.defaults)
    mac.set { $0.onCall = false }
    try await mac.ahead().run { _ in }
    #expect(mac.events == ["speech"] + everything)
    #expect(!agreed() && !mac.isNeeded)
}

@Test func aModelThatIsHereAlreadyIsLeftAlone() {
    let mac = Mac()
    mac.set { $0.speechHere = true }
    #expect(!mac.isNeeded)
}

@Test(.timeLimit(.minutes(1))) func aQuitBeforeMacOSCompiledTheModelGoesOnFromThere() async throws {
    let mac = Mac()
    mac.set { $0.downloads = [.arrivesAsACallBegins] }
    let first = Task { try await mac.ahead().run { _ in } }
    // Compiling and the rest wait for the call's end.
    try await mac.expect(["speech"])
    first.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }
    #expect(mac.isNeeded)
    mac.set { $0.onCall = false }
    try await mac.ahead().run { _ in }
    #expect(mac.events == everything)
}

@Test(.timeLimit(.minutes(1))) func aCallJoinsTheDownloadUnderWayAndKeepsItWhenMeetingsStops() async throws {
    let mac = Mac(), (heard, hear) = AsyncStream<Double>.makeStream()
    mac.set { $0.downloads = [.hangs] }
    let ahead = Task { try await mac.ahead().run { _ in } }
    try await mac.expect(["speech"])
    let call = Task { try await mac.installer.install(Mac.Store(mac: mac)) { if let fraction = $0 { hear.yield(fraction) } } }
    // It hears at once how far the download already is.
    #expect(await heard.first { _ in true } == 0.4)
    ahead.cancel()
    await #expect(throws: CancellationError.self) { try await ahead.value }
    try await mac.expect(["speech"])
    call.cancel()
    try await mac.expect(["speech", "speech stopped"])
}

@Test(.timeLimit(.minutes(1))) func cancellingARunStopsItsDownloadAndALaterRunGoesOn() async throws {
    let mac = Mac()
    mac.set { $0.downloads = [.hangs, .arrives] }
    let ahead = Task { try await mac.ahead().run { _ in } }
    try await mac.expect(["speech"])
    ahead.cancel()
    await #expect(throws: CancellationError.self) { try await ahead.value }
    try await mac.expect(["speech", "speech stopped"])
    try await mac.ahead().run { _ in }
    #expect(mac.events == ["speech", "speech stopped"] + everything)
}

@Test(.timeLimit(.minutes(1))) func aFailedDownloadIsNotTriedAgainByItself() async throws {
    let mac = Mac()
    mac.set { $0.downloads = [.fails] }
    await #expect(throws: URLError.self) { try await mac.ahead().run { _ in } }
    try await mac.expect(["speech"])
    #expect(mac.isNeeded)
}

@Test(.timeLimit(.minutes(1))) func aFullDiskIsLeftAlone() async throws {
    let mac = Mac()
    mac.set { $0.free = 2_100_000_000 }
    await #expect(throws: CocoaError.self) { try await mac.ahead().run { _ in } }
    #expect(mac.events == [])
    // What a stopped download left needs no more room.
    mac.set { $0.speechBytesHere = 400_000_000 }
    try await mac.ahead().run { _ in }
    #expect(mac.events == everything)
}

@Test(.timeLimit(.minutes(1))) func aModelACallGotMeanwhileIsNotLoadedAgain() async throws {
    let mac = Mac()
    mac.defaults.set("voices", forKey: MeetingModelsAhead.stageKey)
    mac.set { $0.speechHere = true; $0.onCall = true }
    let ahead = Task { try await mac.ahead().run { _ in } }
    while !mac.state.withLock({ $0.askedAboutCall }) { try await Task.sleep(for: .milliseconds(5)) }
    // Nor does a disk without room for it matter.
    mac.set { $0.voicesHere = ["live", "after", "echo"]; $0.free = 0; $0.onCall = false }
    try await ahead.value
    #expect(mac.events == [])
}

@Test(.timeLimit(.minutes(1))) func aMeteredNetworkIsWaitedOut() async throws {
    let mac = Mac()
    mac.set { $0.network = false; $0.downloads = [.hangs, .arrives] }
    let ahead = Task { try await mac.ahead().run { _ in } }
    try await mac.expect([])
    mac.set { $0.network = true }
    try await mac.expect(["speech"])
    // Moving to a phone's connection midway stops it, and it goes on once that's over.
    mac.set { $0.network = false }
    try await mac.expect(["speech", "speech stopped"])
    mac.set { $0.network = true }
    try await ahead.value
    #expect(mac.events == ["speech", "speech stopped"] + everything)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true]) func dictationAndCallsComeFirst(call: Bool) async throws {
    let mac = Mac()
    func busy(_ on: Bool) { mac.set { if call { $0.onCall = on } else { $0.dictating = on } } }
    busy(true)
    mac.set { $0.downloads = [.hangs, .arrives] }
    let ahead = Task { try await mac.ahead().run { _ in } }
    try await mac.expect([])
    busy(false)
    try await mac.expect(["speech"])
    busy(true)
    try await mac.expect(["speech", "speech stopped"])
    busy(false)
    try await ahead.value
    #expect(mac.events == ["speech", "speech stopped"] + everything)
}

@Test(.timeLimit(.minutes(1))) func theCompileWaitsForADictationToEnd() async throws {
    let mac = Mac()
    mac.defaults.set("speech", forKey: MeetingModelsAhead.stageKey)
    mac.set { $0.speechHere = true; $0.dictating = true; $0.network = false }
    let ahead = Task { try await mac.ahead().run { _ in } }
    try await mac.expect([])
    mac.set { $0.dictating = false }
    // It needs no network.
    try await mac.expect(["compile", "unload"])
    mac.set { $0.network = true }
    try await ahead.value
    #expect(mac.events == Array(everything.dropFirst()))
}
