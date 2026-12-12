import AppKit
@preconcurrency import Carbon
import GoblinCore
import SwiftUI

@MainActor
final class HotkeyService: ObservableObject {
    @Published private(set) var shortcut: HotkeyShortcut
    @Published private(set) var commandShortcut: HotkeyShortcut?
    @Published private(set) var commandLayoutConflict: String?
    @Published private(set) var shortcutConflict: String?
    @Published private(set) var tapReady = false
    @Published private(set) var secureInput = false
    @Published private(set) var status = "Waiting for permissions"
    @Published private(set) var recording: HotkeyStateMachine.Recording?
    @Published private(set) var processingCount = 0
    @Published private(set) var recorderActive = false
    @Published private(set) var lastFailure: DiagnosticFailure?
    var onAction: ((HotkeyStateMachine.Action) -> Void)?
    /// While the model works, Escape still cancels the edit.
    var pendingCommand: (id: UUID, cancel: () -> Void)? { didSet { configureTap() } }

    func commandFinished(_ id: UUID) {
        if pendingCommand?.id == id { pendingCommand = nil }
    }
    var engineConnected = false { didSet { updateStatus() } }
    // Cancellation cause is available during synchronous onAction delivery.
    private(set) var isSuspending = false
    private let permissions: PermissionModel
    private var state = HotkeyStateMachine()
    private var tap: HotkeyEventTap?
    private var tapGeneration = UUID()
    private var carbonIssue: String?
    private var secureTimer: Timer?
    private var holdTimer: Timer?
    private var releaseTask: Task<Void, Never>?
    private var releasePending = false
    private var handler: EventHandlerRef?
    private var carbonShortcut: EventHotKeyRef?
    private var carbonEscape: EventHotKeyRef?
    private var carbonModifiedEscape: EventHotKeyRef?
    private var carbonPressed = false
    private var sessionObservers: [NSObjectProtocol] = []
    private var layoutObserver: NSObjectProtocol?
    private let monitorSystem: Bool
    private let defaults: UserDefaults
    private weak var diagnostics: DiagnosticsModel?

    init(permissions: PermissionModel, defaults: UserDefaults = .standard, monitorSystem: Bool = true, diagnostics: DiagnosticsModel? = nil) {
        self.diagnostics = diagnostics
        self.permissions = permissions
        self.defaults = defaults
        self.monitorSystem = monitorSystem
        if let data = defaults.data(forKey: "goblin.dictationShortcut"),
           let stored = try? JSONDecoder().decode(HotkeyShortcut.self, from: data), stored.isValid { shortcut = stored }
        else { shortcut = .fn }
        if let data = defaults.data(forKey: "goblin.commandShortcut"),
           let stored = try? JSONDecoder().decode(HotkeyShortcut.self, from: data), stored.isValid {
            commandShortcut = stored
            checkCommandLayout()
        }
        permissions.onRevocation = { [weak self] _ in self?.stop() }
        permissions.onChange = { [weak self] _, new in
            guard let self else { return }
            if new.accessibility { self.start() } else { self.stop() }
        }
        permissions.onRetry = { [weak self] in self?.start() }
        guard monitorSystem else { return }
        layoutObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.checkCommandLayout() }
        }
        secureTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkSecureInput() }
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            sessionObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.restart() }
            })
        }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            sessionObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.stop() }
            })
        }
        start()
    }

    func start() {
        guard monitorSystem, tap == nil else { return }
        guard permissions.snapshot.accessibility else {
            permissions.reportTapBlocked()
            return
        }
        diagnostics?.developmentLog.record(.hotkeyStarting, area: .hotkeys)
        checkSecureInput()
        installCarbonHandler()
        registerCarbonShortcut()
        let generation = UUID()
        tapGeneration = generation
        let created = HotkeyEventTap(shortcut: shortcut, input: { [weak self] input in
            Task { @MainActor in
                guard let self, self.tapGeneration == generation else { return }
                self.receive(input)
            }
        }, result: { [weak self] result in
            Task { @MainActor in
                guard let self, self.tap != nil, self.tapGeneration == generation else { return }
                var details = DevelopmentDetails()
                switch result {
                case .success: details.succeeded = self.carbonIssue == nil
                case .failure: details.succeeded = false
                }
                self.diagnostics?.developmentLog.record(.hotkeyReady, area: .hotkeys, severity: details.succeeded == true ? .info : .warning, details: details)
                switch result {
                case .success:
                    self.tapReady = true
                    self.lastFailure = self.carbonIssue == nil ? nil : .hotkeyUnavailable
                    self.permissions.reportTapWorking()
                    self.updateStatus()
                case .failure(let failure):
                    self.stop()
                    self.lastFailure = .hotkeyUnavailable
                    self.status = "Shortcut unavailable"
                    self.permissions.reportTapFailure(failure)
                }
            }
        })
        tap = created
        configureTap()
        created.start()
    }

    func stop() {
        if tap != nil { diagnostics?.developmentLog.record(.hotkeyStopped, area: .hotkeys) }
        tap?.stop()
        tap = nil
        tapReady = false
        tapGeneration = UUID()
        holdTimer?.invalidate()
        releaseTask?.cancel()
        releasePending = false
        carbonPressed = false
        suspendRecording()
        unregisterCarbonShortcut()
        setCarbonEscape(false)
        status = "Waiting for permissions"
    }

    func shutdown() {
        stop()
        secureTimer?.invalidate()
        if let handler { RemoveEventHandler(handler); self.handler = nil }
        for observer in sessionObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        sessionObservers.removeAll()
        if let layoutObserver { DistributedNotificationCenter.default().removeObserver(layoutObserver) }
        layoutObserver = nil
    }

    /// Pause a saved binding on layouts where it would take over an editing shortcut.
    /// Leave the talk key and any recording already in progress alone.
    private func checkCommandLayout() {
        commandLayoutConflict = commandShortcut?.commandConflict(with: shortcut, keyFor: KeyboardLayout.keyCode)
        configureTap()
    }

    func setCommandShortcut(_ value: HotkeyShortcut?) {
        shortcutConflict = value?.commandConflict(with: shortcut, keyFor: KeyboardLayout.keyCode)
        guard shortcutConflict == nil else { return }
        pendingCommand?.cancel()
        if recording == .command || state.commandPressed { cancelRecording() }
        commandShortcut = value
        commandLayoutConflict = nil
        if let value { defaults.set(try? JSONEncoder().encode(value), forKey: "goblin.commandShortcut") }
        else { defaults.removeObject(forKey: "goblin.commandShortcut") }
        configureTap()
    }

    func setShortcut(_ value: HotkeyShortcut) {
        shortcutConflict = nil
        if let commandShortcut, value.conflicts(with: commandShortcut) {
            shortcutConflict = "Choose a talk key that doesn’t overlap the Command Mode shortcut."
            return
        }
        guard value.isValid else { lastFailure = .hotkeyUnavailable; status = "Choose a supported shortcut"; return }
        stop()
        shortcut = value
        checkCommandLayout()
        carbonIssue = nil
        if let encoded = try? JSONEncoder().encode(value) { defaults.set(encoded, forKey: "goblin.dictationShortcut") }
        recorderActive = false
        start()
    }

    func setRecorderActive(_ active: Bool) {
        recorderActive = active
        if active { shortcutConflict = nil; apply(state.cancel()); unregisterCarbonShortcut(); setCarbonEscape(false) }
        else { registerCarbonShortcut() }
        configureTap()
    }

    func processingCompleted() {
        state.processingCompleted()
        processingCount = state.processingCount
        updateStatus()
    }

    func cancelRecording() {
        holdTimer?.invalidate()
        releaseTask?.cancel()
        releasePending = false
        apply(state.cancel())
    }

    private func suspendRecording() {
        isSuspending = true
        pendingCommand?.cancel()
        defer { isSuspending = false }
        cancelRecording()
    }

    private func restart() { stop(); permissions.refresh(); start() }

    private func receive(_ input: HotkeyEventTap.Input) {
        guard tap != nil, !recorderActive, permissions.snapshot.accessibility else { return }
        let now = ProcessInfo.processInfo.systemUptime
        switch input {
        case .press, .commandPress:
            let command = input == .commandPress
            if command && (secureInput || recording != nil || releasePending) { return }
            releaseTask?.cancel()
            releasePending = false
            let accepted = state.press(at: now, command: command)
            holdTimer?.invalidate()
            holdTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
                Task { @MainActor in
                    guard let self, !self.releasePending else { return }
                    self.apply(self.state.tick(at: ProcessInfo.processInfo.systemUptime))
                }
            }
            // After the threshold timer is set, so preparing can't delay it.
            if !accepted.isEmpty { apply(accepted) }
        case .release:
            holdTimer?.invalidate()
            // A following talk-key press must never be folded into the command being released.
            if state.commandPressed {
                apply(state.release(at: now))
                return
            }
            releasePending = true
            // A small hold-back absorbs repeat release/press pairs, never clipboard restoration. Remappers and macro
            // keys send them within a few milliseconds; every dictation waits this long before capture closes.
            releaseTask?.cancel()
            releaseTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(15))
                guard !Task.isCancelled, let self else { return }
                self.holdTimer?.invalidate()
                self.apply(self.state.release(at: now))
                self.releasePending = false
            }
        case .chord: apply(state.chord())
        case .escape:
            if recording == nil { pendingCommand?.cancel() }
            holdTimer?.invalidate()
            releaseTask?.cancel()
            releasePending = false
            apply(state.cancel())
        case .reset: suspendRecording()
        }
    }

    private func apply(_ actions: [HotkeyStateMachine.Action]) {
        recording = state.recording
        processingCount = state.processingCount
        configureTap()
        setCarbonEscape(recording != nil && secureInput)
        updateStatus()
        for action in actions {
            if let onAction { onAction(action) }
            else if case .finishRecording = action { processingCompleted() }
        }
    }

    private func checkSecureInput() {
        let current = IsSecureEventInputEnabled()
        guard current != secureInput else { return }
        secureInput = current
        if current && (!shortcut.worksUnderSecureInput || (!carbonPressed && state.recording != .handsFree)) { suspendRecording() }
        configureTap()
        setCarbonEscape(recording != nil && current)
        updateStatus()
    }

    private func configureTap() {
        // Esc can itself be the talk key. It still cancels an edit while its model is working.
        let capturesEscape = state.commandPressed || pendingCommand != nil || (recording != nil && shortcut.keyCode != 53)
        tap?.configure(command: commandLayoutConflict == nil ? commandShortcut : nil,
                       capturesEscape: capturesEscape,
                       suspended: recorderActive || (secureInput && !shortcut.worksUnderSecureInput), keyedFallback: secureInput)
    }

    private func updateStatus() {
        if secureInput, let carbonIssue { status = carbonIssue }
        else if secureInput { status = !shortcut.worksUnderSecureInput ? "Secure Input: talk key paused" : "Secure Input: using keyed fallback" }
        else if recording != nil { status = "Recording" }
        else if processingCount > 0 { status = "Processing \(processingCount) dictation(s)" }
        else if tap != nil { status = engineConnected ? "Shortcut ready" : "Shortcut ready · prepare a speech model" }
        else { status = permissions.tapFailure == nil ? "Waiting for permissions" : "Shortcut unavailable" }
    }

    private func installCarbonHandler() {
        guard handler == nil else { return }
        var events = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                      EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let callback: EventHandlerUPP = { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard result == noErr, id.signature == 0x474F424C else { return OSStatus(eventNotHandledErr) }
            let service = Unmanaged<HotkeyService>.fromOpaque(context).takeUnretainedValue()
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            MainActor.assumeIsolated { service.receiveCarbon(id: id.id, pressed: pressed) }
            return noErr
        }
        let result = InstallEventHandler(GetApplicationEventTarget(), callback, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), &handler)
        if result != noErr { lastFailure = .hotkeyUnavailable; carbonIssue = "Secure Input fallback unavailable (\(result))"; updateStatus() }
    }

    private func receiveCarbon(id: UInt32, pressed: Bool) {
        if id == 2 {
            if pressed, recording != nil { receive(.escape) }
            return
        }
        guard id == 1 else { return }
        // Keep accepting the paired release if Secure Input turns off during a hold.
        if pressed {
            guard IsSecureEventInputEnabled(), !recorderActive else { return }
            checkSecureInput()
            carbonPressed = true
            receive(.press)
        } else if carbonPressed { carbonPressed = false; receive(.release) }
    }

    private func registerCarbonShortcut() {
        guard monitorSystem, carbonShortcut == nil, !recorderActive, shortcut.worksUnderSecureInput, let code = shortcut.keyCode,
              permissions.snapshot.accessibility else { return }
        let id = EventHotKeyID(signature: 0x474F424C, id: 1)
        let result = RegisterEventHotKey(UInt32(code), shortcut.carbonModifiers, id, GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &carbonShortcut)
        carbonIssue = result == noErr ? nil : "Secure Input fallback: shortcut already in use (\(result))"
        lastFailure = result == noErr ? nil : .hotkeyUnavailable
        updateStatus()
    }

    private func unregisterCarbonShortcut() {
        if let carbonShortcut { UnregisterEventHotKey(carbonShortcut); self.carbonShortcut = nil }
    }

    private func setCarbonEscape(_ wanted: Bool) {
        // A keyed shortcut without fn is what Carbon delivers; an Esc talk key keeps Esc for itself.
        let enabled = wanted && shortcut.worksUnderSecureInput && shortcut.keyCode != 53
        if !enabled, let carbonEscape { UnregisterEventHotKey(carbonEscape); self.carbonEscape = nil }
        if !enabled, let carbonModifiedEscape { UnregisterEventHotKey(carbonModifiedEscape); self.carbonModifiedEscape = nil }
        if enabled, carbonEscape == nil {
            var reference: EventHotKeyRef?
            if RegisterEventHotKey(53, 0, EventHotKeyID(signature: 0x474F424C, id: 2), GetApplicationEventTarget(), 0, &reference) == noErr { carbonEscape = reference }
        }
        if enabled, shortcut.carbonModifiers != 0, carbonModifiedEscape == nil {
            var reference: EventHotKeyRef?
            if RegisterEventHotKey(53, shortcut.carbonModifiers, EventHotKeyID(signature: 0x474F424C, id: 2), GetApplicationEventTarget(), 0, &reference) == noErr { carbonModifiedEscape = reference }
        }
    }
}
