import AppKit
import GoblinMeetings
import SwiftUI

/// Clicks and keys the page would otherwise never hear about. AppKit's text field keeps the mouse to itself while words
/// can be selected in it, so a tap on a paragraph never reaches its row; and after a click on text or on empty page the
/// keyboard is with an AppKit view, where SwiftUI's key presses don't go. It sits behind the page and only looks.
struct RecordingInput: NSViewRepresentable {
    let page: RecordingPage

    func makeNSView(context: Context) -> Watcher { Watcher(page) }
    func updateNSView(_ view: Watcher, context: Context) {}

    final class Watcher: NSView {
        private let page: RecordingPage
        private var monitor: Any?
        private var click: Task<Void, Never>?

        init(_ page: RecordingPage) {
            self.page = page
            super.init(frame: .zero)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return click?.cancel() ?? () }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { [weak self] event in
                let number = event.windowNumber, isKey = event.type == .keyDown
                let code = isKey ? event.keyCode : 0, clicks = isKey ? 0 : event.clickCount
                let plain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty, point = event.locationInWindow
                let handled = MainActor.assumeIsolated {
                    guard let self, let window = self.window, window.windowNumber == number else { return false }
                    if isKey {
                        // Space or ⌥Space is about to pause, and a click still waiting would start it again.
                        if code == 49, self.page.player.playing { self.click?.cancel() }
                        return plain && self.pressed(code, in: window)
                    }
                    self.clicked(point, clicks, plain: plain, in: window)
                    return false
                }
                return handled ? nil : event
            }
        }

        /// Plays from the paragraph clicked, unless the click turns out to select words: a drag, a second click, or one
        /// that only puts a selection away.
        private func clicked(_ point: NSPoint, _ clicks: Int, plain: Bool, in window: NSWindow) {
            click?.cancel()
            // A click beside the title is done with renaming it. AppKit would leave the keyboard there.
            if page.renaming != nil, let title = window.firstResponder as? NSTextView, !title.bounds.contains(title.convert(point, from: nil)) {
                window.makeFirstResponder(nil)
            }
            guard clicks == 1, plain, page.original == .here, !hasSelection(window),
                  // On words, not on something lying over them.
                  let hit = window.contentView?.superview?.hitTest(point), hit is NSTextField || hit is NSTextView,
                  let start = RecordingLineMark.start(at: point, in: window.contentView) else { return }
            click = Task { [page, weak window] in
                let stayed = await Self.letGo(near: point)
                guard !Task.isCancelled, let window else { return }
                if let text = window.firstResponder as? NSTextView, text.selectedRange().length > 0 {
                    // Dragged over. A quick tap in place can be over before AppKit starts following it, which then selects
                    // the rest of the paragraph: nobody asked for that.
                    guard stayed else { return }
                    text.setSelectedRange(NSRange(location: text.selectedRange().location, length: 0))
                }
                try? await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
                if !Task.isCancelled { page.play(from: start, lead: 0, inScript: true) }
            }
        }

        /// Waits until AppKit has stopped following the mouse, which is when the default mode comes back, and says whether
        /// the button was let go where it went down. The last event is still the one that let go.
        private static func letGo(near point: NSPoint) async -> Bool {
            await withCheckedContinuation { waiting in
                RunLoop.main.perform(inModes: [.default]) {
                    MainActor.assumeIsolated {
                        let up = NSApp.currentEvent, at = up?.locationInWindow ?? .zero
                        waiting.resume(returning: up?.type == .leftMouseUp && up?.clickCount == 1 && hypot(at.x - point.x, at.y - point.y) < 4)
                    }
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
        }

        private func hasSelection(_ window: NSWindow) -> Bool {
            (window.firstResponder as? NSTextView).map { $0.selectedRange().length > 0 } ?? false
        }

        /// Space and the arrows, while the keyboard is with text that can't be typed in, or with nothing. A focused
        /// control or field, the video, and a picture under the pointer (Quick Look) keep theirs.
        private func pressed(_ code: UInt16, in window: NSWindow) -> Bool {
            guard page.original == .here else { return false }
            switch window.firstResponder {
            case let text as NSTextView where !text.isEditable && holds(text): break
            case let anchor as QuickLookAnchor.AnchorView where holds(anchor): break
            case let responder where responder === window: break
            default: return false
            }
            switch code {
            case 49 where page.preview.hovered == nil: page.togglePlay()
            case 123: page.player.skip(-5)
            case 124: page.player.skip(5)
            default: return false
            }
            return true
        }

        private func holds(_ view: NSView) -> Bool { convert(bounds, to: nil).intersects(view.convert(view.bounds, to: nil)) }
    }
}

/// Lies behind a paragraph's words and says where they start, so a click finds its paragraph by where it landed.
struct RecordingLineMark: NSViewRepresentable {
    let start: Double

    func makeNSView(context: Context) -> Mark { Mark() }
    func updateNSView(_ view: Mark, context: Context) { view.start = start }

    final class Mark: NSView {
        var start = 0.0
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    /// Only the rows near the ones on screen exist, so there are a few dozen views to look through.
    @MainActor static func start(at point: NSPoint, in view: NSView?) -> Double? {
        guard let view, !view.isHidden else { return nil }
        if let mark = view as? Mark { return mark.bounds.contains(mark.convert(point, from: nil)) ? mark.start : nil }
        for child in view.subviews { if let start = start(at: point, in: child) { return start } }
        return nil
    }
}
