import AppKit
import SwiftUI

struct ShortcutRecorder: View {
    @ObservedObject var service: HotkeyService
    @State private var monitor: Any?
    @State private var capture = ShortcutCapture()
    /// Off when a big keycap beside the recorder already shows the key.
    var showsCurrent = true
    enum Purpose { case talk, command, paste }
    var purpose: Purpose = .talk
    private var command: Bool { purpose == .command }
    private var paste: Bool { purpose == .paste }

    private var recording: Bool { monitor != nil && service.recorderActive }
    private var current: HotkeyShortcut? {
        switch purpose {
        case .talk: service.shortcut
        case .command: service.commandShortcut
        case .paste: service.insertion.pasteBinding
        }
    }

    private var conflict: String? {
        switch purpose {
        case .talk: service.talkConflict
        case .command: service.commandConflict
        case .paste: service.pasteConflict
        }
    }

    private var buttonTitle: String {
        if recording { return "Cancel" }
        if paste { return "Change…" }
        if command { return current == nil ? "Set Shortcut…" : "Change…" }
        return "Record New Key…"
    }

    private var buttonLabel: String {
        if paste { return recording ? "Cancel recording the Paste Last Dictation shortcut" : "Change Paste Last Dictation shortcut" }
        guard command else { return buttonTitle }
        if recording { return "Cancel recording the Command Mode shortcut" }
        return current == nil ? "Set Command Mode shortcut" : "Change Command Mode shortcut"
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            HStack(spacing: 10) {
                if recording {
                    if let preview = capture.preview { KeyCombo(label: preview.label) }
                    else { Text("press keys…").font(.status.monospaced()).foregroundStyle(GoblinBrand.mossText) }
                } else if showsCurrent, let current, current.keyCode != nil || current.keys.count == 1 {
                    KeyCombo(label: current.label)
                }
                Button(buttonTitle) {
                    if recording { end() } else { begin() }
                }
                .accessibilityLabel(buttonLabel)
                .disabled(service.recorderActive && !recording)
                if paste, !recording, service.insertion.customPasteKey != nil {
                    Button("Reset") { service.setPasteShortcut(nil) }
                        .disabled(service.recorderActive)
                        .accessibilityLabel("Reset Paste Last Dictation shortcut to \(HotkeyShortcut.defaultPasteLabel)")
                }
                if command, !recording, current != nil {
                    Button("Clear") { service.setCommandShortcut(nil) }
                        .disabled(service.recorderActive)
                        .accessibilityLabel("Clear Command Mode shortcut")
                }
            }
            Group {
                if showsCurrent, !recording, let current, current.keyCode == nil, current.keys.count > 1 {
                    Text(current.title).foregroundStyle(.primary)
                }
                if recording {
                    Text(purpose != .talk ? "Press and release the keys. Press Esc to cancel."
                                 : "Press any key or combination, then let go. If nothing shows up, the keyboard isn't sending that key to the Mac.")
                        .foregroundStyle(GoblinBrand.plateDetail)
                } else {
                    if let conflict {
                        Text(current.map { "\(conflict) Keeping \($0.title)." } ?? conflict)
                            .foregroundStyle(GoblinBrand.candleText)
                    }
                    if !paste, let current, let caution = current.caution, !command || service.commandLayoutConflict == nil {
                        Text(command ? "I'll catch \(current.label) before other apps see it." : caution)
                            .foregroundStyle(GoblinBrand.candleText)
                    }
                }
            }
            .font(.meta).multilineTextAlignment(.trailing).frame(maxWidth: 260, alignment: .trailing)
            .fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: service.recorderActive) { _, active in
            if !active { removeMonitor() }
        }
        .onDisappear { if monitor != nil { end() } }
    }

    private func begin() {
        removeMonitor()
        service.setRecorderActive(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { event in
            guard MainActor.assumeIsolated({ service.recorderActive }) else { return event }
            MainActor.assumeIsolated { receive(event) }
            return nil
        }
    }

    private func end() {
        removeMonitor()
        service.setRecorderActive(false)
    }

    private func removeMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        capture = ShortcutCapture()
    }

    private func receive(_ event: NSEvent) {
        let flags = event.cgEvent?.flags.rawValue ?? 0
        switch event.type {
        case .keyDown:
            if purpose != .talk && event.keyCode == 53 { end(); return }
            let label = HotkeyShortcut.keyName(event.keyCode, characters: event.characters(byApplyingModifiers: []))
            capture.keyDown(code: event.keyCode, flags: flags, label: label, isRepeat: event.isARepeat)
        case .keyUp:
            if let shortcut = capture.keyUp(code: event.keyCode) { save(shortcut) }
        default:
            capture.modifierChanged(code: event.keyCode, flags: flags)
            guard capture.finished != nil else { return }
            // A short wait lets a keyboard macro that taps a modifier before its key finish arriving.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(250))
                if service.recorderActive, let shortcut = capture.finished { save(shortcut) }
            }
        }
    }

    private func save(_ shortcut: HotkeyShortcut) {
        if paste {
            end()
            service.setPasteShortcut(shortcut)
            return
        }
        if command { service.setCommandShortcut(shortcut) }
        else { service.setShortcut(shortcut) }
        end()
    }
}
