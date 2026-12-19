import AppKit
@preconcurrency import ApplicationServices
@preconcurrency import Carbon
import GoblinCore
import SwiftUI

enum InsertionOutcome: Equatable {
    case idle, pending, success, replacedWithClipboardRecovery, readyToPaste, unverified, failure(DiagnosticFailure)
}

@MainActor
final class TextInsertionService: ObservableObject {
    @Published var destination: DictationDestination {
        didSet { defaults.set(destination.rawValue, forKey: "goblin.dictationDestination") }
    }
    @Published var trailingSpace: Bool {
        didSet { defaults.set(trailingSpace, forKey: "goblin.trailingSpace") }
    }
    @Published var watchEdits: Bool {
        didSet { defaults.set(watchEdits, forKey: "goblin.watchEditsAfterPaste") }
    }
    /// Where the last verified insertion landed, for the post-paste edit watcher.
    private(set) var lastAnchor: InsertionAnchor?
    /// The take a dictation last typed in and the app it went to, so the next take there can tell it ended a sentence.
    /// Any other insertion clears it.
    private(set) var lastTake: PreviousTake?
    /// The app and text of the insertion under way.
    private var inserting: (pid: pid_t, text: String)?
    @Published private(set) var status = "Ready to insert your dictation"
    @Published private(set) var busy = false
    private enum HistorySource { case dictation, command }
    private var historySource: HistorySource?
    var pastingFromHistory: Bool { historySource != nil }
    private var requiresExactText: Bool { insertingCommand || historySource == .command }

    private func matchesText(_ value: String?, _ expected: String?) -> Bool {
        DirectInsertionVerification.matches(value, expected, verbatim: requiresExactText)
    }

    private var commandAllowed: (() -> Bool)?
    var insertingCommand: Bool { commandAllowed != nil }
    @Published private(set) var hasRecoveryClipboard = false
    @Published private(set) var outcome: InsertionOutcome = .idle
    /// The paste went to an app that doesn't expose its text, so there was nothing to check, rather than one whose check
    /// ran out without seeing it land.
    private(set) var unverifiable = false
    /// For the development log, when the last insertion didn't succeed: which step ended it and why, as a short code
    /// (`write:ax=-25200`, `verify:context`), and the field it ended at. Never text from the field or the transcript.
    private(set) var failureDetail: String?
    private(set) var failureField: FieldShape?
    /// The field the insertion under way last saw, and its DOM classes, read once before anything was sent.
    private var seenField: FieldShape?
    private var seenClasses: String?
    /// Why `safety` last found the target unsafe.
    private var unsafeReason: String?
    @Published private(set) var shortcutFailure: DiagnosticFailure?
    var onPasteRequested: ((PasteShortcut.Action) -> Void)?
    private static let pastePreference = "goblin.pasteShortcut"
    @Published private(set) var customPasteKey: HotkeyShortcut?
    static var defaultPasteBinding: HotkeyShortcut? {
        KeyboardLayout.pasteKeyCode().map(HotkeyShortcut.defaultPaste(code:))
    }
    var pasteBinding: HotkeyShortcut? { customPasteKey ?? Self.defaultPasteBinding }
    var pasteLabel: String { customPasteKey?.label ?? HotkeyShortcut.defaultPasteLabel }
    private var pasteID: UInt32 = 0
    private var pasteShortcut = PasteShortcut()
    private var pasteHold: Task<Void, Never>?
    private var recovery: ClipboardSnapshot?
    private var unverifiedChangeCount: Int?
    /// The clipboard saved ahead of a paste, valid while its change count still matches.
    private var prepared: (changeCount: Int, snapshot: ClipboardSnapshot)?
    private var providers: [TranscriptDataProvider] = []
    /// The last app in front other than gob.lin: the one the menu bar's profile row is about.
    private(set) var previousApplication: NSRunningApplication?
    private var activationObserver: NSObjectProtocol?
    private var carbonHandler: EventHandlerRef?
    private var pasteHotkey: EventHotKeyRef?
    private var shortcutsSuspended = true
    private let pasteboard: NSPasteboard
    private let defaults: UserDefaults
    private let registerShortcuts: Bool
    static let syntheticEventTag: Int64 = 0x474F424C

    init(pasteboard: NSPasteboard = .general, defaults: UserDefaults = .standard, registerShortcuts: Bool = true) {
        self.pasteboard = pasteboard
        self.defaults = defaults
        self.registerShortcuts = registerShortcuts
        destination = defaults.string(forKey: "goblin.dictationDestination").flatMap(DictationDestination.init(rawValue:)) ?? .originalField
        trailingSpace = defaults.object(forKey: "goblin.trailingSpace") as? Bool ?? true
        watchEdits = defaults.object(forKey: "goblin.watchEditsAfterPaste") as? Bool ?? true
        if let data = defaults.data(forKey: Self.pastePreference),
           let saved = try? JSONDecoder().decode(HotkeyShortcut.self, from: data), saved.supportsPaste {
            customPasteKey = saved
            refreshPasteLabel()
        }
        guard registerShortcuts else { return }
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() { previousApplication = app }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            Task { @MainActor in
                if app.processIdentifier != getpid() { self?.previousApplication = app }
            }
        }
    }

    func refreshPasteLabel() {
        if let key = customPasteKey?.onCurrentLayout, key != customPasteKey { customPasteKey = key }
    }

    func insert(_ transcript: String, requiring target: FocusedText? = nil, verbatim: Bool = false,
                onPasteSent: (() -> Void)? = nil) async {
        lastTake = nil
        await insert(transcript, originalTarget: target, automatic: false, after: nil, fit: nil,
                     verbatim: verbatim, onPasteSent: onPasteSent)
    }

    /// Finalize local punctuation at the same range used for spacing and verification.
    func insert(_ result: TranscriptProcessingResult, into originalTarget: FocusedText?,
                onPasteSent: (() -> Void)? = nil) async -> TranscriptProcessingResult {
        let previous = lastTake
        lastTake = nil
        var delivered = result
        await insert(result.finalText, originalTarget: originalTarget, automatic: true, after: previous, fit: { context in
            delivered = result.fitting(context)
            return delivered
        }, onPasteSent: onPasteSent)
        if outcome == .success || outcome == .unverified, let inserting {
            lastTake = PreviousTake(application: inserting.pid, text: inserting.text, removedFullStop: delivered.removedFullStop)
        }
        return delivered
    }

    private func insert(_ transcript: String, originalTarget: FocusedText?, automatic: Bool, after previous: PreviousTake?,
                        fit: ((DictationContext) -> TranscriptProcessingResult)?, verbatim: Bool = false,
                        onPasteSent: (() -> Void)?) async {
        guard !busy else { setStatus("A paste is still awaiting confirmation", outcome: .failure(.insertionNotAcknowledged)); return }
        // Before any early return, so a failure here never logs the last insertion's field.
        seenField = nil
        seenClasses = nil
        unsafeReason = nil
        guard !transcript.isEmpty else { setStatus("No transcript to paste", outcome: .failure(.noTranscriptAvailable)); return }
        guard AXIsProcessTrusted() else { setStatus("Allow Accessibility before inserting text", outcome: .failure(.insertionPermissionMissing)); return }
        busy = true
        lastAnchor = nil
        inserting = nil
        if !automatic, originalTarget != nil { historySource = verbatim ? .command : .dictation }
        defer { historySource = nil; busy = false }
        if !automatic, originalTarget == nil, NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() {
            guard let previousApplication, !previousApplication.isTerminated else {
                setStatus("Focus the app you want to paste into first", outcome: .failure(.insertionTargetChanged)); return
            }
            previousApplication.activate()
            let until = ProcessInfo.processInfo.systemUptime + 1
            while NSWorkspace.shared.frontmostApplication?.processIdentifier != previousApplication.processIdentifier,
                  ProcessInfo.processInfo.systemUptime < until {
                try? await Task.sleep(for: .milliseconds(20))
            }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == previousApplication.processIdentifier else {
                setStatus("The intended app did not regain focus; nothing was inserted", outcome: .failure(.insertionTargetChanged)); return
            }
        }
        guard !Task.isCancelled else {
            setStatus("Insertion cancelled; no text was inserted", outcome: .failure(.insertionTargetChanged)); return
        }
        var target: FocusedText
        if automatic {
            guard let originalTarget, originalTarget.pid != getpid(),
                  let application = NSRunningApplication(processIdentifier: originalTarget.pid), !application.isTerminated,
                  !originalTarget.secure else { readyToPaste(); return }
            if originalTarget.applicationFallback {
                guard originalTarget.isStillFocused() else { readyToPaste(); return }
                target = originalTarget
            } else {
                target = FocusedText.read(pid: originalTarget.pid, element: originalTarget.element)
                guard originalTarget.hasSameContext(as: target) else { readyToPaste(); return }
            }
        } else if let focused = FocusedText.capture(), focused.pid != getpid(), !focused.secure {
            // The chooser is nonactivating. Never redirect its selection or restore an old caret
            // if the user moved to a different field while the panel was open.
            if let originalTarget {
                guard focused.hasEditableRange, originalTarget.hasSameContext(as: focused),
                      originalTarget.selection == focused.selection, matchesText(focused.value, originalTarget.value) else {
                    setStatus("The original field changed; nothing was inserted", outcome: .failure(.insertionTargetChanged)); return
                }
            }
            target = focused
        } else {
            setStatus("No accessible focused text target; nothing was inserted", outcome: .failure(.insertionFailed)); return
        }
        guard !SecureInput.guards(target.pid) else {
            setStatus("Secure Input is on in this app; no text was inserted", outcome: .failure(.secureInputEnabled)); return
        }
        // Read before anything is sent, while the app can't be waiting on gob.lin.
        seenClasses = target.shape(readingClass: true).domClass
        seenField = target.shape(domClass: seenClasses)
        let application = NSRunningApplication(processIdentifier: target.pid)
        let quirks = AppInsertionQuirks.forBundle(application?.bundleIdentifier ?? "", at: application?.bundleURL)
        let background = !target.isStillFocused()
        // Empty web editors may accept a value write while selected-text writes are a no-op.
        let valueInsertion = background && target.selection == NSRange(location: 0, length: 0)
            && originalTarget?.selection == target.selection && originalTarget?.value == target.value
            && (target.value == "" || target.value == "\n") && target.supportsValueInsertion
        if background {
            guard automatic, !quirks.remoteDesktop, target.window != nil,
                  valueInsertion || target.supportsDirectInsertion,
                  valueInsertion || !quirks.preferPaste || target.isApplicationFocused() else { readyToPaste(); return }
        }
        if let originalTarget, !target.applicationFallback, let selection = originalTarget.selection,
           let before = originalTarget.value, target.value == before, target.selection != selection {
            guard InsertionPolicy.expectedValue(before: before, selectedRange: selection, inserted: transcript) != nil,
                  isSafe(target, background: background, quirks: quirks) else { readyToPaste(); return }
            var range = CFRange(location: selection.location, length: selection.length)
            guard let value = AXValueCreate(.cfRange, &range),
                  AXUIElementSetAttributeValue(target.element, kAXSelectedTextRangeAttribute as CFString, value) == .success else {
                readyToPaste(); return
            }
            let refreshed = FocusedText.read(pid: target.pid, element: target.element)
            guard target.hasSameContext(as: refreshed), refreshed.value == before, refreshed.selection == selection,
                  isSafe(refreshed, background: background, quirks: quirks) else { readyToPaste(); return }
            target = refreshed
        }
        // Join at the actual replacement range, after any earlier queued take and cursor restoration. An empty
        // web editor's placeholder line break disappears on paste, so it cannot supply the trailing space.
        var context: DictationContext?
        if !valueInsertion, !target.applicationFallback, !quirks.remoteDesktop, !quirks.credentialManager,
           !(quirks.emptyEditorLineBreak && target.value == "\n" && target.selection == NSRange(location: 0, length: 0)) {
            context = DictationContext(application: nil, windowTitle: nil, fieldText: target.value, selection: target.selection)
        }
        // A T3 Code quote chip counts as a single caret position but contributes its full label
        // to the value. An offset inside that label cannot safely supply either neighbour.
        if application?.bundleIdentifier?.hasPrefix(ProjectResolution.t3CodeBundlePrefix) == true,
           let range = target.selection, range.location > 0, let value = target.value,
           range.location < value.utf16.count, let neighbours = context {
            // Even a matching value can describe the label instead of the insertion point.
            let insideWord = range.length == 0 && neighbours.textBefore.last?.isLetter == true && neighbours.textAfter.first?.isLetter == true
            if insideWord || !target.rangeMatchesValue { context = nil }
        }
        context = context?.following(previous, in: target.pid)
        let fitted = context.flatMap { fit?($0) }
        let transcript = fitted?.finalText ?? transcript
        let dictated = verbatim ? transcript : InsertionPolicy.text(transcript, trailingSpace: trailingSpace, context: context)
        let prefix = verbatim ? "" : InsertionPolicy.prefix(in: context, before: transcript,
                                            restoringFullStop: fitted?.restoresFullStop == true && context?.restoresFullStop == true)
        let text = prefix + dictated
        let lead = prefix.utf16.count
        inserting = (target.pid, dictated)
        let expected = valueInsertion ? text : target.value.flatMap { before in
            target.selection.flatMap { InsertionPolicy.expectedValue(before: before, selectedRange: $0, inserted: text,
                                                                     replacesEmptyLineBreak: quirks.emptyEditorLineBreak) }
        }
        if !quirks.remoteDesktop, let expected, matchesText(target.value, expected), let selection = target.selection {
            guard safety(target, background: background, quirks: quirks, beforeWrite: true) == .safe else {
                setStatus("The target changed before confirming the matching text; clipboard preserved", outcome: .failure(.insertionTargetChanged),
                          detail: "matched:before"); return
            }
            // Use the unchanged, validated selection's UTF-16 end; equivalent text can have different lengths.
            var caret = CFRange(location: selection.location + selection.length, length: 0)
            if let range = AXValueCreate(.cfRange, &caret) {
                _ = AXUIElementSetAttributeValue(target.element, kAXSelectedTextRangeAttribute as CFString, range)
            }
            let observed = FocusedText.read(pid: target.pid, element: target.element)
            guard matchesText(observed.value, expected), !observed.secure,
                  isSafe(target, background: background, quirks: quirks) else {
                setStatus("The target changed while confirming the matching text; clipboard preserved", outcome: .failure(.insertionTargetChanged),
                          detail: "matched:after"); return
            }
            lastAnchor = anchor(target: target, expected: expected, selection: selection, text: text, lead: lead, quirks: quirks)
            let caretConfirmed = observed.selection == NSRange(location: caret.location, length: 0)
            setStatus(caretConfirmed
                ? "Text already matched the dictation · clipboard preserved; caret at replacement end"
                : "Text already matched the dictation · clipboard preserved; caret placement was not confirmed", outcome: .success)
            return
        }
        if (!quirks.preferPaste || background) && !quirks.remoteDesktop && !target.applicationFallback, let expected {
            var settable = DarwinBoolean(false)
            let attribute = valueInsertion ? kAXValueAttribute : kAXSelectedTextAttribute
            if AXUIElementIsAttributeSettable(target.element, attribute as CFString, &settable) == .success, settable.boolValue {
                guard safety(target, background: background, quirks: quirks, valueInsertion: valueInsertion, beforeWrite: true) == .safe else {
                    setStatus("Focus or Secure Input changed before insertion", outcome: .failure(.insertionTargetChanged),
                              detail: "write:before:" + (unsafeReason ?? "value")); return
                }
                let result = AXUIElementSetAttributeValue(target.element, attribute as CFString, text as CFString)
                if result == .success {
                    let verified = await DirectInsertionVerification.wait(expected: expected,
                        readValue: { FocusedText.read(pid: target.pid, element: target.element).value },
                        isSafe: { self.isSafe(target, background: background, quirks: quirks, valueInsertion: valueInsertion) },
                        matches: { self.matchesText($0, $1) })
                    if verified {
                        var caretConfirmed = !valueInsertion
                        if valueInsertion, FocusedText.read(pid: target.pid, element: target.element).value == expected,
                           isSafe(target, background: background, quirks: quirks, valueInsertion: true) {
                            var caret = CFRange(location: text.utf16.count, length: 0)
                            if let range = AXValueCreate(.cfRange, &caret),
                               AXUIElementSetAttributeValue(target.element, kAXSelectedTextRangeAttribute as CFString, range) == .success {
                                caretConfirmed = await DirectInsertionVerification.wait(expected: NSRange(location: caret.location, length: 0),
                                    readValue: { FocusedText.read(pid: target.pid, element: target.element).selection },
                                    isSafe: { self.isSafe(target, background: background, quirks: quirks, valueInsertion: true)
                                        && FocusedText.read(pid: target.pid, element: target.element).value == expected })
                            }
                        }
                        if let selection = target.selection {
                            lastAnchor = anchor(target: target, expected: expected, selection: selection, text: text, lead: lead, quirks: quirks)
                        }
                        let caretStatus = caretConfirmed ? "" : " · caret placement was not confirmed"
                        setStatus("Text landed in \(NSRunningApplication(processIdentifier: target.pid)?.localizedName ?? "the original app") · clipboard preserved\(caretStatus)", outcome: .success)
                    } else {
                        // The value never matched, or a check after the write failed and says why.
                        setStatus("The app accepted an Accessibility write but did not confirm the edit; no duplicate paste was attempted",
                                  outcome: .failure(.insertionNotAcknowledged), detail: "write:unconfirmed:" + (unsafeReason ?? "value"))
                    }
                    return
                }
                // A timeout may have applied the write: never retry a possibly successful insertion.
                guard result == .attributeUnsupported || result == .notImplemented else {
                    setStatus("Accessibility could not confirm insertion (\(result.rawValue)); no duplicate paste was attempted",
                              outcome: .failure(.insertionNotAcknowledged), detail: "write:ax=\(result.rawValue)"); return
                }
            }
        }
        guard !background else { readyToPaste(); return }
        await paste(text, lead: lead, target: target, expected: expected, quirks: quirks, onPasteSent: onPasteSent)
    }

    /// Use the editor's own Paste action for Undo. Never restore a moved selection, type
    /// into the background, add a trailing space or make this the previous dictation.
    func insertCommand(_ text: String, in field: FocusedText,
                          whileAllowed: @escaping () -> Bool,
                          onPasteSent: @escaping () -> Void) async -> InsertionOutcome {
        guard !busy, !Task.isCancelled, !text.isEmpty, field.pid != getpid(),
              let app = NSRunningApplication(processIdentifier: field.pid), !app.isTerminated,
              let value = field.value, let range = field.selection else { return .failure(.insertionTargetChanged) }
        let quirks = AppInsertionQuirks.forBundle(app.bundleIdentifier ?? "", at: app.bundleURL)
        guard !quirks.credentialManager, !quirks.remoteDesktop, whileAllowed(),
              let expected = InsertionPolicy.expectedValue(before: value, selectedRange: range, inserted: text,
                                                            replacesEmptyLineBreak: quirks.emptyEditorLineBreak)
        else { return .failure(.insertionTargetChanged) }
        busy = true
        commandAllowed = whileAllowed
        defer { busy = false; commandAllowed = nil; lastAnchor = nil }
        guard await field.commandTargetUnchanged(), whileAllowed() else { return .failure(.insertionTargetChanged) }
        if expected.utf16.elementsEqual(value.utf16) { return .success }
        lastAnchor = nil
        seenClasses = nil
        seenField = field.shape()
        await paste(text, lead: 0, target: field, expected: expected, quirks: quirks, onPasteSent: onPasteSent)
        // Leave the replacement selected for a follow-up command, but don't move a caret the user moved.
        if range.length > 0, outcome == .success, !Task.isCancelled, !SecureInput.guards(field.pid), field.isStillFocused() {
            let now = FocusedText.read(pid: field.pid, element: field.element)
            if field.hasSameContext(as: now),
               let span = InsertionPolicy.replacementRange(text, at: range.location, expected: expected,
                                                           observed: now.value, caret: now.selection) {
                let expectedCaret = NSRange(location: NSMaxRange(span), length: 0)
                var range = CFRange(location: span.location, length: span.length)
                if let selected = AXValueCreate(.cfRange, &range), !Task.isCancelled,
                   !SecureInput.guards(field.pid), field.isStillFocused(),
                   field.liveSelectionRange() == expectedCaret {
                    _ = AXUIElementSetAttributeValue(field.element, kAXSelectedTextRangeAttribute as CFString, selected)
                }
            }
        }
        return outcome
    }

    private func paste(_ text: String, lead: Int, target: FocusedText, expected: String?, quirks: AppInsertionQuirks,
                       onPasteSent: (() -> Void)?) async {
        guard let code = KeyboardLayout.pasteKeyCode() else { setStatus("Could not resolve Paste for this keyboard layout", outcome: .failure(.insertionFailed), detail: "paste:layout"); return }
        let preservationCount = pasteboard.changeCount
        guard let snapshot = clipboardToPreserve() else { setStatus("The current clipboard could not be preserved; nothing was pasted", outcome: .failure(.insertionClipboardBusy),
                                                                    detail: "clipboard:snapshot"); return }
        guard await pasteTargetIsUnchanged(target), !Task.isCancelled, !SecureInput.guards(target.pid), commandAllowed?() != false else {
            setStatus("Focus or Secure Input changed before paste", outcome: .failure(.insertionTargetChanged), detail: "paste:before"); return
        }
        let provider = TranscriptDataProvider(text: text)
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.string])
        item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        guard pasteboard.changeCount == preservationCount else { setStatus("Clipboard changed before paste; nothing was overwritten", outcome: .failure(.insertionClipboardBusy),
                                                                              detail: "clipboard:changed"); return }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            recovery = snapshot
            hasRecoveryClipboard = true
            // Keep recovery while gob.lin's own cleared/partial clipboard retains this count.
            unverifiedChangeCount = pasteboard.changeCount
            setStatus("I couldn’t put the text on the clipboard. You can restore the previous clipboard.", outcome: .failure(.insertionClipboardBusy),
                      detail: "clipboard:write"); return
        }
        let ownedCount = pasteboard.changeCount
        // Keep promised data alive after an unverified paste or while another app is still reading.
        providers = [provider]
        recovery = snapshot
        hasRecoveryClipboard = true
        unverifiedChangeCount = ownedCount
        guard await sendPaste(code: code, target: target, quirks: quirks) else {
            if insertingCommand || pastingFromHistory {
                // No paste was sent. Give back only a clipboard we still own.
                if pasteboard.changeCount != ownedCount {
                    setStatus("Paste cancelled. I kept the newer clipboard.", outcome: .failure(.insertionTargetChanged))
                } else if restoreSnapshot(snapshot) {
                    setStatus("Paste cancelled. I restored the previous clipboard.", outcome: .failure(.insertionTargetChanged))
                } else {
                    setStatus("Paste cancelled. Try Restore Previous Clipboard.", outcome: .failure(.insertionClipboardBusy),
                              detail: "restore:failed")
                }
                return
            }
            setStatus("Focus changed, so I cancelled the paste. The text is on the clipboard. You can restore the previous clipboard.",
                      outcome: .failure(.insertionTargetChanged), detail: "paste:cancelled")
            return
        }
        if insertingCommand { lastTake = nil }
        setStatus("Waiting for the focused app to read the text", outcome: .pending)
        onPasteSent?()
        guard expected != nil, !quirks.remoteDesktop else {
            if !requiresExactText, expected == nil, !quirks.remoteDesktop, target.role == "AXWebArea",
               await confirmForwardedPaste(text, lead: lead, from: target, provider: provider, ownedCount: ownedCount, snapshot: snapshot, quirks: quirks) {
                return
            }
            setStatus("I sent the paste, but this app doesn’t let me verify it. The text is on the clipboard. You can restore the previous clipboard.", outcome: .unverified, unverifiable: true, detail: "verify:unexposed")
            return
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        let clipboardBusy = "Another app changed the clipboard; its contents were preserved. Your previous clipboard remains recoverable"
        let focusChanged = "Focus changed. The text is on the clipboard. You can restore the previous clipboard."
        // Nothing asks the app anything until it has read the transcript: it may be waiting on this thread for it.
        switch await provider.waitUntilRead(until: deadline, clipboardIntact: { self.pasteboard.changeCount == ownedCount },
            stillTarget: {
                NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid && !SecureInput.guards(target.pid)
                    && NSRunningApplication(processIdentifier: target.pid)?.isTerminated == false
            }) {
        case .read, .timedOut: break
        case .clipboardChanged: setStatus(clipboardBusy, outcome: .failure(.insertionClipboardBusy), detail: "handoff:clipboard"); return
        case .targetGone: setStatus(focusChanged, outcome: .failure(.insertionTargetChanged), detail: "handoff:gone"); return
        }
        // Most apps show the paste within a few frames of reading it, so look often at first.
        let quickUntil = ProcessInfo.processInfo.systemUptime + 0.3
        func pause() async { try? await Task.sleep(for: .milliseconds(ProcessInfo.processInfo.systemUptime < quickUntil ? 15 : 50)) }
        while ProcessInfo.processInfo.systemUptime < deadline, !Task.isCancelled {
            guard pasteboard.changeCount == ownedCount else {
                setStatus(clipboardBusy, outcome: .failure(.insertionClipboardBusy), detail: "verify:clipboard")
                return
            }
            switch safety(target, background: false, quirks: quirks) {
            case .safe: break
            case .unsafe(let reason):
                await settleChange(reason, text: text, lead: lead, target: target, provider: provider, ownedCount: ownedCount,
                                   snapshot: snapshot, quirks: quirks, focusChanged: focusChanged)
                return
            case .focusUnreadable:
                // A busy app can miss the timeout; that says nothing about where focus went, so ask again.
                await pause()
                continue
            }
            let observed = FocusedText.read(pid: target.pid, element: target.element)
            if !quirks.remoteDesktop, !requiresExactText || target.hasSameContext(as: observed),
               InsertionPolicy.mayRestoreClipboard(providerRead: provider.hasBeenRead, targetPID: target.pid, focusedPID: observed.pid,
                                                    before: target.value, expected: expected, observed: observed.value, inserted: text,
                                                    ownedChangeCount: ownedCount, currentChangeCount: pasteboard.changeCount,
                                                    replacingSelection: requiresExactText),
               !requiresExactText || (target.isStillFocused() && pasteboard.changeCount == ownedCount) {
                if requiresExactText {
                    finishVerifiedPaste(restoring: snapshot, ownedCount: ownedCount)
                    return
                }
                if let expected, let selection = target.selection, observed.value == expected {
                    lastAnchor = anchor(target: target, expected: expected, selection: selection, text: text, lead: lead, quirks: quirks)
                } else if let before = target.value, let selection = target.selection, let value = observed.value,
                          case let stripped = InsertionPolicy.strippingTrailingSpaces(text), stripped != text, !stripped.isEmpty,
                          InsertionPolicy.expectedValue(before: before, selectedRange: selection, inserted: stripped,
                                                        replacesEmptyLineBreak: quirks.emptyEditorLineBreak) == value {
                    // Without its trailing spaces, at the caret it was pasted at: the same text earlier in the field
                    // mustn't be taken for it.
                    anchorLanded((stripped, NSRange(location: selection.location, length: (stripped as NSString).length)), in: value,
                                 field: target, text: text, lead: lead, quirks: quirks)
                } else if let before = target.value, let value = observed.value,
                          let landed = InsertionPolicy.landedPaste(before: before, observed: value, inserted: text) {
                    // The text that landed, which can be the transcript without its trailing spaces, is what's watched.
                    anchorLanded(landed, in: value, field: target, text: text, lead: lead, quirks: quirks)
                }
                finishVerifiedPaste(restoring: snapshot, ownedCount: ownedCount)
                return
            }
            await pause()
        }
        // This deadline only abandons verification. It must never trigger a clipboard restore.
        setStatus("I couldn’t verify the paste. Check the text and clipboard before trying again or restoring the previous clipboard.",
                  outcome: .unverified, detail: "verify:timeout")
    }

    /// The field or focus changed after Command-V. Once the app has taken the paste, a change within it is no sign the
    /// paste failed: an app can move it into another field, or the user can send a message before it's confirmed. Only
    /// another app in front, a secure field, Secure Input or the app quitting still count as the target changing.
    private func settleChange(_ reason: String, text: String, lead: Int, target: FocusedText, provider: TranscriptDataProvider,
                              ownedCount: Int, snapshot: ClipboardSnapshot, quirks: AppInsertionQuirks, focusChanged: String) async {
        let withinApp = reason == "context" || reason == "window" || reason == "focus=elsewhere"
        let sameApp = NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid
        var secure = !withinApp, forwarded: (field: FocusedText, value: String, landed: (text: String, range: NSRange))?
        // The app has the transcript, so asking it about its focus can't keep it waiting.
        if !requiresExactText, withinApp, provider.hasBeenRead, sameApp, let field = FocusedText.capture(timeout: 0.05), field.pid == target.pid {
            secure = field.secure
            if !field.secure, let value = field.value {
                // In the same field the text before is known; elsewhere the paste must be the field's only copy.
                let landed = CFEqual(field.element, target.element)
                    ? target.value.flatMap { InsertionPolicy.landedPaste(before: $0, observed: value, inserted: text) }
                    : InsertionPolicy.forwardedPaste(of: text, in: value)
                forwarded = landed.map { (field, value, $0) }
            }
            seenField = field.shape(readingClass: true)
        }
        switch InsertionPolicy.focusChange(providerRead: provider.hasBeenRead, sameAppFrontmost: sameApp, secure: secure,
                                           forwardedMatch: forwarded != nil) {
        case .forwarded:
            if let forwarded {
                let sameElement = CFEqual(forwarded.field.element, target.element)
                anchorLanded(forwarded.landed, in: forwarded.value, field: sameElement ? target : forwarded.field,
                             forwarded: !sameElement, text: text, lead: lead, quirks: quirks)
            }
            finishVerifiedPaste(restoring: snapshot, ownedCount: ownedCount)
        case .unconfirmed:
            // The same outcome as a check that runs out: the clipboard keeps the transcript and recovery stays.
            setStatus("The field changed before I could verify the paste. Check the text and clipboard before trying again or restoring the previous clipboard.",
                      outcome: .unverified, detail: "verify:\(reason):read")
        case .targetChanged:
            setStatus(focusChanged, outcome: .failure(.insertionTargetChanged),
                      detail: "verify:\(reason)" + (provider.hasBeenRead ? ":read" : "") + (sameApp ? "" : ":app"))
        }
    }

    /// Anchors the edit watch on `landed`, the text a paste left in `field`, whose value is now `value`; `forwarded`
    /// when the app moved it there from the field it was pasted in. An app that dropped spaces may have dropped part of
    /// a restored full stop's, and then nothing is watched.
    private func anchorLanded(_ landed: (text: String, range: NSRange), in value: String, field: FocusedText, forwarded: Bool = false,
                              text: String, lead: Int, quirks: AppInsertionQuirks) {
        guard landed.text.hasPrefix((text as NSString).substring(to: lead)) else { return }
        lastAnchor = anchor(target: field, expected: value, selection: NSRange(location: landed.range.location, length: 0),
                            text: landed.text, lead: lead, quirks: quirks, forwarded: forwarded)
        // A forwarded paste that is all the field holds went into an empty field; emptied again, it reads as a line break.
        if forwarded, landed.range.length == (value as NSString).length { lastAnchor?.normalizesEmptyLineBreak = quirks.emptyEditorLineBreak }
    }

    /// A page with focus, as after selecting text in a T3 Code reply, can move a paste into one of its fields. Confirms
    /// the paste there when the app read it and the field it focused holds the only copy.
    private func confirmForwardedPaste(_ text: String, lead: Int, from page: FocusedText, provider: TranscriptDataProvider, ownedCount: Int,
                                       snapshot: ClipboardSnapshot, quirks: AppInsertionQuirks) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while ProcessInfo.processInfo.systemUptime < deadline, !Task.isCancelled, pasteboard.changeCount == ownedCount,
              AXIsProcessTrusted(), !SecureInput.guards(page.pid) {
            if provider.hasBeenRead, let field = FocusedText.capture(timeout: 0.05), field.pid == page.pid, !field.secure,
               !CFEqual(field.element, page.element), let value = field.value,
               let landed = InsertionPolicy.forwardedPaste(of: text, in: value) {
                anchorLanded(landed, in: value, field: field, forwarded: true, text: text, lead: lead, quirks: quirks)
                finishVerifiedPaste(restoring: snapshot, ownedCount: ownedCount)
                return true
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    private func finishVerifiedPaste(restoring snapshot: ClipboardSnapshot, ownedCount: Int) {
        // Confirming the paste reads the target, which can take a while; anything copied meanwhile is newer than the snapshot.
        guard pasteboard.changeCount == ownedCount else {
            setStatus("Paste verified in the focused app · another app changed the clipboard, so it was left alone", outcome: .success)
            return
        }
        if restoreSnapshot(snapshot) {
            setStatus("Paste verified in the focused app · clipboard restored", outcome: .success)
        } else {
            setStatus("I verified the paste. Try Restore Previous Clipboard to get your clipboard back.",
                      outcome: insertingCommand ? .replacedWithClipboardRecovery : .failure(.insertionClipboardBusy),
                      detail: "restore:failed")
        }
    }

    @discardableResult
    private func restoreSnapshot(_ snapshot: ClipboardSnapshot) -> Bool {
        guard snapshot.restore(to: pasteboard) else {
            unverifiedChangeCount = pasteboard.changeCount
            return false
        }
        recovery = nil
        hasRecoveryClipboard = false
        unverifiedChangeCount = nil
        providers.removeAll()
        return true
    }

    private func readyToPaste() {
        if pastingFromHistory {
            setStatus("The field changed. Choose the text again in History.", outcome: .failure(.insertionTargetChanged))
            return
        }
        setStatus("Ready to paste. Focus a text field and use Paste Last Dictation.", outcome: .readyToPaste)
    }

    /// This also runs after edits. Only the pre-write checks can require the original value and selection.
    private func isSafe(_ target: FocusedText, background: Bool, quirks: AppInsertionQuirks, valueInsertion: Bool = false) -> Bool {
        safety(target, background: background, quirks: quirks, valueInsertion: valueInsertion) == .safe
    }

    /// `unsafe` says why, in a word the development log can carry; `focusUnreadable`: everything else held, but the
    /// app didn't say in time where its focus is.
    private enum Safety: Equatable { case safe, unsafe(String), focusUnreadable }

    private func safety(_ target: FocusedText, background: Bool, quirks: AppInsertionQuirks,
                        valueInsertion: Bool = false, beforeWrite: Bool = false) -> Safety {
        let result = check(target, background: background, quirks: quirks, valueInsertion: valueInsertion, beforeWrite: beforeWrite)
        switch result {
        case .safe: unsafeReason = nil
        case .unsafe(let reason): unsafeReason = reason
        case .focusUnreadable: unsafeReason = "focus=unreadable"
        }
        return result
    }

    private func check(_ target: FocusedText, background: Bool, quirks: AppInsertionQuirks,
                       valueInsertion: Bool, beforeWrite: Bool) -> Safety {
        if Task.isCancelled { return .unsafe("cancelled") }
        if !AXIsProcessTrusted() { return .unsafe("untrusted") }
        if SecureInput.guards(target.pid) { return .unsafe("secureInput") }
        guard let app = NSRunningApplication(processIdentifier: target.pid), !app.isTerminated else { return .unsafe("quit") }
        if target.applicationFallback { return !background && target.isStillFocused() ? .safe : .unsafe("focus=elsewhere") }
        let fresh = FocusedText.read(pid: target.pid, element: target.element)
        seenField = fresh.shape(domClass: seenClasses)
        if fresh.secure { return .unsafe("secure") }
        if beforeWrite {
            guard matchesText(fresh.value, target.value), fresh.selection == target.selection else { return .unsafe("value") }
            if pastingFromHistory, !fresh.hasEditableRange { return .unsafe("context") }
        }
        guard target.hasSameContext(as: fresh) else { return .unsafe("context") }
        guard target.window == nil || target.hasLiveWindow else { return .unsafe("window") }
        if !background {
            switch target.focus() {
            case .here: return .safe
            case .elsewhere: return .unsafe("focus=elsewhere")
            case .unreadable: return .focusUnreadable
            }
        }
        guard target.hasLiveWindow else { return .unsafe("window") }
        guard fresh.value != nil, fresh.selection != nil else { return .unsafe("unreadable") }
        return valueInsertion || !quirks.preferPaste || target.isApplicationFocused() ? .safe : .unsafe("focus=app")
    }

    private func pasteTargetIsUnchanged(_ target: FocusedText) async -> Bool {
        if insertingCommand {
            return await target.commandTargetUnchanged()
        }
        guard target.isStillFocused() else { return false }
        if target.applicationFallback { return true }
        let fresh = FocusedText.read(pid: target.pid, element: target.element)
        guard target.hasSameContext(as: fresh), matchesText(fresh.value, target.value), fresh.selection == target.selection,
              target.window == nil || target.hasLiveWindow else { return false }
        // AX reads can block while focus moves. Check the field and frontmost process after them.
        return !pastingFromHistory || (fresh.hasEditableRange && target.isStillFocused())
    }

    func restorePreviousClipboard() {
        guard !busy, let recovery else { return }
        if restoreSnapshot(recovery) {
            setStatus("Previous clipboard restored by your request", outcome: .success)
        } else {
            setStatus("Clipboard restore failed; recovery remains available", outcome: .failure(.insertionClipboardBusy))
        }
    }

    /// Once the update installer is running, as Quit Anyway does: the clipboard is left alone, so a transcript still on
    /// it survives the relaunch (`shutdown` keeps it), and the recovery copy of what was copied before is let go.
    /// Ownership stays recorded so `shutdown` can still keep the transcript.
    func releaseRecoveryForRelaunch() {
        // Settle the transcript now, as `shutdown` would, in case shutdown runs out of time before it gets there.
        if unverifiedChangeCount == pasteboard.changeCount { _ = pasteboard.string(forType: .string) }
        recovery = nil
        hasRecoveryClipboard = false
    }

    func shutdown() {
        if unverifiedChangeCount == pasteboard.changeCount {
            // Materialize promised text before the provider process exits; this never restores recovery.
            _ = pasteboard.string(forType: .string)
        }
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver); self.activationObserver = nil }
        unregisterPasteHotkey()
        if let carbonHandler { RemoveEventHandler(carbonHandler); self.carbonHandler = nil }
    }

    /// Consume the anchor from the latest verified insertion, if any.
    func takeLastAnchor() -> InsertionAnchor? {
        defer { lastAnchor = nil }
        return lastAnchor
    }

    /// The watcher anchor for a verified insertion: the target element plus the
    /// expected value split around the inserted span (UTF-16, like the AX ranges).
    /// A leading space or restored full stop `lead` units long counts with the text before the span.
    private func anchor(target: FocusedText, expected: String, selection: NSRange, text: String, lead: Int,
                        quirks: AppInsertionQuirks, forwarded: Bool = false) -> InsertionAnchor? {
        guard watchEdits, !quirks.credentialManager, !quirks.remoteDesktop,
              let span = InsertionPolicy.span(of: text, at: selection.location, lead: lead, in: expected) else { return nil }
        return InsertionAnchor(pid: target.pid, element: target.element,
                               prefix: span.prefix,
                               inserted: span.dictated,
                               suffix: span.suffix,
                               restored: (text as NSString).substring(to: min(lead, (text as NSString).length)),
                               replacement: forwarded ? nil : EditObservation.Replacement(before: target.value, expected: expected, inserted: text),
                               normalizesEmptyLineBreak: quirks.emptyEditorLineBreak && target.value == "\n"
                                   && selection == NSRange(location: 0, length: 0))
    }

    /// Saves the clipboard while a dictation is still being prepared, so the paste only rereads it if it changed.
    func prepareClipboard() {
        let count = pasteboard.changeCount
        guard !busy, unverifiedChangeCount != count else { prepared = nil; return }
        prepared = ClipboardSnapshot(pasteboard: pasteboard).map { (count, $0) }
    }

    private func clipboardToPreserve() -> ClipboardSnapshot? {
        defer { prepared = nil }
        if unverifiedChangeCount == pasteboard.changeCount, let recovery { return recovery }
        if let prepared, prepared.changeCount == pasteboard.changeCount { return prepared.snapshot }
        return ClipboardSnapshot(pasteboard: pasteboard)
    }

    private func sendPaste(code: CGKeyCode, target: FocusedText, quirks: AppInsertionQuirks) async -> Bool {
        guard let source = CGEventSource(stateID: .privateState),
              let commandDown = CGEvent(keyboardEventSource: source, virtualKey: 55, keyDown: true),
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false),
              let commandUp = CGEvent(keyboardEventSource: source, virtualKey: 55, keyDown: false) else { return false }
        // The target was checked just before the clipboard was written; it is checked again after the hold, before V.
        guard pasteboard.changeCount == unverifiedChangeCount else { return false }
        for event in [commandDown, keyDown, keyUp, commandUp] { event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag) }
        commandDown.flags = .maskCommand
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        commandUp.flags = []
        commandDown.post(tap: .cghidEventTap)
        // Key-up must always be sent, including cancellation/focus loss, so Command cannot stick.
        defer { commandUp.post(tap: .cghidEventTap) }
        // V carries the Command flag itself; the brief hold only orders the modifier first. Remote desktop
        // clients forward keys over the network and get longer.
        try? await Task.sleep(for: .milliseconds(quirks.remoteDesktop ? 100 : 15))
        guard !Task.isCancelled, await pasteTargetIsUnchanged(target), !SecureInput.guards(target.pid),
              pasteboard.changeCount == unverifiedChangeCount, !Task.isCancelled, commandAllowed?() != false else { return false }
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        return true
    }

    private func unregisterPasteHotkey() {
        pasteHold?.cancel()
        pasteHold = nil
        pasteShortcut = PasteShortcut()
        if let pasteHotkey { UnregisterEventHotKey(pasteHotkey); self.pasteHotkey = nil }
    }

    private func pasteKey(pressed: Bool, time: TimeInterval) {
        guard !shortcutsSuspended, pasteHotkey != nil, let code = pasteBinding?.keyCode else { return }
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        if pressed {
            guard pasteShortcut.press(at: time, pid: pid) else { return }
            pasteHold = Task { @MainActor [weak self] in
                let remaining = time + PasteShortcut.holdDuration - GetCurrentEventTime()
                if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
                // A release may already be queued. Its timestamp decides whether that was a tap.
                guard !Task.isCancelled, let self,
                      CGEventSource.keyState(.combinedSessionState, key: code) else { return }
                let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
                if let action = self.pasteShortcut.hold(pid: front) { self.onPasteRequested?(action) }
            }
        } else {
            pasteHold?.cancel()
            pasteHold = nil
            if let action = pasteShortcut.release(at: time, pid: pid) { onPasteRequested?(action) }
        }
    }

    /// The recorder resumes the old shortcut before we try the replacement. Keep it until Carbon accepts the new one.
    func setPasteBinding(_ key: HotkeyShortcut) -> String? {
        guard key.supportsPaste else { return "Use a function key or a key with ⌃, ⌥ or ⌘." }
        if let issue = key.reservedConflict(keyFor: KeyboardLayout.keyCode) { return issue }
        if registerShortcuts {
            guard !shortcutsSuspended, carbonHandler != nil else { return "I can’t change the shortcut right now." }
            if pasteHotkey == nil || pasteBinding?.conflicts(with: key) != true {
                guard bindPasteKey(key) else { return "That shortcut is already in use. Choose another." }
            }
        }
        customPasteKey = Self.defaultPasteBinding?.conflicts(with: key) == true ? nil : key
        if let customPasteKey { defaults.set(try? JSONEncoder().encode(customPasteKey), forKey: Self.pastePreference) }
        else { defaults.removeObject(forKey: Self.pastePreference) }
        return nil
    }

    private func bindPasteKey(_ key: HotkeyShortcut) -> Bool {
        guard let code = key.keyCode else { return false }
        let id = pasteID &+ 1
        var replacement: EventHotKeyRef?
        guard RegisterEventHotKey(UInt32(code), key.carbonModifiers, EventHotKeyID(signature: 0x474F4250, id: id),
                                  GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &replacement) == noErr else { return false }
        unregisterPasteHotkey()
        pasteHotkey = replacement
        pasteID = id
        if shortcutFailure != nil { shortcutFailure = nil }
        if outcome == .failure(.pasteShortcutUnavailable) { setStatus("Ready to insert your dictation", outcome: .idle) }
        return true
    }

    func suspendPaste() {
        shortcutsSuspended = true
        unregisterPasteHotkey()
    }

    func resumePaste(after talk: HotkeyShortcut) {
        shortcutsSuspended = false
        guard registerShortcuts, pasteHotkey == nil else { return }
        let unchangedFailure = shortcutFailure == .pasteShortcutUnavailable
        func fail(_ message: String) {
            guard !unchangedFailure else { return }
            shortcutFailure = .pasteShortcutUnavailable
            setStatus(message, outcome: .failure(.pasteShortcutUnavailable))
        }
        var events = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                      EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let callback: EventHandlerUPP = { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == 0x474F4250 else { return OSStatus(eventNotHandledErr) }
            let service = Unmanaged<TextInsertionService>.fromOpaque(context).takeUnretainedValue()
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            let time = GetEventTime(event)
            let binding = id.id
            MainActor.assumeIsolated {
                if service.pasteID == binding { service.pasteKey(pressed: pressed, time: time) }
            }
            return noErr
        }
        if carbonHandler == nil {
            let handlerResult = InstallEventHandler(GetApplicationEventTarget(), callback, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), &carbonHandler)
            guard handlerResult == noErr else { fail("Paste-last shortcut unavailable (\(handlerResult))"); return }
        }
        guard let key = pasteBinding else { fail("Could not find V on this keyboard layout."); return }
        if talk.overlapsPaste(key, custom: customPasteKey != nil) { fail("The talk key uses this shortcut. Choose another in General."); return }
        if let issue = key.reservedConflict(keyFor: KeyboardLayout.keyCode) { fail(issue); return }
        if !bindPasteKey(key) { fail("Paste Last Dictation shortcut unavailable. Choose another in General.") }
    }

    /// `detail`: which step ended a failed or unconfirmed insertion and why, for the development log; fixed words and
    /// numbers only, never text.
    private func setStatus(_ message: String, outcome: InsertionOutcome, unverifiable: Bool = false, detail: String? = nil) {
        status = message
        self.outcome = outcome
        self.unverifiable = unverifiable
        switch outcome {
        case .failure, .unverified: failureDetail = detail; failureField = seenField
        default: failureDetail = nil; failureField = nil
        }
    }
}

extension DevelopmentDetails {
    /// Why an insertion that didn't succeed ended, and the field it ended at.
    @MainActor mutating func insertion(_ service: TextInsertionService) {
        insertionDetail = service.failureDetail
        if service.failureField != nil { field(service.failureField) }
    }
}

struct AppInsertionQuirks {
    var preferPaste = false
    var remoteDesktop = false
    var emptyEditorLineBreak = false
    /// Never watch edits or read text in credential managers, even outside their secure fields.
    var credentialManager = false
    var electron = false
    /// VS Code and its forks can switch to screen reader mode when an assistive app turns on their tree.
    var codeEditor = false

    /// Electron builds its web accessibility tree only for assistive apps that ask for it.
    var requestsAccessibilityTree: Bool { electron && !codeEditor && !credentialManager }

    static func forBundle(_ bundle: String, at url: URL? = nil) -> Self {
        let pasteOnly: Set<String> = ["com.apple.Terminal", "com.mitchellh.ghostty", "com.google.Chrome",
                                      "company.thebrowser.Browser", "company.thebrowser.dia", "com.t3tools.t3code"]
        // Electron editors report Accessibility text writes as applied without changing the text.
        let electron = url.map(InsertionPolicy.isElectronApp(at:)) ?? false
        let remote: Set<String> = ["com.microsoft.rdc.macos", "com.realvnc.vncviewer", "com.teamviewer.TeamViewer", "com.anydesk.AnyDesk"]
        let credentialManagers: Set<String> = ["com.apple.Passwords", "com.1password.1password", "com.agilebits.onepassword7",
                                               "com.bitwarden.desktop", "com.dashlane.Dashlane",
                                               "org.keepassxc.KeePassXC", "com.lastpass.LastPass"]
        let codeEditors: Set<String> = ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.vscodium",
                                        "com.todesktop.230313mzl4w4u92", "com.exafunction.windsurf", "dev.kiro.desktop", "com.google.antigravity"]
        return Self(preferPaste: electron || pasteOnly.contains(bundle) || remote.contains(bundle),
                    remoteDesktop: remote.contains(bundle),
                    emptyEditorLineBreak: electron || bundle == "com.t3tools.t3code",
                    credentialManager: credentialManagers.contains(bundle),
                    electron: electron, codeEditor: codeEditors.contains(bundle))
    }
}
