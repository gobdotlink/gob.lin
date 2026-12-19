import Foundation

/// Belongs to one live dictation. Check before clearing the hotkey state or closing the mic.
public struct DictationCancellation: Sendable {
    public enum Input: Sendable { case escape, button, chord }
    public enum Decision: Equatable, Sendable {
        case discard, keepRecording, confirm(until: ContinuousClock.Instant)
    }

    private var requestedAt: ContinuousClock.Instant?
    public init() {}

    public mutating func request(_ input: Input, startedAt start: ContinuousClock.Instant,
                                 at time: ContinuousClock.Instant, recorded: Duration = .zero) -> Decision {
        guard time >= start else { return .keepRecording }
        // Ignore reordered events and the rapid up/down pairs sent by some remappers.
        if let requestedAt, time - requestedAt < .milliseconds(80) { return .keepRecording }
        guard max(time - start, recorded) >= .seconds(10) else { return .discard }
        // Another key alongside a held modifier is never a second discard gesture.
        guard input != .chord else { return .keepRecording }
        let window = Duration.seconds(3)
        if let requestedAt, time < requestedAt + window { return .discard }
        requestedAt = time
        return .confirm(until: time + window)
    }
}

/// Capture may overlap a previous transcription; only processing is queued.
public struct HotkeyStateMachine: Sendable {
    public enum Recording: Equatable, Sendable {
        case hold, handsFree, command, commandHandsFree

        public var isCommand: Bool { self == .command || self == .commandHandsFree }
        public var isHandsFree: Bool { self == .handsFree || self == .commandHandsFree }
    }
    public enum Action: Equatable, Sendable {
        case beginRecording(Recording)
        case finishRecording(queueForProcessing: Bool)
        case cancelRecording
        /// An accepted press that can become a take, before tap or hold is known: what a take needs can open now.
        case prepareRecording, prepareCommand
        /// That press ended without a take (a chord, Escape or a cancel came first), so what it opened can close.
        case abandonPreparation
    }
    public private(set) var recording: Recording?
    public private(set) var processingCount = 0
    private var pressedAt: TimeInterval?
    private var chorded = false
    private var command = false
    public var pressedIsCommand: Bool? { pressedAt == nil ? nil : command }
    public var commandPressed: Bool { pressedAt != nil && command && !chorded }
    /// A preparation is outstanding: it ends in `beginRecording` or `abandonPreparation`, never both.
    private var prepared = false
    private var lastTalkRelease = -Double.infinity
    private var lastCommandRelease = -Double.infinity
    public init() {}

    @discardableResult
    public mutating func press(at time: TimeInterval, command: Bool = false) -> [Action] {
        // Only the binding that started a hands-free take can finish it.
        if let recording, recording.isCommand != command { return [] }
        guard pressedAt == nil, time - (command ? lastCommandRelease : lastTalkRelease) >= 0.08 else { return [] }
        pressedAt = time
        self.command = command
        chorded = false
        // A press during a hands-free take ends it at release; only a press with nothing recording can start one.
        guard recording == nil else { return [] }
        prepared = true
        return [command ? .prepareCommand : .prepareRecording]
    }

    public mutating func tick(at time: TimeInterval) -> [Action] {
        guard let pressedAt, !chorded, recording == nil, time - pressedAt >= 0.3 else { return [] }
        let mode: Recording = command ? .command : .hold
        recording = mode
        prepared = false
        return [.beginRecording(mode)]
    }

    public mutating func release(at time: TimeInterval) -> [Action] {
        guard let pressedAt else { return [] }
        self.pressedAt = nil
        if command { lastCommandRelease = time } else { lastTalkRelease = time }
        guard !chorded else { chorded = false; return [] }
        if recording != nil { return finish() }
        // A late timer mustn't start a command after its physical release.
        if command && time - pressedAt >= 0.3 { return abandon() }
        prepared = false
        // If the run loop was busy at the threshold, preserve the hold's start/stop.
        if time - pressedAt >= 0.3 {
            recording = .hold
            return [.beginRecording(.hold)] + finish()
        }
        let mode: Recording = command ? .commandHandsFree : .handsFree
        recording = mode
        return [.beginRecording(mode)]
    }

    public mutating func chord() -> [Action] {
        guard pressedAt != nil else { return [] }
        chorded = true
        if recording == .hold || recording == .command { recording = nil; return [.cancelRecording] }
        return abandon()
    }

    public mutating func cancel() -> [Action] {
        pressedAt = nil
        chorded = false
        guard recording != nil else { return abandon() }
        recording = nil
        return [.cancelRecording]
    }

    public mutating func processingCompleted() {
        processingCount = max(0, processingCount - 1)
    }

    private mutating func abandon() -> [Action] {
        guard prepared else { return [] }
        prepared = false
        return [.abandonPreparation]
    }

    private mutating func finish() -> [Action] {
        recording = nil
        let queued = processingCount > 0
        processingCount += 1
        return [.finishRecording(queueForProcessing: queued)]
    }
}
