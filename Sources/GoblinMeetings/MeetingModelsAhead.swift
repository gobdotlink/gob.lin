import FluidAudio
import Foundation
import GoblinEngines
import Network

/// Gets the models a first call would wait for while nobody waits: once someone turned Record meetings on and saw how much
/// that downloads, where dictation's model can't serve a meeting and the meeting's own isn't here. The speech model comes first, with what macOS compiles of it,
/// then the models that tell voices apart and take out the call's echo. One after another, and nothing stays loaded.
///
/// These are the downloads a call makes, so one that needs them joins what's under way or goes on from there. Nobody waits
/// for them yet, so they stop on a metered network, while someone dictates and during a call; a failure is only thrown, to
/// be tried again at the next launch or by the call itself.
public struct MeetingModelsAhead: Sendable {
    public struct Progress: Sendable, Equatable {
        /// 0...1 of `bytes`, which leaves out what was here when the run began, part of a download too.
        public var fraction: Double
        public let bytes: Int64
        public init(fraction: Double, bytes: Int64) {
            self.fraction = fraction
            self.bytes = bytes
        }
    }

    struct Step: Sendable {
        var bytes: Int64 = 0
        /// How many of them are here already, from a download that was stopped.
        var bytesHere: @Sendable () -> Int64 = { 0 }
        var isDone: @Sendable () -> Bool
        /// Asked before it runs and, if it can stop, while it does.
        var mayRun: @Sendable () async -> Bool
        var canStop = true
        /// Its progress is nil once nothing downloads any more.
        var run: @Sendable (_ progress: @escaping @Sendable (Double?) -> Void) async throws -> Void
    }

    /// Kept from the yes until everything is here: a quit between two steps goes on from there. Without a yes there's
    /// nothing here, and nothing begins.
    private enum Stage: String { case agreed, speech, voices }
    static let stageKey = "meetings.modelsAhead"
    /// Kept free on the disk beside a download.
    static let spareBytes: Int64 = 2_000_000_000

    private let steps: [Step]
    private let freeSpace: @Sendable () -> Int64?
    private let looks: Duration, waits: Duration
    private let finished: @Sendable () -> Void

    /// Only to look at what's here; the installer below gets it.
    private static let speechFiles = PinnedModelFiles(manifestID: SpeechModelCatalog.parakeet.id,
                                                      directory: SpeechRuntimeFactory.directory(for: SpeechModelCatalog.parakeet))
    private static let speakerPresets = [LiveSpeakers.preset, MeetingPostProcessOptions.defaultPreset]
    private static let voiceFiles = speakerPresets.map(MeetingSpeakerModel.files(preset:)) + [MeetingEchoModel.files]
    /// What isn't here yet of all of it.
    public static var missingBytes: Int64 { ([speechFiles] + voiceFiles).reduce(0) { $0 + $1.downloadBytes - $1.reusableBytes } }

    /// Whether there's anything to get, for a dictation model that can't serve meetings.
    public static func isNeeded(defaults: UserDefaults) -> Bool { isNeeded(defaults: defaults) { speechFiles.isDownloaded } }
    static func isNeeded(defaults: UserDefaults, speechIsHere: () -> Bool) -> Bool { isAgreed(defaults: defaults) || !speechIsHere() }

    /// Someone turned Record meetings on with the size in view, which is what lets this begin.
    public static func agree(defaults: UserDefaults) {
        if !isAgreed(defaults: defaults) { defaults.set(Stage.agreed.rawValue, forKey: stageKey) }
    }
    public static func isAgreed(defaults: UserDefaults) -> Bool { defaults.string(forKey: stageKey) != nil }

    public init(defaults: UserDefaults, isDictating: @escaping @Sendable () async -> Bool, isOnCall: @escaping @Sendable () async -> Bool) {
        let network = UnmeteredNetwork()
        self.init(defaults: defaults, speech: SpeechRuntimeFactory.make(SpeechModelCatalog.parakeet),
                  speechIsHere: { Self.speechFiles.isDownloaded }, speechBytesHere: { Self.speechFiles.reusableBytes },
                  installer: .shared, voices: zip(Self.voiceFiles, Self.speakerPresets + [nil]).map { files, preset in
                      Step(bytes: files.downloadBytes, bytesHere: { files.reusableBytes }, isDone: { files.isDownloaded }, mayRun: { true }) { progress in
                          _ = try await withTaskCancellationHandler {
                              try await files.ensureAvailable { if $0.phase == .downloading, let fraction = $0.fractionCompleted { progress(fraction) } }
                          } onCancel: { Task { await files.leave() } }
                          // Loaded once and let go, so macOS has compiled it too: a call's captions wait behind that.
                          guard let preset else { return }
                          progress(nil)
                          try Task.checkCancellation()
                          _ = try await Nemotron3Models.load(config: MeetingSpeakerModel.config(preset: preset), directory: files.directory,
                                                             computeUnits: MeetingSpeakerModel.computeUnits)
                      }
                  },
                  hasNetwork: { network.isThere }, isDictating: isDictating, isOnCall: isOnCall)
    }

    init(defaults: UserDefaults, speech: SpeechModelRuntime, speechIsHere: @escaping @Sendable () -> Bool,
         speechBytesHere: @escaping @Sendable () -> Int64, installer: MeetingModelInstaller, voices: [Step],
         hasNetwork: @escaping @Sendable () -> Bool, isDictating: @escaping @Sendable () async -> Bool,
         isOnCall: @escaping @Sendable () async -> Bool, freeSpace: @escaping @Sendable () -> Int64? = Self.freeSpace,
         looks: Duration = .milliseconds(500), waits: Duration = .seconds(5)) {
        // UserDefaults is thread-safe; it just isn't marked Sendable.
        nonisolated(unsafe) let defaults = defaults
        let isQuiet: @Sendable () async -> Bool = { if await isDictating() { false } else { await !isOnCall() } }
        let mayDownload: @Sendable () async -> Bool = { if hasNetwork() { await isQuiet() } else { false } }
        steps = [Step(bytes: SpeechModelCatalog.parakeet.downloadBytes, bytesHere: speechBytesHere, isDone: speechIsHere,
                      mayRun: mayDownload) { progress in
            defaults.set(Stage.speech.rawValue, forKey: Self.stageKey)
            try await installer.install(speech.store, onDownload: progress)
        // Loading it is what has macOS compile it, which nothing can stop halfway.
        }, Step(isDone: { defaults.string(forKey: Self.stageKey) != Stage.speech.rawValue },
                mayRun: isQuiet, canStop: false) { _ in
            // As a call does: it checks the files, and gets the speech detector if a stop came just before that.
            try await installer.install(speech.store) { _ in }
            try await speech.engine.prepare()
            await speech.engine.unload()
            defaults.set(Stage.voices.rawValue, forKey: Self.stageKey)
        }] + voices.map { step in
            var step = step
            step.mayRun = mayDownload
            return step
        }
        finished = { defaults.removeObject(forKey: Self.stageKey) }
        self.freeSpace = freeSpace
        self.looks = looks
        self.waits = waits
    }

    /// `onDownload` hears how far it is while something downloads, and nil whenever nothing does.
    public func run(onDownload: @escaping @Sendable (Progress?) -> Void) async throws {
        defer { onDownload(nil) }
        // gob.lin has only just started, or the switch was only just turned on: that comes first.
        try await Task.sleep(for: waits)
        let here = steps.map { $0.isDone() ? $0.bytes : $0.bytesHere() }
        let total = zip(steps, here).reduce(0) { $0 + $1.0.bytes - $1.1 }
        var before = 0.0
        for (step, here) in zip(steps, here) {
            let start = before
            while !step.isDone() {
                // Looks again whether it's done after each wait: a call may have got it meanwhile.
                guard await step.mayRun() else {
                    try await Task.sleep(for: waits)
                    continue
                }
                try Task.checkCancellation()
                if step.bytes > 0, let free = freeSpace(), free < step.bytes - step.bytesHere() + Self.spareBytes { throw CocoaError(.fileWriteOutOfSpace) }
                let wasStopped = try await !finishes(step, progress: {
                    onDownload($0.map { Progress(fraction: (start + max(0, $0 * Double(step.bytes) - Double(here))) / Double(max(total, 1)), bytes: total) })
                })
                onDownload(nil)
                if !wasStopped { break }
            }
            before += Double(step.bytes - here)
        }
        finished()
    }

    /// Runs the step, and stops it once it may no longer run. False if it was stopped.
    private func finishes(_ step: Step, progress: @escaping @Sendable (Double?) -> Void) async throws -> Bool {
        guard step.canStop else {
            try await step.run(progress)
            return true
        }
        return try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                try await step.run(progress)
                return true
            }
            group.addTask {
                repeat { try await Task.sleep(for: looks) } while await step.mayRun()
                return false
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// What macOS could still delete to make room doesn't count.
    private static let freeSpace: @Sendable () -> Int64? = {
        (try? URL.homeDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).map(Int64.init)
    }
}

/// A network to use unasked: not a phone's connection, and not in Low Data Mode.
private final class UnmeteredNetwork: Sendable {
    private let monitor = NWPathMonitor()
    init() { monitor.start(queue: .global(qos: .utility)) }
    deinit { monitor.cancel() }
    var isThere: Bool {
        let path = monitor.currentPath
        return path.status == .satisfied && !path.isExpensive && !path.isConstrained
    }
}
