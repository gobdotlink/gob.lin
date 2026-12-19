import AppKit
import GoblinCore
@testable import GoblinApp

@main
struct DictationSessionCheck {
    /// Local snapshots only. The handle stands in for an editor and is never queried.
    private static func commandHints() async {
        let range = NSRange(location: 3, length: 7)
        let field = FocusedText(pid: getpid(), element: AXUIElementCreateApplication(getpid()),
            value: "🌙 one\ntwo three", selection: range, secure: false, applicationFallback: false)
        let summary = await field.commandSummary(source: "one\ntwo")
        precondition(summary.words == 2 && summary.replacementRange == range)
        let mismatch = await field.commandSummary(source: "outside")
        precondition(mismatch.words == 1 && mismatch.replacementRange == nil)
        func hint(_ selection: NSRange?, same: Bool = true, save: Bool = true) -> CommandDestinationHint {
            CommandDestinationHint(focus: selection.map { .init(range: $0, originalField: same) },
                application: "Notes", replacementRange: summary.replacementRange, savesCommands: save)
        }
        precondition(hint(range) == .replaceSelection)
        precondition(hint(range, same: false) == .save)
        precondition(hint(NSRange(location: 4, length: 7)) == .save)
        precondition(hint(NSRange(location: 0, length: 0), same: false) == .insert("Notes"))
        precondition(hint(nil) == .save && hint(nil, save: false) == .copy)
    }

    @MainActor static func main() async throws {
        await commandHints()
        let practice = DictationPractice()
        precondition(!practice.accepts(.handsFree), "Practice must never start hands-free")
        guard case .hint = practice.state else { preconditionFailure("Explain how to hold the talk key") }
        precondition(practice.accepts(.hold))
        practice.state = .listening
        precondition(!practice.accepts(.hold) && !practice.accepts(.handsFree) && practice.state == .listening)
        practice.finish(" \n")
        guard case .hint = practice.state else { preconditionFailure("An empty take must not finish setup") }
        practice.finish("  One two three.  ")
        precondition(practice.state == .result("One two three."))
        practice.finish("Interrupted", interrupted: true)
        guard case .hint = practice.state else { preconditionFailure("Interrupted practice cannot succeed") }
        let session = DictationSession(destination: .currentField, practice: practice)
        let context = await session.currentContext()
        precondition(session.target == nil && session.originalText == nil && context == nil)
        precondition(session.practiceDirectory != nil && session.practiceDirectory != DictationSession(target: nil, practice: practice).practiceDirectory)
        guard let directory = session.practiceDirectory else { preconditionFailure("Missing practice directory") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("partial.wav")
        try Data([0]).write(to: file)
        let writer = try FileHandle(forWritingTo: file)
        session.discardPracticeAudio()
        precondition(!FileManager.default.fileExists(atPath: directory.path))
        try writer.close()
        session.discardPracticeAudio()
        let queue = DictationProcessingQueue()
        let first = DictationSession(target: nil)
        precondition(first.practiceDirectory == nil)
        let cancelled = session
        let third = DictationSession(target: nil)
        var events: [Int] = []
        var completions = 0
        queue.enqueue(first, operation: {
            events.append(1)
            try? await Task.sleep(for: .milliseconds(40))
            events.append(2)
        }, completed: { completions += 1 })
        queue.enqueue(cancelled, operation: { events.append(-1) }, completed: { completions += 1 })
        queue.enqueue(third, operation: { events.append(3) }, completed: { completions += 1 })
        queue.cancel(cancelled)
        do { try cancelled.checkCancellation(); preconditionFailure("Cancelled output was accepted") }
        catch is CancellationError {}
        catch { preconditionFailure("Unexpected cancellation error") }
        for _ in 0..<100 {
            if queue.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        precondition(queue.isEmpty, "The processing queue did not drain")
        precondition(events == [1, 2, 3], "Output order or cancelled output changed: \(events)")
        precondition(completions == 3, "A processing count was not released exactly once")
        queue.enqueue(DictationSession(target: nil), operation: { events.append(-2) }, completed: { completions += 1 })
        await queue.shutdown()
        precondition(!events.contains(-2) && queue.isEmpty && completions == 4)
        print("Practice isolation, tap handling, empty takes, ordered output, cancellation, completion accounting and shutdown passed.")
    }
}
