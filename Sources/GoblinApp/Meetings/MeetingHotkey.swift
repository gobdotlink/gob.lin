import AppKit
@preconcurrency import Carbon
import GoblinMeetings
import os

/// A meeting shortcut, Control-Option and a letter, from any app:
/// - ⌃⌥M marks the moment, registered only while a meeting records, so the combination stays free the rest of the time.
/// - ⌃⌥R starts or stops a recording, registered while Meetings is on.
///
/// Three routes, so a press always lands once:
/// - a Carbon hot key, from any app, which needs no permission and swallows the press;
/// - a local key monitor, for a press delivered to gob.lin itself (the Sidekick while a label is typed, Settings, or
///   a key event posted straight to gob.lin), which never reaches the hot key;
/// - a global key monitor, only when another app already owns the combination and the hot key can't be registered.
@MainActor
final class MeetingHotkey {
    struct Shortcut: Sendable {
        /// As menus and help tags show it.
        let title: String
        let letter: String
        /// The ANSI key, for a layout that can't be read.
        let ansiKeyCode: UInt16
        /// Tells this shortcut's hot key from the other's.
        let id: UInt32
        /// For the log.
        let name: String

        static let mark = Shortcut(title: "⌃⌥M", letter: "m", ansiKeyCode: MeetingMarkShortcut.ansiKeyCode, id: 1, name: "mark")
        static let record = Shortcut(title: "⌃⌥R", letter: "r", ansiKeyCode: MeetingRecordShortcut.ansiKeyCode, id: 2, name: "record")
    }

    private static let signature: OSType = 0x474F_424D // "GOBM"
    let shortcut: Shortcut
    private var handler: EventHandlerRef?
    private var hotkey: EventHotKeyRef?
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var layoutObserver: NSObjectProtocol?
    private var keyCode: UInt16
    private let onPress: () -> Void
    private let logger = Logger(subsystem: "app.goblin.dictation", category: "meetings")

    init(_ shortcut: Shortcut, onPress: @escaping () -> Void) {
        self.shortcut = shortcut
        keyCode = shortcut.ansiKeyCode
        self.onPress = onPress
    }

    /// True while the shortcut works, by any route.
    var isRegistered: Bool { hotkey != nil || localMonitor != nil }

    /// The Carbon hot key failed; the shortcut then works from other apps only through the global monitor.
    private(set) var registrationStatus: OSStatus = noErr

    func register() {
        guard !isRegistered else { return }
        // The letter wherever the layout puts it; the ANSI key otherwise.
        keyCode = KeyboardLayout.keyCode(producing: shortcut.letter) ?? shortcut.ansiKeyCode
        registrationStatus = registerHotKey()
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let key = Key(event)
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.matches(key) else { return false }
                self.logger.info("\(self.shortcut.name, privacy: .public) shortcut pressed inside gob.lin")
                self.onPress()
                return true
            }
            return handled ? nil : event
        }
        reportRegistration()
        // Another layout can put the letter on another key: the hot key follows it, as the paste shortcut does.
        layoutObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.layoutChanged() }
        }
    }

    private func layoutChanged() {
        guard isRegistered else { return }
        let code = KeyboardLayout.keyCode(producing: shortcut.letter) ?? shortcut.ansiKeyCode
        guard code != keyCode else { return }
        keyCode = code
        if let hotkey { UnregisterEventHotKey(hotkey) }
        hotkey = nil
        registrationStatus = registerHotKey()
        reportRegistration()
    }

    /// Logs the hot key, or falls back to the global monitor when another app owns the combination.
    private func reportRegistration() {
        if registrationStatus == noErr {
            if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
            globalMonitor = nil
            logger.info("\(self.shortcut.name, privacy: .public) shortcut registered: keyCode \(self.keyCode, privacy: .public)")
        } else {
            // Another app owns it. A global monitor still sees the press there (with Accessibility), though it can't
            // keep it from that app.
            if globalMonitor == nil {
                globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    let key = Key(event)
                    MainActor.assumeIsolated {
                        guard let self, self.matches(key) else { return }
                        self.logger.info("\(self.shortcut.name, privacy: .public) shortcut pressed, seen by the global monitor")
                        self.onPress()
                    }
                }
            }
            logger.error("""
                \(self.shortcut.name, privacy: .public) shortcut hot key unavailable (OSStatus \(self.registrationStatus, privacy: .public)); \
                global monitor \(self.globalMonitor == nil ? "unavailable" : "on", privacy: .public)
                """)
        }
    }

    func unregister() {
        if let hotkey { UnregisterEventHotKey(hotkey) }
        hotkey = nil
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        localMonitor = nil
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        globalMonitor = nil
        if let layoutObserver { DistributedNotificationCenter.default().removeObserver(layoutObserver) }
        layoutObserver = nil
    }

    /// What the monitors need from a key event, read where the event arrives.
    private struct Key: Sendable {
        let code: UInt16
        let characters: String?
        let flags: UInt
        let isRepeat: Bool

        init(_ event: NSEvent) {
            code = event.keyCode
            characters = event.charactersIgnoringModifiers
            flags = event.modifierFlags.rawValue
            isRepeat = event.isARepeat
        }
    }

    private func matches(_ key: Key) -> Bool {
        isRegistered && !key.isRepeat && MeetingShortcut.matches(keyCode: key.code, charactersIgnoringModifiers: key.characters,
                                                 modifierFlags: key.flags, letter: shortcut.letter, letterKeyCode: keyCode)
    }

    private func registerHotKey() -> OSStatus {
        if handler == nil {
            var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            // Each shortcut has its own handler on the application target; a press for the other one is passed on.
            let callback: EventHandlerUPP = { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                        MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                      id.signature == MeetingHotkey.signature else { return OSStatus(eventNotHandledErr) }
                let owner = Unmanaged<MeetingHotkey>.fromOpaque(context).takeUnretainedValue()
                return MainActor.assumeIsolated {
                    guard id.id == owner.shortcut.id else { return OSStatus(eventNotHandledErr) }
                    guard owner.isRegistered else { return noErr }
                    owner.logger.info("\(owner.shortcut.name, privacy: .public) shortcut pressed")
                    owner.onPress()
                    return noErr
                }
            }
            let installed = InstallEventHandler(GetApplicationEventTarget(), callback, 1, &event, Unmanaged.passUnretained(self).toOpaque(),
                                                &handler)
            guard installed == noErr else { return installed }
        }
        return RegisterEventHotKey(UInt32(keyCode), UInt32(controlKey | optionKey), EventHotKeyID(signature: Self.signature, id: shortcut.id),
                                   GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &hotkey)
    }
}
