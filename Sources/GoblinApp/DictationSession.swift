import AppKit
import GoblinCore
import Combine

enum DictationDestination: String {
    case currentField, originalField
}

/// An estimate while listening. Only the full field check at key-up can authorize an edit.
enum CommandDestinationHint: Equatable {
    case replaceSelection, insert(String), save, copy

    init(focus: FocusedText.CommandFocus?, application: String?, replacementRange: NSRange?, savesCommands: Bool) {
        if let focus, focus.range.length == 0 {
            self = .insert(application ?? "current field")
        } else if let focus, focus.originalField, focus.range == replacementRange {
            self = .replaceSelection
        } else {
            self = savesCommands ? .save : .copy
        }
    }

    var label: String {
        switch self {
        case .replaceSelection: "Replace selection"
        case .insert(let app): "Insert in \(app)"
        case .save: "Save to Commands"
        case .copy: "Copy from menu bar"
        }
    }
}

/// Owned by one practice screen. A take keeps its original destination even after the window closes.
@MainActor
final class DictationPractice: ObservableObject {
    enum State: Equatable {
        case idle, listening, transcribing, hint(String), result(String)

        var busy: Bool { self == .listening || self == .transcribing }
    }

    @Published var state: State = .idle

    func accepts(_ mode: HotkeyStateMachine.Recording) -> Bool {
        guard !state.busy else { return false }
        guard mode == .hold else {
            state = .hint("Hold the key while you speak. A tap won’t start practice.")
            return false
        }
        return true
    }

    func finish(_ transcript: String, interrupted: Bool = false) {
        guard !interrupted else {
            state = .hint("Practice was interrupted. Hold the key and try again.")
            return
        }
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        state = text.isEmpty ? .hint("I didn’t hear any words. Hold the key and try again.") : .result(text)
    }
}

@MainActor
final class DictationSession {
    let practice: DictationPractice?
    /// Separate from recoverable dictations. Also removes partial files when capture fails.
    let practiceDirectory: URL?

    func discardPracticeAudio() {
        guard let practiceDirectory else { return }
        try? FileManager.default.removeItem(at: practiceDirectory)
    }

    let id = UUID()
    let createdAt = Date()
    let captureStarted = ContinuousClock.now
    /// What a dictation's key-down found out about its cleanup provider.
    var probe: RewriteProbe?
    let target: NSRunningApplication?
    let originalText: FocusedText?
    let destination: DictationDestination
    /// Non-nil only for a command. A selection is never redirected to a newly chosen provider.
    struct CommandSettings: Equatable {
        let cleanup: RewriteSettings
        let credentialRevision: UUID
    }
    let commandSettings: CommandSettings?
    /// Opened at key-down for this command alone. It closes when the session goes, whether or not the command was sent.
    var commandConnection: VoiceCommandConnection?
    /// At key-down the source can be read-only. At finish the user may have picked a different editor.
    let commandSource: String?
    var commandDestination: FocusedText?
    /// Selects app-scoped dictionary terms for the whole dictation, including later History reprocessing.
    /// "" matches no app, so dictating from gob.lin itself uses only terms for every app.
    var dictionaryScope: String { target?.bundleIdentifier ?? "" }
    /// The project open where dictation started, once detection finishes; see `ProjectDetector`.
    var dictionaryProject: DetectedProject?
    /// The project and landing-field context, settled once per take so a draft cleanup and the final one share them.
    var completionContext: Task<DictationContext?, Never>?
    /// How many insertions had happened when that context read the field, or nil before it has.
    var contextInsertions: Int?
    /// The field that context was read from, or nil if none was.
    var contextField: FocusedText?
    var projectDetection: Task<DetectedProject?, Never>?
    var dictionaryContext: DictionaryScope { DictionaryScope(application: dictionaryScope, project: dictionaryProject?.name) }
    /// The profile the take is written with, chosen while the user speaks; see `ProfileRouter`.
    var route: Task<ProfileRoute, Never>?
    /// The process `route` was chosen for.
    var routedProcess: pid_t?

    /// Waits briefly for project detection, which normally finished while the user was speaking.
    func resolveProject(within timeout: Duration = .milliseconds(300)) async {
        guard dictionaryProject == nil, let detection = projectDetection else { return }
        dictionaryProject = await Self.value(of: detection, within: timeout)
    }

    /// Text near the field, read while the user speaks when it may be sent to cleanup.
    var nearbyReading: Task<NearbyText?, Never>?
    /// What that reading found, once `currentContext()` has waited for it; sizes go to the development log.
    private(set) var nearby: NearbyText?

    static func value<T: Sendable>(of task: Task<T, Never>, within timeout: Duration) async -> T? {
        await value(of: Task<T?, Never> { await task.value }, within: timeout)
    }

    /// `task`'s value, or nil if `timeout` passes first.
    static func value<T: Sendable>(of task: Task<T?, Never>, within timeout: Duration) async -> T? {
        // Unstructured racers: a task group would wait for a slow task even after the timeout won.
        let race = AsyncStream<T?> { continuation in
            let result = Task { continuation.yield(await task.value); continuation.finish() }
            let timer = Task { try? await Task.sleep(for: timeout); continuation.yield(nil); continuation.finish() }
            continuation.onTermination = { _ in result.cancel(); timer.cancel() }
        }
        for await first in race { return first }
        return nil
    }
    var overlayID: UUID?
    var audioOwnedByHistory = false
    var historyOnly = false
    private(set) var cancelled = false

    init(target: NSRunningApplication? = NSWorkspace.shared.frontmostApplication,
         destination: DictationDestination = .originalField,
         practice: DictationPractice? = nil,
         commandSettings: CommandSettings? = nil) {
        self.practice = practice
        practiceDirectory = practice == nil ? nil : FileManager.default.temporaryDirectory
            .appendingPathComponent("gob.lin-practice-" + id.uuidString, isDirectory: true)
        self.commandSettings = commandSettings
        self.destination = destination
        self.target = practice != nil || target?.processIdentifier == getpid() ? nil : target
        let focused = self.target == nil || destination == .currentField ? nil : FocusedText.capture(timeout: 0.05)
        originalText = focused?.pid == self.target?.processIdentifier ? focused : nil
        commandSource = commandSettings == nil ? nil : originalText?.commandSource
    }

    /// Where the text will land, read just before processing the same way insertion reads it, so an earlier take typed
    /// in since this one started counts. Nearby text joins it only when it was read around that same field.
    /// It stays on this Mac unless cleanup is allowed to send it.
    func currentContext() async -> DictationContext? {
        guard practice == nil else { return nil }
        if let reading = nearbyReading { nearby = await Self.value(of: reading, within: .milliseconds(150)) }
        contextField = landingField()
        guard let field = contextField else { return nil }
        // Typing into the focused field picks it after cleanup, so text that may reach the provider must come from the
        // field dictation started in, which the nearby read recorded.
        if destination == .currentField, nearbyReading != nil, !(nearby.map { CFEqual($0.field, field.element) } ?? false) { return nil }
        let app = NSRunningApplication(processIdentifier: field.pid)
        guard !AppInsertionQuirks.forBundle(app?.bundleIdentifier ?? "", at: app?.bundleURL).credentialManager else { return nil }
        return field.dictationContext(application: app?.localizedName, nearby: nearby)
    }

    private func landingField() -> FocusedText? {
        if destination == .currentField {
            // Insertion types into whichever field is focused once the text is ready, so read that field now.
            guard let now = FocusedText.capture(timeout: 0.05), now.pid != getpid() else { return nil }
            return now
        }
        guard let original = originalText else { return nil }
        if original.applicationFallback {
            // No field was readable at the start, as when an Electron app was still building its tree. Insertion
            // pastes into whatever field that app has focused, so read that one.
            guard let now = FocusedText.capture(timeout: 0.05), now.pid == original.pid, !now.applicationFallback else { return nil }
            return now
        }
        let now = FocusedText.read(pid: original.pid, element: original.element)
        guard original.hasSameContext(as: now) else { return nil }
        // Insertion puts the original cursor back while the text is unchanged, so fit the dictation to that spot.
        return original.selection != nil && now.value == original.value ? original : now
    }

    func cancel() {
        cancelled = true
        projectDetection?.cancel()
        nearbyReading?.cancel()
    }

    func checkCancellation() throws {
        guard !cancelled else { throw CancellationError() }
        try Task.checkCancellation()
    }
}

/// Capture continues independently; completed dictations retain their output order.
@MainActor
final class DictationProcessingQueue {
    private var tail: Task<Void, Never>?
    private var tasks: [UUID: Task<Void, Never>] = [:]

    var isEmpty: Bool { tasks.isEmpty }

    func enqueue(_ session: DictationSession, operation: @escaping @MainActor () async -> Void,
                 completed: @escaping @MainActor () async -> Void) {
        let previous = tail
        let task = Task { @MainActor [weak self] in
            await previous?.value
            if !session.cancelled && !Task.isCancelled { await operation() }
            await completed()
            self?.tasks[session.id] = nil
            if self?.tasks.isEmpty == true { self?.tail = nil }
        }
        tasks[session.id] = task
        tail = task
    }

    func cancel(_ session: DictationSession) {
        session.cancel()
        tasks[session.id]?.cancel()
    }

    func shutdown() async {
        let pending = Array(tasks.values)
        for task in pending { task.cancel() }
        for task in pending { await task.value }
        tasks.removeAll()
        tail = nil
    }
}
