import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

public enum MeetingCaptureError: Error, LocalizedError {
    case coreAudio(String, OSStatus)
    case noOutputDevice
    case noCallAppAudio
    case microphone(String)

    public var errorDescription: String? {
        switch self {
        case .coreAudio(let step, let status): "Core Audio failed to \(step) (\(status))."
        case .noOutputDevice: "There is no audio output device to tap."
        case .noCallAppAudio: "The call app has no audio processes to tap."
        case .microphone(let detail): "The microphone could not start: \(detail)"
        }
    }
}

/// What the system-audio track hears.
public enum SystemAudioTarget: Sendable, Hashable, CustomStringConvertible {
    /// Every process except this one.
    case everything
    /// One app and its helpers, followed across restarts by bundle ID.
    case app(bundleIDs: [String], processes: [AudioObjectID])
    /// No system audio: an in-person conversation recorded from the microphone alone.
    case none

    public var description: String {
        switch self {
        case .none: "microphone only"
        case .everything: "all system audio"
        case .app(let bundleIDs, let processes): "app \(bundleIDs.joined(separator: ",")) (\(processes.count) processes)"
        }
    }
}

/// Mono float samples from one capture callback, stamped with the host clock.
public struct CapturedBuffer: Sendable {
    public let samples: [Float]
    public let sampleRate: Double
    public let hostSeconds: Double
    /// The first buffer after the capture reopened: the time before it passed with nothing recorded, however short,
    /// so the track fills it rather than treating it as clock jitter.
    public var resumes = false
}

public enum HostClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    public static func seconds(_ hostTime: UInt64) -> Double {
        Double(hostTime) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }

    public static var now: Double { seconds(mach_absolute_time()) }
}

/// A Core Audio process tap in a private aggregate device. Requires `NSAudioCaptureUsageDescription`;
/// without it macOS delivers silence rather than an error.
public final class SystemAudioTap: @unchecked Sendable {
    /// Quick rebuild attempts after the output device changes, half a second apart and doubling.
    static let rebuildAttempts = 5
    /// Once those fail, how often the tap is tried again while the recording lasts.
    static let slowRebuildInterval: TimeInterval = 10
    /// A running tap calls back every few milliseconds, silence included; this long without a callback, it's rebuilt.
    static let stallTimeout: TimeInterval = 3
    /// Rebuilds that brought no audio back before the controller is told the call's sound is lost.
    static let stallsBeforeLost = 3
    /// While audio arrives, how often the call app's processes are looked at for one playing that the tap doesn't hear.
    static let processLookInterval: TimeInterval = 5

    private let target: SystemAudioTarget
    /// Starting, stopping and rebuilding; the device-change listener runs here too.
    private let queue = DispatchQueue(label: "gob.lin.meetings.system-tap", qos: .userInitiated)
    /// The IO callback, kept apart so a teardown on `queue` never waits behind it.
    private let ioQueue = DispatchQueue(label: "gob.lin.meetings.system-tap.io", qos: .userInteractive)
    /// The output device's format listeners. Apart from `queue`, so removing them there never waits on `queue` itself.
    private let listenerQueue = DispatchQueue(label: "gob.lin.meetings.system-tap.listeners")
    /// When the IO callback last ran, in host ticks; written on `ioQueue`, read by the watchdog.
    private let heartbeat = Heartbeat()
    /// `lost`, for the controller to read without waiting on `queue`.
    private let lostFlag = Atomic<Bool>(false)
    // Everything below is touched only on `queue`, apart from `start` before the listener exists.
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var outputListener: AudioObjectPropertyListenerBlock?
    /// On the output device and aggregate device, for as long as this build lasts.
    private var formatListeners: [(device: AudioObjectID, address: AudioObjectPropertyAddress, block: AudioObjectPropertyListenerBlock)] = []
    /// The output device's sample rate when the tap was built. A Bluetooth headset that starts a call changes it, and
    /// the tap built on the old one stops without an error.
    private var builtRate: Float64?
    /// The aggregate device's nominal sample rate when the tap was built, which is the rate the IO callback delivers.
    private var builtAggregateRate: Float64?
    /// How many input streams the output device had then: the IO callback skips that many to reach the tap's.
    private var builtInputStreams = 0
    private var builtAt: Double = 0
    private var watchdog: DispatchSourceTimer?
    /// Rebuilds in a row that brought no audio.
    private var stalls = 0
    /// The process objects this build hears, for a call app's tap.
    private var tapped: Set<AudioObjectID> = []
    /// When the watchdog last listed the call app's processes, in host seconds.
    private var lastProcessLook = 0.0
    /// The watchdog said the call app is playing nothing; said once until audio arrives.
    private var notedSilence = false
    /// The current run of failed builds, if any.
    private var outage = SystemAudioRecovery.Outage()
    private var handler: (@Sendable (CapturedBuffer) -> Void)?
    private var onEvent: (@Sendable (String) -> Void)?
    private var onProblem: (@Sendable (MeetingCaptureProblem) -> Void)?
    /// Set by `stop`: a listener callback or retry that arrives late never builds another tap.
    private var stopped = false
    /// Counts output device changes, so retries for an older change give up when a newer one begins.
    private var generation = 0
    /// The tap couldn't be rebuilt, or brought no audio back, and the controller was told.
    private var lost = false { didSet { lostFlag.store(lost, ordering: .relaxed) } }
    public private(set) var formatDescription = ""

    public init(target: SystemAudioTarget) {
        self.target = target
    }

    /// The call's sound has stopped arriving and the tap hasn't brought it back yet.
    public var isLost: Bool { lostFlag.load(ordering: .relaxed) }

    public func start(onEvent: @escaping @Sendable (String) -> Void,
                      onProblem: @escaping @Sendable (MeetingCaptureProblem) -> Void = { _ in },
                      handler: @escaping @Sendable (CapturedBuffer) -> Void) throws {
        try queue.sync {
            self.handler = handler
            self.onEvent = onEvent
            self.onProblem = onProblem
            stopped = false
            try build(initial: true)
        }
        // Rebuild on output device changes (AirPods connecting), since the aggregate wraps the old device.
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, !self.stopped else { return }
            self.generation += 1
            self.onEvent?("output device changed; rebuilding the tap")
            self.rebuild(generation: self.generation, failures: 0)
        }
        var address = CoreAudioProperty.address(kAudioHardwarePropertyDefaultSystemOutputDevice)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.checkAudioArrives() }
        queue.sync {
            outputListener = listener
            watchdog = timer
        }
        timer.resume()
    }

    public func stop() {
        let listener = queue.sync { () -> AudioObjectPropertyListenerBlock? in
            stopped = true
            generation += 1
            watchdog?.cancel()
            watchdog = nil
            defer { outputListener = nil }
            return outputListener
        }
        if let listener {
            var address = CoreAudioProperty.address(kAudioHardwarePropertyDefaultSystemOutputDevice)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        }
        // After the listener is gone: a callback already queued sees `stopped` and does nothing.
        queue.sync {
            teardown()
            handler = nil
            onProblem = nil
        }
    }

    /// On `queue`: tears the old tap down and builds a new one, retrying with a backoff, then every few seconds for as
    /// long as the recording lasts; `outage` decides what of that events.log hears.
    private func rebuild(generation attempt: Int, failures: Int) {
        guard !stopped, generation == attempt else { return }
        teardown()
        do {
            // Audio arriving is said by the watchdog, not here: a tap can build and still deliver nothing.
            try build()
            if let recovered = outage.built(at: HostClock.now) { onEvent?(recovered) }
        } catch {
            let failure = outage.failed(attempt: failures + 1, at: HostClock.now, error: error.localizedDescription)
            if let message = failure.message { onEvent?(message) }
            if failure.announcesLoss, !lost {
                lost = true
                onProblem?(.systemAudioLost)
            }
            queue.asyncAfter(deadline: .now() + failure.retryIn) { [weak self] in
                self?.rebuild(generation: attempt, failures: failures + 1)
            }
        }
    }

    /// The tap to build and the processes it hears. A call app's processes are listed afresh every time, helpers
    /// included: the ones the recording started with may have ended, and a tap on a process object that's gone fails
    /// with `kAudioHardwareBadObjectError`. Only the first build falls back to the processes the call was found with.
    private func makeDescription(initial: Bool) throws -> (CATapDescription, heard: SystemAudioTarget) {
        let description: CATapDescription
        let heard: SystemAudioTarget
        switch target {
        case .everything:
            let me = AudioProcess.objectID(forPID: ProcessInfo.processInfo.processIdentifier).map { [$0] } ?? []
            description = CATapDescription(monoGlobalTapButExcludeProcesses: me)
            heard = target
        case .none:
            preconditionFailure("A microphone-only session never builds a tap")
        case .app(let bundleIDs, let given):
            var processes = given
            if !bundleIDs.isEmpty {
                let current = SystemAudioRecovery.callAppProcesses(bundleIDs: bundleIDs).map(\.objectID)
                if !current.isEmpty {
                    processes = current
                } else if !initial {
                    throw MeetingCaptureError.noCallAppAudio
                }
            }
            description = CATapDescription(monoMixdownOfProcesses: processes)
            if !bundleIDs.isEmpty {
                description.bundleIDs = bundleIDs
                description.isProcessRestoreEnabled = true
            }
            heard = .app(bundleIDs: bundleIDs, processes: processes)
        }
        description.name = "gob.lin meeting tap"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        return (description, heard)
    }

    private func build(initial: Bool = false) throws {
        let (description, heard) = try makeDescription(initial: initial)
        var tap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr else { throw MeetingCaptureError.coreAudio("create the process tap", status) }
        tapID = tap

        guard let outputDevice = CoreAudioProperty.scalar(AudioObjectID(kAudioObjectSystemObject),
                                                          kAudioHardwarePropertyDefaultSystemOutputDevice, as: AudioObjectID.self),
              let outputUID = CoreAudioProperty.string(outputDevice, kAudioDevicePropertyDeviceUID) else {
            teardown()
            throw MeetingCaptureError.noOutputDevice
        }
        watchFormat(of: outputDevice)
        // The output device is in the aggregate only as its clock. A USB interface or headset also has inputs, and
        // the aggregate lists those streams ahead of the tap's; they are skipped below, so "Them" is only the tap.
        let deviceInputStreams = builtInputStreams
        let tapUID = description.uuid.uuidString
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "gob.lin meeting capture",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: tapUID]],
        ]
        var device = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device)
        guard status == noErr else { teardown(); throw MeetingCaptureError.coreAudio("create the aggregate device", status) }
        aggregateID = device

        let aggregateRate = CoreAudioProperty.scalar(aggregateID, kAudioDevicePropertyNominalSampleRate, as: Float64.self)
        let tapFormat = CoreAudioProperty.scalar(tapID, kAudioTapPropertyFormat, as: AudioStreamBasicDescription.self)
        // The IO callback runs at the aggregate device's nominal sample rate, with the sub-tap drift-compensated into
        // it: when a Bluetooth headset drops to its 24 kHz or 16 kHz call profile, `kAudioTapPropertyFormat` still
        // reports 48 kHz while the aggregate delivers 24 kHz or 16 kHz frames.
        guard let sampleRate = SystemAudioRecovery.captureSampleRate(aggregate: aggregateRate, output: builtRate,
                                                                     tap: tapFormat?.mSampleRate) else {
            teardown()
            throw MeetingCaptureError.coreAudio("read the tap format", -1)
        }
        watchAggregateRate(of: aggregateID, rate: aggregateRate ?? sampleRate)
        formatDescription = SystemAudioRecovery.formatDescription(sampleRate: sampleRate, tap: tapFormat)
        let deliver = handler
        let heartbeat = heartbeat
        // This build's first buffer follows time that passed unrecorded, however short; see `CapturedBuffer.resumes`.
        let delivered = Flag()
        var proc: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, ioQueue) { _, input, inputTime, _, _ in
            heartbeat.ticks.store(mach_absolute_time(), ordering: .relaxed)
            guard let deliver else { return }
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            let host = inputTime.pointee.mFlags.contains(.hostTimeValid) ? HostClock.seconds(inputTime.pointee.mHostTime) : HostClock.now
            guard let mono = Self.mixTap(buffers, skipping: deviceInputStreams), !mono.isEmpty else { return }
            var buffer = CapturedBuffer(samples: mono, sampleRate: sampleRate, hostSeconds: host)
            buffer.resumes = !delivered.value.exchange(true, ordering: .relaxed)
            deliver(buffer)
        }
        guard status == noErr, let proc else { teardown(); throw MeetingCaptureError.coreAudio("create the IO callback", status) }
        procID = proc
        status = AudioDeviceStart(aggregateID, proc)
        guard status == noErr else { teardown(); throw MeetingCaptureError.coreAudio("start the aggregate device", status) }
        builtAt = HostClock.now
        lastProcessLook = builtAt
        if case .app(_, let processes) = heard { tapped = Set(processes) }
        onEvent?("system tap started: \(heard), \(formatDescription)")
    }

    /// On `queue`: rebuilds when the output device's sample rate moves away from the one the tap was built on, as a
    /// Bluetooth headset's does when a call opens its mic, or its number of input streams changes, which moves the
    /// tap's streams in the aggregate. Notifications that change neither are ignored, so building the tap can't set off
    /// another build.
    private func watchFormat(of device: AudioObjectID) {
        builtRate = CoreAudioProperty.scalar(device, kAudioDevicePropertyNominalSampleRate, as: Float64.self)
        builtInputStreams = Self.inputStreams(of: device)
        for (selector, scope) in [(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal),
                                  (kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput),
                                  (kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)] {
            var address = CoreAudioProperty.address(selector, scope: scope)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self else { return }
                queue.async { self.formatMayHaveChanged(device) }
            }
            if AudioObjectAddPropertyListenerBlock(device, &address, listenerQueue, block) == noErr {
                formatListeners.append((device, address, block))
            }
        }
    }

    private static func inputStreams(of device: AudioObjectID) -> Int {
        CoreAudioProperty.objects(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput).count
    }

    private func formatMayHaveChanged(_ device: AudioObjectID) {
        guard !stopped, formatListeners.contains(where: { $0.device == device }),
              let rate = CoreAudioProperty.scalar(device, kAudioDevicePropertyNominalSampleRate, as: Float64.self) else { return }
        let inputs = Self.inputStreams(of: device)
        guard rate != builtRate || inputs != builtInputStreams else { return }
        scheduleRebuild(reason: "output device changed to \(Int(rate)) Hz, \(inputs) input streams; rebuilding the tap")
    }

    private func watchAggregateRate(of device: AudioObjectID, rate: Float64) {
        builtAggregateRate = rate
        var address = CoreAudioProperty.address(kAudioDevicePropertyNominalSampleRate, scope: kAudioObjectPropertyScopeGlobal)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            queue.async { self.aggregateRateMayHaveChanged(device) }
        }
        if AudioObjectAddPropertyListenerBlock(device, &address, listenerQueue, block) == noErr {
            formatListeners.append((device, address, block))
        }
    }

    private func aggregateRateMayHaveChanged(_ device: AudioObjectID) {
        guard !stopped, device == aggregateID,
              let rate = CoreAudioProperty.scalar(device, kAudioDevicePropertyNominalSampleRate, as: Float64.self),
              rate.isFinite, rate > 0, rate != builtAggregateRate else { return }
        scheduleRebuild(reason: "system tap device changed to \(Int(rate)) Hz; rebuilding the tap")
    }

    private func scheduleRebuild(reason: String) {
        generation += 1
        onEvent?(reason)
        // A headset settles over a few notifications; the last one's rebuild wins.
        let attempt = generation
        queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.rebuild(generation: attempt, failures: 0) }
    }

    /// On `queue`, every second: a tap that has delivered nothing for `stallTimeout` while there's sound to hear is
    /// rebuilt, and after `stallsBeforeLost` such rebuilds the controller is told; once audio arrives again it's told
    /// that too. A call app playing nothing (a lobby) leaves the tap alone, and one that starts playing from a process
    /// the tap doesn't hear has it rebuilt; see `SystemAudioRecovery.verdict`. While a build is failing, `rebuild`'s
    /// own retries own the tap.
    private func checkAudioArrives() {
        guard !stopped, aggregateID != kAudioObjectUnknown else { return }
        let now = HostClock.now
        var last = HostClock.seconds(heartbeat.ticks.load(ordering: .relaxed))
        if last > builtAt {
            stalls = 0
            // A new quiet stretch may be noted again once audio has come back.
            if now - last < Self.stallTimeout { notedSilence = false }
            if lost {
                lost = false
                onEvent?("call audio arriving again")
                onProblem?(.systemAudioRestored)
            }
        }
        var quiet = now - max(last, builtAt)
        // Listing the processes asks coreaudiod, so a tap that's delivering looks only every few seconds.
        var current: [AudioProcess]?
        if case .app(let bundleIDs, _) = target, !bundleIDs.isEmpty,
           quiet >= Self.stallTimeout || now - lastProcessLook >= Self.processLookInterval {
            lastProcessLook = now
            current = SystemAudioRecovery.callAppProcesses(bundleIDs: bundleIDs)
            // Audio that arrived during the lookup means the tap works: judge on that, not the quiet before it.
            last = HostClock.seconds(heartbeat.ticks.load(ordering: .relaxed))
            quiet = max(0, HostClock.now - max(last, builtAt))
        }
        switch SystemAudioRecovery.verdict(quiet: quiet, lost: lost, tapped: tapped, current: current) {
        case .fine:
            return
        case .appSilent:
            if !notedSilence {
                notedSilence = true
                onEvent?("no call audio for \(Int(quiet)) s; the call app is playing nothing, so the tap is kept")
            }
            return
        case .newProcessPlaying:
            onEvent?("the call app is playing from a process the tap doesn't hear; rebuilding the tap")
        case .stalled:
            stalls += 1
            onEvent?("no call audio for \(Int(quiet)) s; rebuilding the tap")
            if stalls == Self.stallsBeforeLost, !lost {
                lost = true
                onProblem?(.systemAudioLost)
            }
        }
        notedSilence = false
        generation += 1
        rebuild(generation: generation, failures: 0)
    }

    /// The tap's own streams, mixed to mono: the buffers after the output device's `skipping` input streams (the last
    /// one if the list is shorter than expected). Each buffer is read only as far as its own size and channel count.
    static func mixTap(_ buffers: UnsafeMutableAudioBufferListPointer, skipping deviceStreams: Int) -> [Float]? {
        let all = Array(buffers)
        let tap = all.count > deviceStreams ? Array(all[deviceStreams...]) : Array(all.suffix(1))
        return mix(tap)
    }

    /// Averages float buffers, interleaved or not, to one mono channel as long as the shortest of them.
    static func mix(_ buffers: [AudioBuffer]) -> [Float]? {
        let readable = buffers.compactMap { buffer -> (UnsafePointer<Float>, channels: Int, frames: Int)? in
            guard let data = buffer.mData else { return nil }
            let channels = Int(max(buffer.mNumberChannels, 1))
            let frames = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size / channels
            return (UnsafePointer(data.assumingMemoryBound(to: Float.self)), channels, frames)
        }
        guard let frames = readable.map(\.frames).min() else { return nil }
        let total = Float(readable.reduce(0) { $0 + $1.channels })
        var mono = [Float](repeating: 0, count: frames)
        for (pointer, channels, _) in readable {
            for frame in 0..<frames {
                var sum: Float = 0
                for channel in 0..<channels { sum += pointer[frame * channels + channel] }
                mono[frame] += sum / total
            }
        }
        return mono
    }

    private func teardown() {
        for listener in formatListeners {
            var address = listener.address
            AudioObjectRemovePropertyListenerBlock(listener.device, &address, listenerQueue, listener.block)
        }
        formatListeners = []
        builtRate = nil
        builtAggregateRate = nil
        if aggregateID != kAudioObjectUnknown, let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
        tapped = []
    }
}

/// The IO callback's last run, shared with the watchdog without a lock.
private final class Heartbeat: Sendable {
    let ticks = Atomic<UInt64>(0)
}

private final class Flag: Sendable {
    let value = Atomic<Bool>(false)
}
