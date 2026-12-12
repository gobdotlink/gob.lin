import AppKit
@preconcurrency import ApplicationServices
@preconcurrency import Carbon
import GoblinCore

/// Where a verified insertion landed: the target element plus the expected
/// field value split around the inserted span.
struct InsertionAnchor {
    var pid: pid_t
    var element: AXUIElement
    var prefix: String
    var inserted: String
    var suffix: String
    /// A leading space or restored full stop typed with the dictation at the end of `prefix`; see `EditObservation.evaluate`.
    var restored = ""
    var replacement: EditObservation.Replacement?
    var normalizesEmptyLineBreak = false
}

struct EditObservationResult {
    var entryID: UUID
    var outcome: EditOutcome
    var editDistance: Int?
    var maximumEditDistance: Int?
    /// Present only for the `edited` outcome.
    var editedText: String?
}

/// Watches one pasted span for up to 30 seconds after a verified insertion.
/// Polls the anchored element's value twice a second — value-change
/// notifications are too app-dependent to trust — and reports how far the
/// span drifted. Read-only: never writes accessibility attributes, never
/// touches the pasteboard, and ends the moment focus or security context
/// changes. A new session finalizes the previous one.
@MainActor
final class PostPasteWatcher {
    private struct Session {
        var id = UUID()
        var entryID: UUID
        var anchor: InsertionAnchor
        var completion: (EditObservationResult) -> Void
        var deadline: TimeInterval
        var lastSampleAt: TimeInterval?
        var lastRegion: String?
        var lastDistance: Int?
        var maximumDistance = 0
        var regionDeleted = false
        var finishing = false
        /// The last left click with no key typed since: a span emptied soon after was sent with a Send button.
        var clickedAt: TimeInterval?
    }

    private var session: Session?
    private var task: Task<Void, Never>?
    private var keyMonitor: Any?
    private var clickMonitor: Any?

    /// Start watching the span pasted into `anchor`. Finalizes any running
    /// session first, so there is never more than one watched span.
    func start(entryID: UUID, anchor: InsertionAnchor, completion: @escaping (EditObservationResult) -> Void) {
        finish(report: true)
        let session = Session(entryID: entryID, anchor: anchor, completion: completion,
                              deadline: ProcessInfo.processInfo.systemUptime + 30)
        self.session = session
        installKeyMonitor(sessionID: session.id)
        installClickMonitor(sessionID: session.id)
        let id = session.id
        task = Task { @MainActor [weak self] in
            while let self, self.session?.id == id {
                try? await Task.sleep(for: .milliseconds(500))
                guard self.session?.id == id, !Task.isCancelled else { return }
                if ProcessInfo.processInfo.systemUptime >= (self.session?.deadline ?? 0) {
                    self.finish(report: true)
                    return
                }
                if !self.sampleOnce(sessionID: id) { return }
            }
        }
    }

    /// Discard the running session without reporting (shutdown, setting off).
    func cancel() {
        finish(report: false)
    }

    /// Report before another dictation or insertion changes the target.
    func finish() {
        finish(report: true)
    }

    // MARK: - Sampling

    /// Returns false when the session ended inside this sample.
    /// Preserving samples, taken on a submit key or a click, may see a field
    /// already cleared by submission; they keep the previous observation when
    /// the span is gone and never end the session.
    private func sampleOnce(sessionID: UUID, preserving: Bool = false) -> Bool {
        guard var current = session, current.id == sessionID else { return false }
        guard !SecureInput.guards(current.anchor.pid) else {
            if preserving { return true }
            finish(report: true); return false
        }
        let probe = FocusedText.read(pid: current.anchor.pid, element: current.anchor.element)
        guard !probe.secure, let value = probe.value, probe.isStillFocused() else {
            if preserving { return true }
            finish(report: true); return false
        }
        let observedValue = current.anchor.normalizesEmptyLineBreak && value == "\n" ? "" : value
        switch EditObservation.evaluate(prefix: current.anchor.prefix, inserted: current.anchor.inserted,
                                        suffix: current.anchor.suffix, current: observedValue, restored: current.anchor.restored,
                                        replacement: current.anchor.replacement) {
        case .region(let text, let distance):
            current.lastRegion = text
            current.lastDistance = distance
            current.maximumDistance = max(current.maximumDistance, distance)
            current.lastSampleAt = ProcessInfo.processInfo.systemUptime
            session = current
            return true
        case .deleted:
            // Sent with a Send button, seen by the click's own sample or a later poll: what the field held before it
            // emptied is the outcome. Ending now keeps a follow-up typed into the empty field from counting as an edit.
            if EditObservation.submittedByClick(clickedAt: current.clickedAt, deletedAt: ProcessInfo.processInfo.systemUptime) {
                finish(report: true)
                return false
            }
            if preserving { return true }
            current.regionDeleted = true
            current.lastDistance = current.anchor.inserted.count
            current.maximumDistance = max(current.maximumDistance, current.anchor.inserted.count)
            current.lastSampleAt = ProcessInfo.processInfo.systemUptime
            session = current
            finish(report: true)
            return false
        case .anchorLost, .tooLong:
            if preserving { return true }
            finish(report: true)
            return false
        }
    }

    // MARK: - Finishing

    private func finish(report: Bool) {
        guard let finished = session else { return }
        session = nil
        task?.cancel()
        task = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        guard report else { return }
        let fresh = finished.lastSampleAt.map { ProcessInfo.processInfo.systemUptime - $0 <= 1.5 } ?? false
        let outcome = EditObservation.classify(finalDistance: finished.lastDistance,
                                               maximumDistance: finished.lastDistance == nil ? nil : finished.maximumDistance,
                                               insertedCount: finished.anchor.inserted.count,
                                               regionDeleted: finished.regionDeleted, fresh: fresh)
        finished.completion(EditObservationResult(
            entryID: finished.entryID, outcome: outcome,
            editDistance: outcome == .unobservable ? nil : finished.lastDistance,
            maximumEditDistance: outcome == .unobservable ? nil : finished.maximumDistance,
            editedText: outcome == .edited ? finished.lastRegion : nil))
    }

    /// Keys that mean the user has moved on from the pasted span: submitting,
    /// leaving the field or pasting over it. Undo stays observable by polling.
    /// Take one last sample, preserving text already cleared by submission.
    private func installKeyMonitor(sessionID: UUID) {
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let exits = [36, 76, 48, 53].contains(Int(event.keyCode))
                || (event.modifierFlags.contains(.command)
                    && event.charactersIgnoringModifiers?.lowercased() == "v")
            guard exits else {
                // Typed after a click, so a deletion that follows is the user's, not a Send button's.
                Task { @MainActor [weak self] in
                    guard let self, self.session?.id == sessionID else { return }
                    self.session?.clickedAt = nil
                }
                return
            }
            Task { @MainActor [weak self] in
                guard let self, self.session?.id == sessionID, !(self.session?.finishing ?? true) else { return }
                self.session?.finishing = true
                _ = self.sampleOnce(sessionID: sessionID, preserving: true)
                if self.session?.id == sessionID { self.finish(report: true) }
            }
        }
    }

    /// A left click may be the Send button, which empties the field without a
    /// submit key. Note when it came and sample right away, while the field
    /// usually still holds the sent text; the session keeps running, since a
    /// click is also how a word gets selected to fix it.
    private func installClickMonitor(sessionID: UUID) {
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.session?.id == sessionID, !(self.session?.finishing ?? true) else { return }
                self.session?.clickedAt = ProcessInfo.processInfo.systemUptime
                _ = self.sampleOnce(sessionID: sessionID, preserving: true)
            }
        }
    }
}
