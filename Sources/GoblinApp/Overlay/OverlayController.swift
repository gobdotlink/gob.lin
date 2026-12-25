import AppKit
@preconcurrency import ApplicationServices
import GoblinCore
import SwiftUI

/// What the overlay is showing. Errors carry the failure so the goblin can pick its face and words.
enum OverlayPhase: Equatable {
    case hidden, arming, listening, transcribing, polishing
    case inserted(OverlayResult)
    case commandSaved(UUID)
    case commandUnsaved(UUID)
    case readyToPaste(application: String?, shortcut: Bool = true)
    /// A treasure just found for the Hoard, at most one a day.
    case treasure(Treasure)
    /// Asks once whether a microphone seen for the first time should be used.
    case newMicrophone(name: String, uid: String)
    /// A word learned from the user's fix, offered with Add and Not Now.
    case termSuggestion(TermSuggestion)
    /// The confirmation after Add.
    case termAdded(TermSuggestion)
    /// After a take in an app with no profile yet: keep the profile gob.lin guessed, or choose one.
    case profileQuestion(ProfileQuestion)
    /// A call app took the mic: "Zoom is using your mic. Should I record this call?"
    case meetingOffer(MeetingOffer)
    /// A recording started without the Sidekick on screen: "Recording Weekly sync".
    case meetingRecording(title: String)
    /// Processing finished: "Weekly sync is ready", with Open.
    case meetingReady(MeetingReady)
    /// Sleep or the lid cut a recording short.
    case meetingInterrupted(MeetingInterrupted)
    /// An in-person recording has heard nothing for a while: Keep Going or Stop.
    case meetingQuiet(minutes: Int)
    case error(OverlayNotice)

    var caption: String {
        switch self {
        case .hidden: ""
        case .arming: "Warming up the mic…"
        case .listening: "Listening"
        case .transcribing: "Transcribing"
        case .polishing: "Cleaning up"
        case .inserted: "Typed"
        case .commandSaved: "Saved to Commands"
        case .commandUnsaved: "Command ready to copy"
        case .readyToPaste: "Ready to paste"
        case .treasure: "New treasure"
        case .newMicrophone: "New microphone"
        case .termSuggestion: "New word"
        case .termAdded: "Word added"
        case .profileQuestion: "Which profile?"
        case .meetingOffer: "Record this call?"
        case .meetingRecording: "Recording"
        case .meetingReady(let ready): ready.recordingID == nil ? "Meeting ready" : "Recording ready"
        case .meetingInterrupted: "Recording stopped"
        case .meetingQuiet: "Still recording"
        case .error: "Needs attention"
        }
    }

    var hasWords: Bool {
        switch self { case .listening, .transcribing, .polishing: true; default: false }
    }

    /// A meeting's question or notice: waits for a take like the other questions.
    var isMeeting: Bool {
        switch self {
        case .meetingOffer, .meetingRecording, .meetingReady, .meetingInterrupted, .meetingQuiet: true
        default: false
        }
    }

    /// Asks something, so a take that interrupts it brings it back afterwards and hovering holds it.
    var isQuestion: Bool {
        switch self {
        case .commandSaved, .commandUnsaved, .newMicrophone, .termSuggestion, .profileQuestion, .meetingOffer, .meetingReady, .meetingInterrupted, .meetingQuiet: true
        default: false
        }
    }
}

/// Meeting words the overlay shares with the popover and the Sidekick.
enum MeetingCopy {
    /// The consent reminder, said wherever a recording is offered or starts.
    static let consent = "Let people know you're recording."
    static let rememberVoices = "I keep local voiceprints for eligible speakers in meetings and recordings, including ones already here. Sync Meetings syncs People voiceprints (yours, named, and automatically identified) to iCloud."
}

struct MeetingOffer: Equatable {
    var app: String
    var bundleID: String
    /// "Weekly sync", from the call window.
    var title: String?
    /// System Audio Recording is off, so only your side of the call would record.
    var systemAudioOff = false
}

/// "I used Code for Linear. Keep it there?", or, without a guess, "Which profile should I use for Figma?"
struct ProfileQuestion: Equatable {
    struct Choice: Equatable, Hashable { var id: String; var name: String }

    var bundleIdentifier: String
    var application: String
    /// The guessed profile this take used; nil when gob.lin couldn't tell and used Everywhere.
    var guess: Choice?
    /// Every profile, Everywhere first.
    var choices: [Choice]
}

struct MeetingReady: Equatable {
    var meetingID: String
    /// A recording brought in, not a meeting: Open goes to Recordings.
    var recordingID: UUID? = nil
    var title: String
    /// "42 min · 1 voice to name".
    var detail: String
}

struct MeetingInterrupted: Equatable {
    /// "Recording stopped because the Mac went to sleep, so I kept the first 31 minutes."
    var sentence: String
    /// "Mac slept at 10:31".
    var detail: String
    /// The call app still has the mic, so Record the Rest makes sense.
    var canRecordRest: Bool
}

struct OverlayResult: Equatable {
    var application: String?
    var words: Int
    /// Key-up to text, in seconds.
    var seconds: Double
    var notice: OverlayNotice? = nil
    /// The profile it was written with, unless Everywhere.
    var profile: String? = nil
}

struct OverlayNotice: Equatable {
    enum PasteRecovery { case openPicker, pasteSelection, pasteLast }
    var pasteRecovery: PasteRecovery = .pasteLast
    var failure: DiagnosticFailure?
    var message: String

    init(_ failure: DiagnosticFailure) { self.failure = failure; message = failure.message }
    init(message: String, failure: DiagnosticFailure? = nil) { self.failure = failure; self.message = message }
}

/// Buttons the overlay can offer; the app decides where each one goes.
enum OverlayAction {
    case openCommand(UUID), copyCommand(UUID)
    case setup, audioSettings, cleanupSettings, useMicrophone(uid: String), dismiss
    case addTerm(TermSuggestion), dismissTerm(TermSuggestion)
    /// Puts the question's app in a profile; nil leaves it for now.
    case placeApp(ProfileQuestion, profile: String?)
    case recordMeeting(bundleID: String), dismissMeetingOffer, systemAudioSettings
    case openMeeting(id: String), recordRest, dismissInterruption, keepGoing, stopMeeting
    case openRecording(UUID)
}

enum OverlayPosition: String, CaseIterable {
    case bottom, top
}

@MainActor
final class OverlayModel: ObservableObject {
    @Published var phase: OverlayPhase = .hidden {
        didSet {
            if phase != .hidden { visiblePhase = phase }
            if case .inserted(let result) = phase { deliveryApplication = result.application }
            if phase == .listening, listeningStarted == nil { listeningStarted = Date() }
        }
    }
    /// The last shown phase, so the exit animation keeps its content instead of blanking.
    @Published private(set) var visiblePhase: OverlayPhase = .arming
    /// Drives the enter/exit animation; layout is unaffected, so the panel never resizes mid-animation.
    @Published var presented = true
    @Published var edge: OverlayPosition = .bottom
    /// Bottom-left (or top-left) instead of right, because the caret was in the corner at key-down.
    @Published var mirrored = false
    @Published var committedText = ""
    @Published var tentativeText = ""
    @Published var handsFree = false
    @Published var commandMode = false
    @Published var commandSelectionWords: Int?
    @Published var commandDestination: CommandDestinationHint?
    @Published var commandSent = false
    @Published var discardDeadline: ContinuousClock.Instant?
    var discardPrompt: String { talkKey.keyCode == 53 ? "Click × again to discard" : "Esc or × again to discard" }
    /// The talk key from Settings, named in the hands-free hint.
    @Published var talkKey = HotkeyShortcut.fn
    @Published var commandKey: HotkeyShortcut?
    var listeningKey: HotkeyShortcut { commandMode ? commandKey ?? talkKey : talkKey }
    @Published var pasteLabel: String? = HotkeyShortcut.defaultPasteLabel
    private(set) var deliveryApplication: String?
    @Published var listeningStarted: Date?
    /// Seconds of audio, frozen when listening ends.
    @Published var audioSeconds: Double?
    /// "Light · Cerebras" while cleaning up.
    @Published var cleanupLabel = ""
    var modelName = "Parakeet"
    @Published var audioLevel: Double = 0 {
        didSet {
            levels = Array((levels + [audioLevel]).suffix(Self.levelHistory))
            updateMouth()
        }
    }
    /// Recent levels, newest last; the meter shows them oldest to newest.
    @Published var levels = Array(repeating: 0.0, count: OverlayModel.levelHistory)
    /// Shut or yap, with hysteresis and at most 12 changes a second, so the mouth never flaps.
    @Published private(set) var mouthOpen = false
    @Published var previewUnavailable = false
    /// Shown inside Listening while the microphone delivers only silence.
    @Published var microphoneNotice: String?
    /// Shown inside Listening when this take uses a different microphone than the last one.
    @Published var microphoneLine: String?
    static let levelHistory = 5
    var cancel: () -> Void = {}
    var perform: (OverlayAction) -> Void = { _ in }
    var sizeChanged: (CGSize) -> Void = { _ in }
    /// An app's display name from its bundle identifier, for words scoped to an app.
    var applicationName: (String) -> String = { $0 }
    /// The pointer entered or left the bubble; lingering phases wait while it's over them.
    var hoverChanged: (Bool) -> Void = { _ in }
    private var mouthChanged = Date.distantPast

    private func updateMouth() {
        let open = mouthOpen ? audioLevel > 0.12 : audioLevel > 0.18
        guard open != mouthOpen, Date().timeIntervalSince(mouthChanged) >= 1.0 / 12 else { return }
        mouthOpen = open
        mouthChanged = Date()
    }

    func resetForSession() {
        committedText = ""
        tentativeText = ""
        levels = Array(repeating: 0, count: Self.levelHistory)
        audioLevel = 0
        mouthOpen = false
        mouthChanged = .distantPast
        previewUnavailable = false
        microphoneNotice = nil
        microphoneLine = nil
        listeningStarted = nil
        audioSeconds = nil
        commandMode = false
        commandSelectionWords = nil
        commandDestination = nil
        commandSent = false
        discardDeadline = nil
        cleanupLabel = ""
        deliveryApplication = nil
        mirrored = false
    }
}

private final class DictationPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class OverlayController {
    let model = OverlayModel()
    private let panel: DictationPanel
    private var sessionID = UUID()
    private var hideTask: Task<Void, Never>?
    private var orderOutTask: Task<Void, Never>?
    private var screen: NSScreen?
    private var displayObserver: NSObjectProtocol?
    private var completionNotices: [OverlayPhase] = []
    /// Picks a treasure once the overlay is free, after anything on screen or waiting.
    private var treasureWaiting: (() -> Treasure?)?
    var position: OverlayPosition = .bottom { didSet { model.edge = position; reposition() } }

    init() {
        panel = DictationPanel(contentRect: NSRect(origin: .zero, size: DictationOverlay.panelSize),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.title = "gob.lin Dictation"
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: DictationOverlay(model: model))
        model.hoverChanged = { [weak self] hovering in self?.hoverChanged(hovering) }
        displayObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reposition() }
        }
    }

    @discardableResult
    func begin(commandMode: Bool = false, onCancel: @escaping () -> Void) -> UUID {
        // An unanswered question comes back after the take instead of being lost to it.
        if model.phase.isQuestion { completionNotices.append(model.phase) }
        hideTask?.cancel()
        orderOutTask?.cancel()
        sessionID = UUID()
        screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        model.resetForSession()
        model.commandMode = commandMode
        model.cancel = onCancel
        model.phase = .arming
        // Render the collapsed frame first so the entrance has somewhere to start from.
        if !panel.isVisible { model.presented = false }
        // Settle the cleared content first: resizing inside the animated update drops the animation.
        panel.contentView?.layoutSubtreeIfNeeded()
        reposition()
        panel.orderFrontRegardless()
        // From the current on-screen value: a session that starts mid-exit reverses smoothly.
        withAnimation(Self.motion(enter: true)) { model.presented = true }
        avoidCaret(session: sessionID)
        return sessionID
    }

    func update(_ phase: OverlayPhase, committed: String? = nil, tentative: String? = nil,
                level: Double? = nil, previewUnavailable: Bool = false, session: UUID) {
        if session != sessionID { return }
        if phase == .hidden { hide(session: session); return }
        // A take's result stays put: late progress, such as a draft cleanup outliving a failed take, would otherwise
        // replace it and cancel its hide, leaving the overlay up.
        if phase.hasWords, !model.phase.hasWords, model.phase != .arming { return }
        hideTask?.cancel()
        if model.phase == .listening, phase != .listening, model.audioSeconds == nil, let started = model.listeningStarted {
            model.audioSeconds = Date().timeIntervalSince(started)
        }
        if model.phase != phase {
            withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .easeOut(duration: 0.14)) { model.phase = phase }
        }
        if let committed, committed != model.committedText { model.committedText = committed }
        if let tentative, tentative != model.tentativeText { model.tentativeText = tentative }
        if previewUnavailable { model.previewUnavailable = true }
        if let level { model.audioLevel = level.isFinite ? min(1, max(0, level)) : 0 }
    }

    func confirmDiscard(until deadline: ContinuousClock.Instant, session: UUID) {
        guard session == sessionID, deadline > .now else { return }
        model.discardDeadline = deadline
        let action = model.talkKey.keyCode == 53 ? "Choose Cancel Dictation again in the menu to discard."
            : "Press Escape or choose Cancel Dictation again in the menu to discard."
        AccessibilityNotification.Announcement("Still recording. " + action).post()
        Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard let self, session == self.sessionID, self.model.discardDeadline == deadline else { return }
            self.model.discardDeadline = nil
        }
    }

    func setMicrophoneNotice(_ notice: String?, session: UUID) {
        guard session == sessionID, model.microphoneNotice != notice else { return }
        model.microphoneNotice = notice
    }

    func setMicrophoneLine(_ line: String?, session: UUID) {
        guard session == sessionID, model.microphoneLine != line else { return }
        model.microphoneLine = line
    }

    /// Whether `session` is still the one on screen: hiding or a newer take ends it.
    func owns(_ session: UUID) -> Bool { session == sessionID }

    func hide(session: UUID? = nil) {
        if let session, session != sessionID { return }
        hideTask?.cancel()
        model.phase = .hidden
        sessionID = UUID()
        withAnimation(Self.motion(enter: false)) { model.presented = false }
        orderOutTask?.cancel()
        orderOutTask = Task { [weak self] in
            // ponytail: fixed wait matching the exit's duration; a completion callback if timing drifts.
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard let self, self.model.phase == .hidden else { return }
            self.panel.orderOut(nil)
            if !self.completionNotices.isEmpty {
                let notice = self.completionNotices.removeFirst()
                self.showCompletion(notice, session: UUID())
            } else if let pick = self.treasureWaiting {
                self.treasureWaiting = nil
                if let treasure = pick() { self.showCompletion(.treasure(treasure), session: UUID()) }
            }
        }
    }

    /// A treasure takes over its dictation's inserted chip while that's still up. Otherwise it shows on its own: now if
    /// the overlay is free, or after whatever is on screen or waiting. `pick` runs only when it can show, so whether to
    /// celebrate, and what, is decided then.
    func showTreasure(after session: UUID, pick: @escaping () -> Treasure?) {
        if session == sessionID, case .inserted = model.phase {
            guard let treasure = pick() else { return }
            update(.treasure(treasure), session: session)
            hide(after: Self.lingers(.treasure(treasure)), session: session)
        } else if model.phase == .hidden, completionNotices.isEmpty {
            if let treasure = pick() { showCompletion(.treasure(treasure), session: UUID()) }
        } else {
            treasureWaiting = pick
        }
    }

    /// Offer a word learned from a fix. Waits for any dictation on screen, like other late results.
    func showSuggestion(_ suggestion: TermSuggestion) {
        showCompletion(.termSuggestion(suggestion), session: UUID())
    }

    /// Takes back a question or notice that no longer applies, on screen or still waiting for a take to end.
    func withdraw(where matches: (OverlayPhase) -> Bool) {
        completionNotices.removeAll(where: matches)
        if model.phase != .hidden, matches(model.phase) { hide(session: sessionID) }
    }

    /// Swap the offer for a short confirmation once the word is added.
    func confirmAdded(_ suggestion: TermSuggestion) {
        guard case .termSuggestion = model.phase else { return }
        let session = sessionID
        update(.termAdded(suggestion), session: session)
        hide(after: 1.5, session: session)
    }

    private static let suggestionSeconds = 8.0

    /// How long a late result stays: questions need time to read and answer.
    private static func lingers(_ phase: OverlayPhase) -> Double {
        switch phase {
        case .commandUnsaved, .newMicrophone, .meetingOffer, .meetingInterrupted: 12
        case .commandSaved: 6
        case .meetingQuiet: 20
        case .meetingReady: 4
        case .meetingRecording, .treasure: 2.5
        case .termSuggestion, .profileQuestion: suggestionSeconds
        default: 3
        }
    }

    /// Hovering holds a question on screen; leaving gives a few more seconds to come back.
    private func hoverChanged(_ hovering: Bool) {
        guard model.phase.isQuestion else { return }
        if hovering { hideTask?.cancel() } else { hide(after: 3, session: sessionID) }
    }

    /// Older results wait for the current recording's overlay instead of replacing its words.
    func showCompletion(_ phase: OverlayPhase, session: UUID) {
        if session != sessionID, model.phase != .hidden {
            if case .readyToPaste(let application, _) = phase {
                completionNotices.append(.readyToPaste(application: application, shortcut: false))
            } else {
                completionNotices.append(phase)
            }
            return
        }
        let current = session == sessionID ? session : begin(onCancel: {})
        update(phase, session: current)
        hide(after: Self.lingers(phase), session: current)
    }

    /// In 140 ms, out 120 ms, ease-out. Reduce Motion keeps the fade and drops the movement in the view.
    private static func motion(enter: Bool) -> Animation {
        .timingCurve(0.23, 1, 0.32, 1, duration: enter ? 0.14 : 0.12)
    }

    func hide(after seconds: Double, session: UUID) {
        guard session == sessionID else { return }
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, seconds))) } catch { return }
            guard let self, !Task.isCancelled, session == self.sessionID else { return }
            self.hide(session: session)
        }
    }

    func shutdown() {
        completionNotices.removeAll()
        treasureWaiting = nil
        hide()
        orderOutTask?.cancel()
        panel.orderOut(nil)
        if let displayObserver { NotificationCenter.default.removeObserver(displayObserver) }
        displayObserver = nil
    }

    private func reposition() {
        let number = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber) == number
        }) ?? NSScreen.main else { return }
        self.screen = screen
        panel.setFrameOrigin(Self.origin(in: screen.visibleFrame, position: position, mirrored: model.mirrored))
    }

    /// The visible bubble and goblin sit 16 pt from the corner; the transparent margin holds shadows and hands.
    private static func origin(in visible: NSRect, position: OverlayPosition, mirrored: Bool) -> NSPoint {
        let margin = DictationOverlay.margin, size = DictationOverlay.panelSize
        let x = mirrored ? visible.minX + 16 - margin : visible.maxX - 16 - size.width + margin
        let y = position == .bottom ? visible.minY + 16 - margin : visible.maxY - 16 - size.height + margin
        return NSPoint(x: x, y: y)
    }

    /// If the focused caret sits where the overlay will be, move to the other corner before any words show.
    private func avoidCaret(session: UUID) {
        guard let screen else { return }
        let zone = NSRect(origin: Self.origin(in: screen.visibleFrame, position: position, mirrored: false),
                          size: DictationOverlay.panelSize).insetBy(dx: -8, dy: -8)
        Task.detached(priority: .userInitiated) {
            guard let caret = CaretLocator.caretRect() else { return }
            await MainActor.run { [weak self] in
                guard let self, session == self.sessionID, zone.intersects(caret),
                      self.model.phase == .arming || (self.model.phase == .listening && self.model.committedText.isEmpty) else { return }
                self.model.mirrored = true
                self.reposition()
            }
        }
    }
}

/// The focused text caret in Cocoa screen coordinates, read with a short Accessibility timeout.
enum CaretLocator {
    nonisolated static func caretRect() -> NSRect? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.05)
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        let element = unsafeDowncast(raw, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, 0.05)
        var range: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range) == .success, let range else { return nil }
        var bounds: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString, range, &bounds) == .success,
              let bounds, CFGetTypeID(bounds) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(unsafeDowncast(bounds, to: AXValue.self), .cgRect, &rect), !rect.isNull,
              let height = NSScreen.screens.first?.frame.height else { return nil }
        // Accessibility uses a top-left origin on the primary display; AppKit uses bottom-left.
        return NSRect(x: rect.minX, y: height - rect.maxY, width: max(rect.width, 1), height: max(rect.height, 1))
    }
}
