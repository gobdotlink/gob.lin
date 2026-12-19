import AppKit
import SwiftUI

struct ShortcutRecorder: View {
    @ObservedObject var service: HotkeyService
    @State private var monitor: Any?
    @State private var capture = ShortcutCapture()
    /// Off when a big keycap beside the recorder already shows the key.
    var showsCurrent = true
    enum Purpose { case talk, command, paste, practice }
    let purpose: Purpose
    private var command: Bool { purpose == .command }
    private var paste: Bool { purpose == .paste }

    private var recording: Bool { monitor != nil && service.recorderActive }
    private var current: HotkeyShortcut? {
        switch purpose {
        case .talk, .practice: service.shortcut
        case .command: service.commandShortcut
        case .paste: service.insertion.pasteBinding
        }
    }

    private var conflict: String? {
        switch purpose {
        case .talk, .practice: service.talkConflict
        case .command: service.commandConflict
        case .paste: service.pasteConflict
        }
    }

    private var buttonTitle: String {
        if recording { return "Cancel" }
        if purpose == .practice { return "Record New Key…" }
        return current == nil ? "Set Shortcut…" : "Change…"
    }

    private var buttonLabel: String {
        if purpose == .practice && !recording { return buttonTitle }
        if paste { return recording ? "Cancel recording the Paste Last Dictation shortcut" : "Change Paste Last Dictation shortcut" }
        guard command else { return recording ? "Cancel recording the talk key" : "Change talk key" }
        if recording { return "Cancel recording the Command Mode shortcut" }
        return current == nil ? "Set Command Mode shortcut" : "Change Command Mode shortcut"
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            HStack(spacing: 10) {
                if recording {
                    if let preview = capture.preview { keyCaps(preview) }
                    else { Text("press keys…").font(.status.monospaced()).foregroundStyle(GoblinBrand.mossText) }
                } else if showsCurrent, let current {
                    keyCaps(current)
                }
                Button(buttonTitle) {
                    if recording { end() } else { begin() }
                }
                .accessibilityLabel(buttonLabel)
                .disabled(service.recorderActive && !recording)
                if !recording && purpose != .practice {
                    secondaryAction.disabled(service.recorderActive)
                }
            }
            Group {
                if recording {
                    Text(command || paste ? "Press and release the keys. Press Esc to cancel."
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

    private func keyCaps(_ shortcut: HotkeyShortcut) -> some View {
        ViewThatFits(in: .horizontal) {
            keyRow(shortcut, compact: false)
            keyRow(shortcut, compact: true)
        }
        .help(shortcut.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(shortcut.title)
    }

    private func keyRow(_ shortcut: HotkeyShortcut, compact: Bool) -> some View {
        HStack(spacing: 3) {
            ForEach(Array(shortcut.keys.enumerated()), id: \.offset) { _, key in
                let sided = key.word == "left" || key.word == "right"
                let side = compact ? key.word.prefix(1).uppercased() : key.word.capitalized + " "
                KeyCap((sided ? side : "") + key.symbol, small: compact).fixedSize()
            }
        }
        .fixedSize()
    }

    @ViewBuilder private var secondaryAction: some View {
        switch purpose {
        case .talk:
            Menu("Presets") {
                Button("fn / Globe") { service.setShortcut(.fn) }
                Button("Right Option") { service.setShortcut(.rightOption) }
                Button("Option + Space") { service.setShortcut(.optionSpace) }
            }
            .fixedSize()
            .accessibilityLabel("Talk key presets")
        case .command:
            Button { service.setCommandShortcut(nil) } label: { Text("Clear").frame(width: 70) }
                .disabled(current == nil)
                .accessibilityLabel("Clear Command Mode shortcut")
        case .paste:
            Button { service.setPasteShortcut(nil) } label: { Text("Reset").frame(width: 70) }
                .disabled(service.insertion.customPasteKey == nil)
                .accessibilityLabel("Reset Paste Last Dictation shortcut to \(HotkeyShortcut.defaultPasteLabel)")
        case .practice:
            EmptyView()
        }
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
            if (command || paste) && event.keyCode == 53 { end(); return }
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
