import AppKit
import Foundation
import GoblinCore
@testable import GoblinApp

@main
struct OriginalFieldCheck {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        GoblinBrand.registerFonts()
        let foreground = NSWindow(contentRect: NSRect(x: 720, y: 300, width: 400, height: 220),
            styleMask: [.titled], backing: .buffered, defer: false)
        foreground.title = "Foreground app stays here"
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 220))
        editor.string = "Foreground draft must stay untouched."
        foreground.contentView = editor
        Task { @MainActor in
            let root = Bundle.main.bundleURL.deletingLastPathComponent()
            let suite = "app.goblin.original-field-check." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defaults.set(false, forKey: "goblin.trailingSpace")
            let service = TextInsertionService(defaults: defaults, registerShortcuts: false)
            let overlay = OverlayController()
            func processed(_ text: String) -> TranscriptProcessingResult {
                TranscriptProcessingResult(rawText: text, finalText: text, tone: .formal, polished: false)
            }
            var report: [String: Any] = [:]
            do {
                guard AXIsProcessTrusted() else { throw Failure("Signed probe has no Accessibility permission") }
                guard let target = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "app.goblin.original-field-target" }) else {
                    throw Failure("Isolated target is missing")
                }
                defer { target.terminate() }
                foreground.makeKeyAndOrderFront(nil)
                app.activate(ignoringOtherApps: true)
                try await wait("probe activation") { NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() }
                target.activate(options: [.activateIgnoringOtherApps])
                try await wait("target activation") { NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier }
                let started = ContinuousClock.now
                try require(service.destination == .originalField, "Fresh preferences changed the original-field default")
                let session = DictationSession(destination: service.destination)
                service.destination = .currentField
                let reopened = TextInsertionService(defaults: defaults, registerShortcuts: false)
                try require(reopened.destination == .currentField, "Destination preference was not saved")
                reopened.shutdown()
                report["captureMilliseconds"] = Double(started.duration(to: .now).components.attoseconds) / 1e15
                guard let original = session.originalText, original.value == "left 🧌 right", original.supportsDirectInsertion else {
                    throw Failure("Original native editor was not captured as writable: \(String(describing: session.originalText))")
                }
                let fields = descendants(AXUIElementCreateApplication(target.processIdentifier))
                guard let pasteOnly = fields["paste-only"], let unconfirmed = fields["unconfirmed"], let valueOnly = fields["value-only"] else { throw Failure("Target fields missing") }
                var movedSelection = CFRange(location: 0, length: 4)
                try set(original.element, kAXSelectedTextRangeAttribute, AXValueCreate(.cfRange, &movedSelection)!)
                try set(pasteOnly, kAXFocusedAttribute, kCFBooleanTrue)
                foreground.makeKeyAndOrderFront(nil)
                foreground.makeFirstResponder(editor)
                app.activate(ignoringOtherApps: true)
                try await wait("background delivery foreground") { NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() }
                let clipboardCount = NSPasteboard.general.changeCount
                _ = await service.insert(processed("replacement"), into: original)
                try require(service.outcome == .success, "Background insertion failed: " + service.status)
                try require(FocusedText.read(pid: original.pid, element: original.element).value == "left replacement right", "Wrong original selection")
                try require(FocusedText.read(pid: original.pid, element: pasteOnly).value == "draft", "Other field changed")
                try require(NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() && editor.string == "Foreground draft must stay untouched.", "Background insertion stole focus or typed into the foreground")
                try require(NSPasteboard.general.changeCount == clipboardCount, "Background insertion touched the clipboard")
                report["backgroundOriginalField"] = true

                let empty = FocusedText.read(pid: original.pid, element: valueOnly)
                try require(empty.supportsValueInsertion && !empty.supportsDirectInsertion, "Value-only fixture exposes the wrong write capabilities")
                _ = await service.insert(processed("value 🧌"), into: empty)
                let valueInserted = FocusedText.read(pid: original.pid, element: valueOnly)
                try require(service.outcome == .success && valueInserted.value == "value 🧌" && valueInserted.selection == NSRange(location: "value 🧌".utf16.count, length: 0), "Empty background value insertion or caret failed: " + service.status)
                try require(NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() && NSPasteboard.general.changeCount == clipboardCount, "Value insertion changed foreground or clipboard")
                _ = await service.insert(processed("must not replace the draft"), into: empty)
                try require(service.outcome == .readyToPaste && FocusedText.read(pid: original.pid, element: valueOnly).value == "value 🧌", "Value insertion replaced a nonempty draft")
                report["emptyValueInsertionAndDraftProtection"] = true

                var currentCaret = CFRange(location: "left replacement right".utf16.count, length: 0)
                try set(original.element, kAXSelectedTextRangeAttribute, AXValueCreate(.cfRange, &currentCaret)!)
                _ = await service.insert(processed(" end"), into: original)
                let changedValue = FocusedText.read(pid: original.pid, element: original.element).value
                try require(service.outcome == .success && changedValue == "left replacement right end", "Changed field reused a stale selection")
                let cancelled = Task { @MainActor in _ = await service.insert(processed("cancelled"), into: original) }
                cancelled.cancel()
                await cancelled.value
                try require(service.outcome != .success && FocusedText.read(pid: original.pid, element: original.element).value == changedValue,
                            "Cancelled insertion reused a previous success or changed text")
                report["selectionAndCancellation"] = true

                let model = AppModel(dataDirectory: root.appendingPathComponent(UUID().uuidString), defaults: defaults, servicesEnabled: false)
                await model.history.reload()
                foreground.makeKeyAndOrderFront(nil)
                app.activate()
                try await wait("original-field completion foreground") { NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() }
                session.overlayID = model.overlay.begin(onCancel: {})
                let audio = root.appendingPathComponent(UUID().uuidString + ".wav")
                try Data([0x52, 0x49, 0x46, 0x46]).write(to: audio)
                try await model.finishDictation(.init(rawText: " pipeline", finalText: " pipeline", tone: .formal, polished: false),
                    model: "fixture", audioURL: audio, duration: 1, timings: DictationTimings(), session: session)
                try require(model.insertion.outcome == .success && model.lastTranscript == " pipeline", "Recording completion did not use its original target")
                try require(model.history.entries.contains { $0.id == session.id && $0.targetApplicationName == target.localizedName && $0.processingWarning == nil },
                            "Completion lost the destination or saved a false warning")
                guard case .inserted(let delivery) = model.overlay.model.phase, delivery.application == target.localizedName else {
                    throw Failure("Verified completion did not name its destination")
                }
                try require(NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid(), "Completion activated the target app")
                report["appModelCompletionAndHistory"] = true

                let currentSession = DictationSession(target: nil, destination: model.insertion.destination)
                model.insertion.destination = .originalField
                target.activate()
                try await wait("current-field destination app") { NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier }
                try set(original.element, kAXFocusedAttribute, kCFBooleanTrue)
                try await wait("current-field destination editor") { FocusedText.capture().map { CFEqual($0.element, original.element) } ?? false }
                let beforeCurrent = FocusedText.read(pid: original.pid, element: original.element).value!
                var end = CFRange(location: beforeCurrent.utf16.count, length: 0)
                try set(original.element, kAXSelectedTextRangeAttribute, AXValueCreate(.cfRange, &end)!)
                currentSession.overlayID = model.overlay.begin(onCancel: {})
                let currentAudio = root.appendingPathComponent(UUID().uuidString + ".wav")
                try Data([0x52, 0x49, 0x46, 0x46]).write(to: currentAudio)
                try await model.finishDictation(.init(rawText: " current", finalText: " current", tone: .formal, polished: false),
                    model: "fixture", audioURL: currentAudio, duration: 1, timings: DictationTimings(), session: currentSession)
                try require(model.insertion.outcome == .success && FocusedText.read(pid: original.pid, element: original.element).value == beforeCurrent + " current",
                            "Current-field mode followed the start field or a setting changed mid-recording")
                try require(model.history.entries.contains { $0.id == currentSession.id && $0.targetBundleIdentifier == target.bundleIdentifier && $0.targetApplicationName == target.localizedName },
                            "Current-field History did not name the actual destination")
                guard case .inserted(let currentDelivery) = model.overlay.model.phase, currentDelivery.application == target.localizedName else {
                    throw Failure("Current-field notice did not name its destination")
                }
                try require(NSPasteboard.general.changeCount == clipboardCount && FocusedText.read(pid: original.pid, element: valueOnly).value == "value 🧌",
                            "Current-field insertion changed the clipboard or another editor")
                report["destinationPreferenceAndSessionSnapshot"] = true
                report["currentFieldCompletionAndHistory"] = true
                await model.shutdown()
                foreground.makeKeyAndOrderFront(nil)
                app.activate(ignoringOtherApps: true)
                try await wait("foreground after model fixture shutdown") { NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() }

                let unsupported = FocusedText.read(pid: original.pid, element: pasteOnly)
                _ = await service.insert(processed("must stay ready"), into: unsupported)
                try require(service.outcome == .readyToPaste && NSPasteboard.general.changeCount == clipboardCount, "Unsupported target did not preserve manual recovery")
                _ = await service.insert(processed("missing target"), into: nil)
                try require(service.outcome == .readyToPaste, "Missing target recaptured another field")
                var changedDocument = original
                changedDocument.document = "file:///a-different-document"
                _ = await service.insert(processed("stale document"), into: changedDocument)
                try require(service.outcome == .readyToPaste, "Changed document accepted insertion")
                var changedIdentity = original
                changedIdentity.identity[kAXDescriptionAttribute] = "A different destination"
                _ = await service.insert(processed("reused control"), into: changedIdentity)
                try require(service.outcome == .readyToPaste, "Reused control identity accepted insertion")
                report["unsupportedAndMissingTargets"] = true

                let ambiguous = FocusedText.read(pid: original.pid, element: unconfirmed)
                _ = await service.insert(processed("unconfirmed"), into: ambiguous)
                try require(service.outcome == .failure(.insertionNotAcknowledged), "Accepted no-op write claimed success")
                try require(NSPasteboard.general.changeCount == clipboardCount, "Ambiguous write attempted a duplicate paste")
                report["ambiguousWriteNotRetried"] = true

                let noticeForeground = NSWorkspace.shared.frontmostApplication?.processIdentifier
                let old = overlay.begin(onCancel: {})
                let current = overlay.begin(onCancel: {})
                overlay.update(.listening, committed: "New recording", session: current)
                overlay.showCompletion(.inserted(.init(application: "Original Field Target", words: 3, seconds: 0.2)), session: old)
                try require(overlay.model.phase == .listening, "Older result replaced a new recording")
                overlay.hide(session: current)
                try await wait("queued completion") { if case .inserted = overlay.model.phase { return true }; return false }
                try await Task.sleep(for: .milliseconds(700))
                try capture(overlay, to: root.appendingPathComponent("delivery-notice.png"))
                try require(NSWorkspace.shared.frontmostApplication?.processIdentifier == noticeForeground, "Delivery notice changed the foreground app")
                report["destinationNoticeQueuedWithoutFocusChange"] = true
                let oldRecovery = overlay.begin(onCancel: {})
                let newRecording = overlay.begin(onCancel: {})
                overlay.update(.listening, committed: "Newer transcript", session: newRecording)
                overlay.showCompletion(.readyToPaste(application: "Original Field Target"), session: oldRecovery)
                try require(overlay.model.phase == .listening, "Queued recovery replaced a new recording")
                overlay.showCompletion(.inserted(.init(application: "New destination", words: 2, seconds: 0.2)), session: newRecording)
                overlay.hide(session: newRecording)
                try await wait("queued recovery") { if case .readyToPaste = overlay.model.phase { return true }; return false }
                try require(overlay.model.phase == .readyToPaste(application: "Original Field Target", shortcut: false), "Queued recovery advertised Paste Last for an older transcript")
                try await Task.sleep(for: .milliseconds(250))
                try capture(overlay, to: root.appendingPathComponent("queued-recovery-notice.png"))
                report["queuedRecoveryUsesHistory"] = true
                let readyNotice = overlay.begin(onCancel: {})
                overlay.showCompletion(.readyToPaste(application: "Original Field Target"), session: readyNotice)
                try require(overlay.model.phase == .readyToPaste(application: "Original Field Target", shortcut: true), "Immediate recovery lost its Paste Last shortcut")
                try await Task.sleep(for: .milliseconds(250))
                try capture(overlay, to: root.appendingPathComponent("ready-notice.png"))
                overlay.shutdown()

                target.activate(options: [.activateIgnoringOtherApps])
                try await wait("manual recovery target") { NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier }
                try set(pasteOnly, kAXFocusedAttribute, kCFBooleanTrue)
                try await wait("manual recovery field") { FocusedText.capture().map { CFEqual($0.element, pasteOnly) } ?? false }
                await service.insert("manual")
                try require(service.outcome == .success, "Manual paste recovery failed: " + service.status)
                report["manualPasteRecovery"] = true

                guard let window = original.window, let close = attribute(window, kAXCloseButtonAttribute) else { throw Failure("Target close button missing") }
                try require(AXUIElementPerformAction(unsafeDowncast(close, to: AXUIElement.self), kAXPressAction as CFString) == .success, "Target did not close")
                app.activate(ignoringOtherApps: true)
                try await wait("closed target foreground") { NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() }
                _ = await service.insert(processed("closed target"), into: original)
                try require(service.outcome == .readyToPaste, "Closed target received text")
                report["closedWindowRejected"] = true
                if let slack = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.tinyspeck.slackmacgap" }) {
                    let axApp = AXUIElementCreateApplication(slack.processIdentifier)
                    AXUIElementSetMessagingTimeout(axApp, 0.05)
                    if let focused = attribute(axApp, kAXFocusedUIElementAttribute), CFGetTypeID(focused) == AXUIElementGetTypeID() {
                        let field = unsafeDowncast(focused, to: AXUIElement.self)
                        AXUIElementSetMessagingTimeout(field, 0.05)
                        var settable = DarwinBoolean(false)
                        report["slackFocusedRole"] = attribute(field, kAXRoleAttribute) as? String
                        report["slackSelectedTextWritable"] = AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute as CFString, &settable) == .success && settable.boolValue
                    }
                }
                report["passed"] = true
            } catch {
                report["passed"] = false
                report["error"] = String(describing: error)
                report["foregroundApp"] = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                report["foregroundPID"] = NSWorkspace.shared.frontmostApplication?.processIdentifier
                report["probePID"] = getpid()
            }
            try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("result.json"))
            overlay.shutdown()
            service.shutdown()
            defaults.removePersistentDomain(forName: suite)
            app.terminate(nil)
        }
        app.run()
    }

    @MainActor private static func descendants(_ element: AXUIElement, depth: Int = 0) -> [String: AXUIElement] {
        guard depth < 12 else { return [:] }
        var result: [String: AXUIElement] = [:]
        if let id = attribute(element, kAXIdentifierAttribute) as? String { result[id] = element }
        for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
            result.merge(descendants(child, depth: depth + 1), uniquingKeysWith: { first, _ in first })
        }
        return result
    }
    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
    private static func set(_ element: AXUIElement, _ name: String, _ value: CFTypeRef) throws {
        let result = AXUIElementSetAttributeValue(element, name as CFString, value)
        try require(result == .success, "Could not set \(name): \(result.rawValue)")
    }
    private static func require(_ condition: Bool, _ reason: String) throws { if !condition { throw Failure(reason) } }
    @MainActor private static func capture(_ overlay: OverlayController, to url: URL) throws {
        guard let view = NSApplication.shared.windows.first(where: { $0.title == "gob.lin Dictation" && $0.isVisible })?.contentView,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw Failure("Notice window missing") }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }
    @MainActor private static func wait(_ name: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            try require(ContinuousClock.now < deadline, "Timed out: \(name); foreground=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none")")
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    private struct Failure: Error { let reason: String; init(_ reason: String) { self.reason = reason } }
}
