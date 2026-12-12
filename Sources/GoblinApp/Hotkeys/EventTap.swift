import AppKit
import ApplicationServices

final class HotkeyEventTap: @unchecked Sendable {
    enum Input: Sendable { case press, commandPress, release, chord, escape, reset }
    enum StartFailure: String, Error, Sendable { case creationFailed, runLoopSourceFailed }
    private let lock = NSLock()
    private var runLoop: CFRunLoop?
    private var port: CFMachPort?
    private var stopped = false
    private let shortcut: HotkeyShortcut
    private var command: HotkeyShortcut?
    private var held: HotkeyShortcut?
    private var capturesEscape = false
    private var suspended = false
    private var keyedFallback = false
    private let input: @Sendable (Input) -> Void
    private let result: @Sendable (Result<Void, StartFailure>) -> Void

    init(shortcut: HotkeyShortcut, input: @escaping @Sendable (Input) -> Void, result: @escaping @Sendable (Result<Void, StartFailure>) -> Void) {
        self.shortcut = shortcut
        self.input = input
        self.result = result
    }

    func start() {
        let thread = Thread { [self] in run() }
        thread.name = "gob.lin hotkey event tap"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func configure(command: HotkeyShortcut?, capturesEscape: Bool, suspended: Bool, keyedFallback: Bool) {
        lock.lock()
        if suspended || suspended != self.suspended || keyedFallback != self.keyedFallback { held = nil }
        self.command = command
        self.capturesEscape = capturesEscape
        self.suspended = suspended
        self.keyedFallback = keyedFallback
        lock.unlock()
    }

    func stop() {
        lock.lock()
        stopped = true
        let loop = runLoop
        lock.unlock()
        if let loop { CFRunLoopStop(loop); CFRunLoopWakeUp(loop) }
    }

    private func run() {
        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            return Unmanaged<HotkeyEventTap>.fromOpaque(context).takeUnretainedValue().handle(type, event)
        }
        // This modifying tap requires Accessibility; listen-only preflight does not describe its access.
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                           eventsOfInterest: mask, callback: callback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()) else { result(.failure(.creationFailed)); return }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap); result(.failure(.runLoopSourceFailed)); return
        }
        let loop = CFRunLoopGetCurrent()
        lock.lock()
        guard !stopped else { lock.unlock(); CFMachPortInvalidate(tap); return }
        runLoop = loop
        port = tap
        lock.unlock()
        CFRunLoopAddSource(loop, source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        result(.success(()))
        CFRunLoopRun()
        CGEvent.tapEnable(tap: tap, enable: false)
        CFRunLoopRemoveSource(loop, source, .commonModes)
        CFMachPortInvalidate(tap)
        lock.lock()
        runLoop = nil
        port = nil
        lock.unlock()
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        lock.lock()
        defer { lock.unlock() }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            held = nil
            input(.reset)
            // Never query CGEventTapIsEnabled: re-enable from the callback only.
            if !stopped, let port { CGEvent.tapEnable(tap: port, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard !stopped, !suspended else { return Unmanaged.passUnretained(event) }
        if event.getIntegerValueField(.eventSourceUserData) == 0x474F424C { return Unmanaged.passUnretained(event) }
        let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        // One key owns the press through release, even if the modifiers come up first.
        if type == .keyUp, held?.keyCode == code {
            held = nil
            input(.release)
            return nil
        }
        if code == 53, capturesEscape {
            if type == .keyDown { input(.escape) }
            return nil
        }
        if type == .keyDown, !keyedFallback {
            if held?.keyCode == code { return nil }
            if held == nil {
                let flags = event.flags.rawValue
                let match = shortcut.matchesKey(code, flags: flags) ? shortcut : command.flatMap { $0.matchesKey(code, flags: flags) ? $0 : nil }
                if let match {
                    if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                        held = match
                        input(match == shortcut ? .press : .commandPress)
                    }
                    return nil
                }
            }
        }
        if type == .flagsChanged {
            if let held, held.keyCode == nil {
                switch held.modifierChange(code: code, flags: event.flags.rawValue, held: true) {
                case .release: self.held = nil; input(.release)
                case .chord: input(.chord)
                default: break
                }
            } else if held == nil, !keyedFallback {
                for case let key? in [shortcut, command] where key.keyCode == nil {
                    if key.modifierChange(code: code, flags: event.flags.rawValue, held: false) == .press {
                        held = key
                        input(key == shortcut ? .press : .commandPress)
                        break
                    }
                }
            }
        } else if type == .keyDown, let held, held.keyCode == nil { input(.chord) }
        return Unmanaged.passUnretained(event)
    }
}
