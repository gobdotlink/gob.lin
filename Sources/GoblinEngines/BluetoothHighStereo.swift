// Capture follows Mac input devices; the iPhone app records through its own audio session.
#if os(macOS)
import AudioToolbox // the virtual main volume selector
import CoreAudio
import Foundation

/// What a Bluetooth headset's sound does while its microphone is open.
public enum HighStereoStatus: Sendable, Equatable {
    /// It can't keep stereo with the mic open, so it drops to call quality.
    case unsupported
    /// It could, but a Bluetooth keyboard, mouse or controller is connected, and macOS refuses while one is.
    case blocked
    /// In music mode now; it can go to High Stereo when the mic opens.
    case ready
    /// In High Stereo now: full-rate stereo with the mic open.
    case highStereo(rate: Double)
    /// In call mode at a call rate, 16 or 24 kHz.
    case callQuality(rate: Double)

    /// Below 44.1 kHz, call mode is the narrow call codec, not High Stereo. Nil when the headset's mode or rate can't be
    /// read, or it's in a mode this doesn't know (Bluetooth LE audio): better no line than a wrong one.
    public init?(supported: Bool, allowed: Bool?, inCallMode: Bool, inMusicMode: Bool, rate: Double) {
        if inCallMode {
            guard rate > 0 else { return nil }
            self = rate >= 44_100 ? .highStereo(rate: rate) : .callQuality(rate: rate)
        } else if !supported { self = .unsupported }
        else if !inMusicMode { return nil }
        else if allowed == false { self = .blocked }
        else { self = .ready }
    }
}

/// Keeps a Bluetooth headset in High Stereo while gob.lin has its microphone open. Opening a headset's mic
/// normally drops its sound to a mono or narrow call codec. Recent AirPods can carry 48 kHz stereo with the mic
/// on, but macOS only uses that when asked, through properties its Bluetooth audio driver publishes on the
/// headset's output device. They're undocumented, so every read and write here fails quietly into the old
/// behaviour: the headset goes to call mode as it always did.
///
/// One serial queue runs every switch, so a release (which waits for the headset to leave call mode) always
/// finishes before the next request.
public final class BluetoothHighStereo: @unchecked Sendable {
    public static let shared = BluetoothHighStereo()

    // The driver's property selectors: four-character codes.
    private static let supportedSelector: AudioObjectPropertySelector = 0x7368_7370 // 'shsp', 1 when the headset can
    private static let allowedSelector: AudioObjectPropertySelector = 0x7368_616C // 'shal', 0 while a Bluetooth input device blocks it
    private static let formatSelector: AudioObjectPropertySelector = 0x6274_666F // 'btfo', a dictionary: 1 asks for High Stereo, 0 for music
    private static let formatKey = "kBluetoothAudioDevicePropertyFormat"
    private static let profileSelector: AudioObjectPropertySelector = 0x6176_6370 // 'avcp', the link's current profile
    private static let callProfile: UInt32 = 0x7473_636F // 'tsco'
    private static let musicProfile: UInt32 = 0x7461_636C // 'tacl'

    /// After the mic closes, High Stereo stays this long, so back-to-back dictations don't switch the headset each time.
    private static let linger: TimeInterval = 10
    /// Another app still has the headset's mic open; try the release again after this.
    private static let busyRetry: TimeInterval = 5

    private let queue = DispatchQueue(label: "app.goblin.high-stereo", qos: .userInitiated)
    // Confined to `queue`.
    private var engaged: (output: AudioDeviceID, input: AudioDeviceID)?
    private var releaseToken = UUID()

    private init() {}

    /// Nil unless the microphone is Bluetooth. Reads the device, so call it off the main thread.
    public static func status(of input: AudioInputDevice) -> HighStereoStatus? {
        guard input.kind == .bluetooth, let output = output(for: input.id) else { return nil }
        let settable = isFormatSettable(output), profile = number(output, profileSelector)
        return HighStereoStatus(supported: settable && number(output, supportedSelector) == 1, allowed: number(output, allowedSelector).map { $0 != 0 },
                                inCallMode: profile == callProfile, inMusicMode: profile == musicProfile, rate: rate(output))
    }

    /// Before the mic opens. Blocks until the headset reports call mode, up to 1.5 s. True when it's in High Stereo
    /// that gob.lin asked for, so the mic opens straight into it; false leaves the headset to macOS as before.
    @discardableResult
    public func engage(for input: AudioInputDevice) -> Bool {
        guard input.kind == .bluetooth else { return false }
        return queue.sync { performEngage(input.id) }
    }

    /// After the mic closes. The switch back waits out the linger, and a new `engage` cancels it.
    public func release() {
        queue.async { [self] in
            guard engaged != nil else { return }
            let token = UUID(); releaseToken = token
            queue.asyncAfter(deadline: .now() + Self.linger) { [self] in performRelease(token, waits: true) }
        }
    }

    /// When gob.lin quits: back to music mode now, so the headset isn't left in call mode.
    public func releaseNow() {
        queue.sync { performRelease(nil, waits: false) }
    }

    private func performEngage(_ inputID: AudioDeviceID) -> Bool {
        releaseToken = UUID()
        guard let output = Self.output(for: inputID) else { return false }
        if let engaged, engaged.output == output {
            if Self.number(output, Self.profileSelector) == Self.callProfile { return true }
            self.engaged = nil
        } else if engaged != nil { performRelease(nil, waits: true) }
        guard Self.number(output, Self.supportedSelector) == 1, Self.number(output, Self.allowedSelector) != 0, Self.isFormatSettable(output),
              // Already in call mode means another app opened the mic first; the driver ignores the request then.
              Self.number(output, Self.profileSelector) == Self.musicProfile else { return false }
        // Changing mode makes the driver put back the volume it kept for calls; the listener's own level goes back once
        // the switch is confirmed, so the driver can't write over it afterwards.
        let volume = Self.volume(output)
        guard Self.setFormat(output, 1) else { return false }
        // Owned from here even if the wait times out: the driver can still finish the switch, and the release undoes it.
        engaged = (output, inputID)
        let reached = Self.wait(timeout: 1.5) { Self.number(output, Self.profileSelector) == Self.callProfile }
        if reached, let volume { Self.setVolume(output, volume) }
        return reached
    }

    /// `token` nil releases now; otherwise only if no request came since the release was scheduled. Without `waits` (quitting)
    /// the volume isn't put back, since it could land before the driver's own.
    private func performRelease(_ token: UUID?, waits: Bool) {
        if let token, token != releaseToken { return }
        guard let pair = engaged else { return }
        let (output, input) = pair
        guard Self.number(output, kAudioDevicePropertyDeviceIsAlive) == 1,
              Self.number(output, Self.profileSelector) == Self.callProfile else { engaged = nil; return }
        // The driver ignores the switch while any app still has the mic open; a call keeps High Stereo until it ends.
        // When gob.lin's own input just closed, it can still count for a moment.
        let idle = Self.wait(timeout: 0.3) { !Self.micInUse(input) }
        if !idle, let token {
            queue.asyncAfter(deadline: .now() + Self.busyRetry) { [self] in performRelease(token, waits: true) }
            return
        }
        engaged = nil
        let volume = Self.volume(output)
        guard Self.setFormat(output, 0) else { return }
        guard waits, Self.wait(timeout: 1, until: { Self.number(output, Self.profileSelector) == Self.musicProfile }) else { return }
        if let volume { Self.setVolume(output, volume) }
    }

    // MARK: CoreAudio

    /// The headset's output side: the same device when it has output streams, else its related Bluetooth device that does,
    /// else the device whose UID swaps the input's ":input" for ":output". AirPods Pro 3 on macOS 26 list the two halves
    /// as separate devices that don't name each other as related, so only the UID ties them.
    private static func output(for input: AudioDeviceID) -> AudioDeviceID? {
        if hasOutput(input) { return input }
        let bluetooth = [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE]
        if let related = objects(input, kAudioDevicePropertyRelatedDevices).first(where: { $0 != input && hasOutput($0)
            && bluetooth.contains(number($0, kAudioDevicePropertyTransportType) ?? 0) }) { return related }
        guard let uid = string(input, kAudioDevicePropertyDeviceUID), uid.hasSuffix(":input") else { return nil }
        let outputUID = String(uid.dropLast(":input".count)) + ":output"
        return objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).first { string($0, kAudioDevicePropertyDeviceUID) == outputUID && hasOutput($0) }
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    /// Whether any app, gob.lin included, is recording from this mic. Not the device's running flag: AirPods are one
    /// device for mic and sound, so that's on whenever music plays. Apple's voice processing records through a private
    /// aggregate around the real mic, so an aggregate's sub-devices count too.
    private static func micInUse(_ input: AudioDeviceID) -> Bool {
        objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList).contains { process in
            number(process, kAudioProcessPropertyIsRunningInput) == 1
                && objects(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)
                    .contains { $0 == input || objects($0, kAudioAggregateDevicePropertyActiveSubDeviceList).contains(input) }
        }
    }

    private static func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var address = address(selector, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var values = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &values) == noErr else { return [] }
        return values
    }

    private static func hasOutput(_ id: AudioDeviceID) -> Bool {
        var streams = address(kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeOutput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &size) == noErr && size > 0
    }

    private static func isFormatSettable(_ id: AudioDeviceID) -> Bool {
        var address = address(formatSelector)
        var settable: DarwinBoolean = false
        return AudioObjectHasProperty(id, &address) && AudioObjectIsPropertySettable(id, &address, &settable) == noErr && settable.boolValue
    }

    private static func setFormat(_ id: AudioDeviceID, _ format: UInt32) -> Bool {
        var address = address(formatSelector)
        let dictionary = [formatKey: NSNumber(value: format)] as CFDictionary
        var reference = Unmanaged.passUnretained(dictionary)
        return withExtendedLifetime(dictionary) {
            AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<Unmanaged<CFDictionary>>.size), &reference) == noErr
        }
    }

    private static func rate(_ id: AudioDeviceID) -> Double {
        var address = address(kAudioDevicePropertyNominalSampleRate)
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &rate) == noErr ? rate : 0
    }

    // ponytail: the main volume only; a balance the driver skews on a switch stays skewed. Write per-channel levels if that shows up.
    private static func volume(_ id: AudioDeviceID) -> Float32? {
        var address = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioDevicePropertyScopeOutput)
        var volume = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectHasProperty(id, &address), AudioObjectGetPropertyData(id, &address, 0, nil, &size, &volume) == noErr else { return nil }
        return volume
    }

    private static func setVolume(_ id: AudioDeviceID, _ volume: Float32) {
        var address = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioDevicePropertyScopeOutput)
        var volume = volume
        _ = AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &volume)
    }

    private static func number(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectHasProperty(id, &address) && AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    /// Polls every 20 ms: each wait is a second or two at most, on the switch's own queue.
    private static func wait(timeout: TimeInterval, until done: () -> Bool) -> Bool {
        let deadline = DispatchTime.now() + timeout
        while !done() {
            if DispatchTime.now() >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return true
    }
}
#endif
