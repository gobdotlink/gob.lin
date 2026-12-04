import Foundation
import GoblinEngines

/// One track's capture: the mic, or the call's sound. On the Mac, `MicrophoneCapture` and `SystemAudioTap`; an iPhone
/// brings its own; tests use fakes.
///
/// `start` throws when capture can't begin. After it returns, `handler` gets mono buffers in the order they were
/// heard, each stamped with `HostClock` time for its first sample, from one thread at a time. The first buffer after
/// capture closed and reopened (an interruption, a route change) has `resumes` set. `stop` returns once the last
/// buffer has been handed over; nothing arrives after it.
public protocol MeetingAudioSource: AnyObject, Sendable {
    func start(onEvent: @escaping @Sendable (String) -> Void,
               onProblem: @escaping @Sendable (MeetingCaptureProblem) -> Void,
               handler: @escaping @Sendable (CapturedBuffer) -> Void) throws
    func stop()
}

/// Mono float samples from one capture callback, stamped with the host clock.
public struct CapturedBuffer: Sendable {
    public let samples: [Float]
    public let sampleRate: Double
    public let hostSeconds: Double
    /// The first buffer after the capture reopened: the time before it passed with nothing recorded, however short,
    /// so the track fills it rather than treating it as clock jitter.
    public var resumes = false

    public init(samples: [Float], sampleRate: Double, hostSeconds: Double, resumes: Bool = false) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.hostSeconds = hostSeconds
        self.resumes = resumes
    }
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

/// Something that went wrong with capture mid-recording, or came right again, for the controller to say.
public enum MeetingCaptureProblem: Sendable, Equatable {
    /// The mic stopped and couldn't be reopened; the call's sound may still be recording.
    case microphoneLost
    case microphoneRestored
    /// The open mic is muted, at zero volume or sending only zeros; nil once it's heard again.
    case microphoneSilence(InputSilence?)
    /// The call's sound stopped arriving and the tap couldn't be rebuilt.
    case systemAudioLost
    case systemAudioRestored
}
