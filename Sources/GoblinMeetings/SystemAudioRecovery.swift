#if os(macOS)
import AppKit
import CoreAudio
import Foundation

/// The system tap's decisions, kept apart from Core Audio so tests can drive them: which processes a call app's tap
/// hears, what a quiet tap means, and how a tap that won't build is retried and reported.
enum SystemAudioRecovery {
    /// The call app's audio processes as Core Audio lists them now, grouped the way the call was found (helpers under
    /// the app that launched them), apart from gob.lin itself. A browser starts and ends helpers as a call goes on, so
    /// a tap is never rebuilt on the process objects it was first given: those can be gone, and Core Audio then
    /// refuses the whole tap.
    static func callAppProcesses(bundleIDs: [String],
                                 excludingPID excluded: pid_t = ProcessInfo.processInfo.processIdentifier) -> [AudioProcess] {
        let running = hostBundleIDs(for: bundleIDs).flatMap { bundleID in
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map {
                AudioClientApp.Running(bundleID: bundleID, name: $0.localizedName, pid: $0.processIdentifier)
            }
        }
        let processes = AudioProcess.all().filter { $0.pid != excluded && $0.pid > 0 }
        return callAppProcesses(bundleIDs: bundleIDs, processes: processes, running: running,
                                parentPID: AudioClientApp.parentPID)
    }

    /// The apps whose running instances group the call app's processes: the call app and every call app gob.lin knows.
    /// A helper whose bundle ID two browsers share (Arc's and Dia's) goes to the one that launched it only when that
    /// one is listed; left out, another browser's helper would be counted as the call app's.
    static func hostBundleIDs(for bundleIDs: [String]) -> [String] {
        Array(Set(bundleIDs + CallApp.known.flatMap(\.bundleIDs))).sorted()
    }

    /// The processes among `processes` that belong to the call app named by `bundleIDs`, with `running` the app's own
    /// running instances. A helper another app shares a bundle ID with (Arc's and Dia's) counts only under the app
    /// that launched it.
    static func callAppProcesses(bundleIDs: [String], processes: [AudioProcess], running: [AudioClientApp.Running],
                                 parentPID: (pid_t) -> pid_t?) -> [AudioProcess] {
        let wanted = Set(bundleIDs)
        return AudioClientApp.group(processes, running: running, parentPID: parentPID)
            .filter { wanted.contains($0.bundleID) }
            .flatMap(\.processes)
            .sorted { $0.objectID < $1.objectID }
    }

    /// The sample rate at which the aggregate device's IO callback delivers tap frames. The aggregate runs at its own
    /// nominal rate (matching the output device that clocks it) and resamples the sub-tap into it; when a Bluetooth
    /// headset switches to a 24 kHz or 16 kHz call profile, `kAudioTapPropertyFormat` still reports 48 kHz.
    static func captureSampleRate(aggregate: Double?, output: Double?, tap: Double?) -> Double? {
        [aggregate, output, tap].compactMap { $0 }.first { $0.isFinite && $0 > 0 }
    }

    static func formatDescription(sampleRate: Double, tap: AudioStreamBasicDescription?) -> String {
        let channels = tap?.mChannelsPerFrame ?? 1
        let bits = tap?.mBitsPerChannel ?? 32
        if let tapRate = tap?.mSampleRate, tapRate.isFinite, tapRate > 0, Int(tapRate) != Int(sampleRate) {
            return "\(Int(sampleRate)) Hz (tap \(Int(tapRate)) Hz), \(channels) ch, \(bits) bit"
        }
        return "\(Int(sampleRate)) Hz, \(channels) ch, \(bits) bit"
    }

    /// What one look at a tap that's built finds.
    enum Verdict: Equatable {
        /// Audio arrives, or hasn't been missing long enough to matter.
        case fine
        /// The call app plays from a process the tap doesn't hear, one that started since it was built (a browser
        /// moving a call's sound to a new helper): rebuild on the processes as they are now. Not a stall.
        case newProcessPlaying
        /// Nothing arrives, and none of the call app's processes is playing: a lobby, a wait to be let in, a hold.
        /// A tap delivers nothing then, and rebuilding it can't bring back sound that isn't there, while a rebuild
        /// that fails leaves nothing at all. Keep the tap and wait.
        case appSilent
        /// Nothing arrives though the call app is playing, or (tapping the whole system) there's no telling: rebuild,
        /// and count it towards telling the controller the call's sound is lost.
        case stalled
    }

    /// Judges a built tap. `quiet` is how long since audio last arrived (or the tap was built); `tapped` the process
    /// objects the tap hears; `current` the call app's processes now, or nil when the tap hears the whole system.
    static func verdict(quiet: TimeInterval, lost: Bool, tapped: Set<AudioObjectID>, current: [AudioProcess]?,
                        stallTimeout: TimeInterval = SystemAudioTap.stallTimeout,
                        lostTimeout: TimeInterval = SystemAudioTap.slowRebuildInterval) -> Verdict {
        if let current, current.contains(where: { $0.isRunningOutput && !tapped.contains($0.objectID) }) {
            return .newProcessPlaying
        }
        guard quiet >= (lost ? lostTimeout : stallTimeout) else { return .fine }
        guard let current else { return .stalled }
        return current.contains(where: \.isRunningOutput) ? .stalled : .appSilent
    }

    /// One failure to build the tap, and what follows from it.
    struct Failure: Equatable {
        /// What events.log hears, if anything; most failures are kept quiet.
        var message: String?
        /// The controller should be told the call's sound is lost.
        var announcesLoss: Bool
        /// When to try again.
        var retryIn: TimeInterval
    }

    /// A run of failed builds, from the first until a build works, for as long as the recording lasts. Quick attempts
    /// back off from half a second; once they're spent the tap is tried every `slowRetry` seconds, and events.log hears
    /// the first of those, a reminder at doubling intervals up to `longestReport`, and when it works again.
    struct Outage: Equatable {
        var quickAttempts = SystemAudioTap.rebuildAttempts
        var slowRetry = SystemAudioTap.slowRebuildInterval
        var firstReport: TimeInterval = 60
        var longestReport: TimeInterval = 600

        /// When the first build of this run failed, in host seconds; nil while the tap builds.
        private(set) var since: Double?
        private var announced = false
        private var nextReport = 0.0
        private var reportInterval = 0.0

        /// Build attempt `attempt` (from 1, counted again from a new output device or stall) failed at `now`.
        mutating func failed(attempt: Int, at now: Double, error: String) -> Failure {
            if since == nil { since = now }
            let retryIn = attempt < quickAttempts ? 0.5 * pow(2, Double(attempt - 1)) : slowRetry
            guard attempt >= quickAttempts else { return Failure(message: nil, announcesLoss: false, retryIn: retryIn) }
            if !announced {
                announced = true
                reportInterval = firstReport
                nextReport = now + reportInterval
                return Failure(message: "tap rebuild failed: \(error); trying every \(Int(slowRetry)) s",
                               announcesLoss: true, retryIn: retryIn)
            }
            guard now >= nextReport, let since else { return Failure(message: nil, announcesLoss: false, retryIn: retryIn) }
            reportInterval = min(reportInterval * 2, longestReport)
            nextReport = now + reportInterval
            return Failure(message: "tap still failing after \(Int(now - since)) s: \(error); trying every \(Int(slowRetry)) s",
                           announcesLoss: false, retryIn: retryIn)
        }

        /// A build worked at `now`: what to log if it ends a run of failures.
        mutating func built(at now: Double) -> String? {
            guard let since else { return nil }
            self = Outage(quickAttempts: quickAttempts, slowRetry: slowRetry, firstReport: firstReport,
                          longestReport: longestReport)
            return "system tap recovered after \(Int((now - since).rounded())) s"
        }
    }
}
#endif
