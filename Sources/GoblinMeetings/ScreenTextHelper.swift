#if os(macOS)
import Foundation
import os

/// Reads pictures' text in a few programs of their own, which are gob.lin itself started with `argument`. Apple's reader can
/// crash the program it's in, most of all while it reads two at once. Here each program reads one at a time, and a crash
/// costs that program and not the app.
public enum ScreenTextHelper {
    public static let argument = "--read-pictures"

    /// The app's side, once at launch. Without it, as in the CLI, text is read in the program itself, one picture at a time.
    public static func use(_ executable: URL) {
        ScreenText.helpers = ScreenTextHelpers(executable, [argument])
    }

    struct Answer: Codable {
        /// Both nil says it's ready for a picture.
        var text: String?
        var failure: String?
    }

    /// The helper's side: takes a picture's path on each line, as JSON, and answers each with a line. Opens nothing else.
    public static func serveStandardIO() -> Never {
        // Its own copy, so nothing a framework prints ends up among the answers.
        let answers = FileHandle(fileDescriptor: dup(STDOUT_FILENO))
        dup2(STDERR_FILENO, STDOUT_FILENO)
        let (pictures, asked) = AsyncStream.makeStream(of: String.self)
        // Input that closed is gob.lin letting go, or gone. On a thread of its own, so a read that's stuck ends too.
        Thread.detachNewThread {
            while let line = readLine() {
                if let path = try? JSONDecoder().decode(String.self, from: Data(line.utf8)) { asked.yield(path) }
            }
            _exit(0)
        }
        Task.detached {
            @Sendable func say(_ answer: Answer) throws { try answers.write(contentsOf: JSONEncoder().encode(answer) + [0x0A]) }
            try say(Answer())
            for await path in pictures {
                do { try say(Answer(text: try await ScreenText.read(URL(fileURLWithPath: path)))) } catch { try say(Answer(failure: error.localizedDescription)) }
            }
        }
        dispatchMain()
    }
}

/// The helpers the app has running: started when there are pictures, and gone soon after the last.
final class ScreenTextHelpers: Sendable {
    /// Three read about twice as fast as one, in about 190 MB each, and more gain little. A Mac with 8 GB has two.
    static let usual = ProcessInfo.processInfo.physicalMemory > 8 << 30 ? 3 : 2

    let count: Int
    private let executable: URL
    private let arguments: [String]
    private let patience: TimeInterval
    private let rest: Duration
    private let turns: RecordingLanes
    private let idle = OSAllocatedUnfairLock<[Helper]>(initialState: [])

    /// `patience` is the longest a picture may take. That is about a third of a second, and longer for the first one
    /// while the system loads its models.
    init(_ executable: URL, _ arguments: [String], count: Int = usual, patience: TimeInterval = 60, rest: Duration = .seconds(2)) {
        self.executable = executable
        self.arguments = arguments
        self.count = count
        self.patience = patience
        self.rest = rest
        turns = RecordingLanes(places: [.pictures: count])
    }

    struct Unreadable: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    /// The picture's text; nil when no helper would start. One whose helper crashed or got stuck is tried once more.
    func read(_ image: URL, ahead: Bool) async throws -> String? {
        try Task.checkCancellation()
        if !turns.enter(.pictures) { try await turns.wait(.pictures, ahead: ahead) }
        defer { turns.leave(.pictures) }
        for _ in 0..<2 {
            guard let helper = try await rested() else { return nil }
            guard let answer = try await helper.ask(image, patience: patience) else { continue }
            putToRest(helper)
            if let text = answer.text { return text }
            throw Unreadable(reason: answer.failure ?? "no answer")
        }
        throw Unreadable(reason: "the reader stopped twice")
    }

    /// One that's running and has nothing to do, or a new one.
    private func rested() async throws -> Helper? {
        while let helper = idle.withLock({ $0.popLast() }) {
            if helper.isRunning { return helper }
            helper.stop()
        }
        return try await Helper.start(executable, arguments, patience: patience)
    }

    private func putToRest(_ helper: Helper) {
        let reads = helper.reads
        idle.withLock { $0.append(helper) }
        Task { [idle, rest] in
            try? await Task.sleep(for: rest)
            // Nobody has asked it anything since.
            idle.withLock { idle in idle.firstIndex { $0 === helper && $0.reads == reads }.map { idle.remove(at: $0) } }?.stop()
        }
    }

    /// Only ever used by whoever took it out of `idle`.
    private final class Helper: @unchecked Sendable {
        private let process = Process()
        private let input = Pipe(), output = Pipe()
        private let answers = LineQueue()
        private(set) var reads = 0

        var isRunning: Bool { process.isRunning }

        static func start(_ executable: URL, _ arguments: [String], patience: TimeInterval) async throws -> Helper? {
            let helper = Helper(), answers = helper.answers, lines = LockedData()
            helper.process.executableURL = executable
            helper.process.arguments = arguments
            helper.process.standardInput = helper.input
            helper.process.standardOutput = helper.output
            helper.process.standardError = FileHandle.nullDevice
            ToolProcess.surviveExit(whileWritingTo: helper.input.fileHandleForWriting)
            helper.output.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                for line in lines.appendLines(chunk) { answers.push(line) }
                guard chunk.isEmpty else { return }
                handle.readabilityHandler = nil
                try? handle.close()
                answers.finish()
            }
            do { try helper.process.run() } catch {
                helper.output.fileHandleForReading.readabilityHandler = nil
                return nil
            }
            // Left open, each helper would cost the app a file for good.
            try? helper.input.fileHandleForReading.close()
            try? helper.output.fileHandleForWriting.close()
            return try await helper.answer(within: patience) == nil ? nil : helper
        }

        /// What it says about a picture; nil once it has crashed, or has taken too long and is stopped.
        func ask(_ image: URL, patience: TimeInterval) async throws -> ScreenTextHelper.Answer? {
            reads += 1
            guard let path = try? JSONEncoder().encode(image.path), (try? input.fileHandleForWriting.write(contentsOf: path + [0x0A])) != nil else {
                stop()
                return nil
            }
            return try await answer(within: patience)
        }

        private func answer(within patience: TimeInterval) async throws -> ScreenTextHelper.Answer? {
            do {
                if let line = try await answers.next(timeout: patience) { return try JSONDecoder().decode(ScreenTextHelper.Answer.self, from: line) }
            } catch is CancellationError {
                stop()
                throw CancellationError()
            } catch {}
            stop()
            return nil
        }

        func stop() {
            try? input.fileHandleForWriting.close()
            ToolProcess.stop(process)
        }
    }
}
#endif
