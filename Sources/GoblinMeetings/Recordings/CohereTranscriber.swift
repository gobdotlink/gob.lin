#if os(macOS)
import Foundation
import os

/// Cohere Transcribe, which takes a whole recording by itself and times every word. Both of its models run as a program of
/// their own for each recording, so the memory goes with it, stopping it is instant, and a crash in it costs one transcript.
public struct CohereTranscriber: Sendable {
    /// Which of the models, as a transcript remembers it.
    let identifier: String
    let executable: URL
    let model: URL
    private let caches: URL
    /// The part of the model for the Neural Engine; nil leaves all of it to the GPU.
    var neural: URL?
    /// What `prepare` found fastest on this Mac.
    var settings: String?
    /// The longest it may keep gob.lin waiting. It takes a few minutes of sound at a time, which no Mac needs this long for.
    var patience: TimeInterval = 600
    /// Told once a recording is done: whether the Neural Engine took part, and whether macOS was still compiling for it.
    public var onEnd: (@Sendable (_ used: Bool, _ compiling: Bool) -> Void)?

    public init(identifier: String, executable: URL, model: URL, neural: URL?, settings: String? = nil, caches: URL = .cachesDirectory) {
        self.identifier = identifier
        self.executable = executable
        self.model = model
        self.caches = caches
        self.neural = neural
        self.settings = settings
    }

    public struct Failure: LocalizedError {
        /// What the program said, for the log.
        let reason: String
        public var errorDescription: String? { "Cohere Transcribe stopped before it was done. Try again, or switch to Parakeet in Settings › Advanced." }
    }

    // MARK: Getting ready

    public struct Prepared: Codable, Sendable, Equatable {
        public let settings: String
        public let usesNeuralEngine: Bool
    }

    /// Once the files are where they stay: macOS compiles them for the Neural Engine, and the program checks on a clip
    /// that comes with them that this Mac writes the right words, and how it does so fastest. Takes a minute or more.
    public func prepare() async throws -> Prepared {
        defer { clearLeftovers() }
        var result: ToolProcess.Result?
        // One that hangs is stopped, and has then failed like one that crashed.
        do { result = try await ToolProcess.run(executable, ["prepare"] + files, environment: Self.environment, timeout: 1_800, waitOnTimeout: true) } catch ToolProcess.Failure.timedOut {}
        try Task.checkCancellation()
        let lines = (result?.stdout ?? Data()).split(separator: 0x0A).map { Data($0) }
        if result?.status == 0, let line = lines.last(where: { Self.kind($0) == "prepared" }), let prepared = Self.read(PreparedLine.self, line) {
            return Prepared(settings: prepared.settings, usesNeuralEngine: neural != nil && prepared.both_speed != nil)
        }
        guard neural != nil else { throw Failure(reason: lines.compactMap { Self.read(ErrorLine.self, $0) }.last?.message ?? "status \(result.map { "\($0.status)" } ?? "none, it took too long")") }
        // The Neural Engine can take the program down with it. The GPU does the same work alone.
        return try await onGPUAlone.prepare()
    }

    public var usesNeuralEngine: Bool { neural != nil }

    public var onGPUAlone: CohereTranscriber {
        var alone = self
        (alone.neural, alone.settings) = (nil, nil)
        return alone
    }

    /// Has macOS compile the part for the Neural Engine again, which takes about a minute, and does nothing else.
    public func restore() async throws {
        guard let neural else { return }
        defer { clearLeftovers() }
        let result = try await ToolProcess.run(executable, ["restore", "--neural", neural.path] + options, environment: Self.environment, timeout: 1_800, waitOnTimeout: true)
        try Task.checkCancellation()
        guard result.status == 0 else {
            throw Failure(reason: result.stdout.split(separator: 0x0A).compactMap { Self.read(ErrorLine.self, Data($0)) }.last?.message ?? "status \(result.status)")
        }
    }

    private var options: [String] { settings.map { ["--settings", $0] } ?? [] }
    private var files: [String] { ["--model", model.path] + (neural.map { ["--neural", $0.path] } ?? []) }
    private static let environment = ["HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]

    /// Where macOS keeps notes for the program about what it compiled: a folder named after it, that nothing else uses.
    public static func cache(of executable: URL, in caches: URL = .cachesDirectory) -> URL {
        caches.appendingPathComponent(executable.lastPathComponent, isDirectory: true)
    }

    /// A program that ends while macOS still compiles for it leaves the file being written, up to hundreds of megabytes,
    /// as `….tmp.<its process>_….bundle`. Nobody else removes those. One whose process still runs is left alone.
    private func clearLeftovers() {
        let files = FileManager.default.enumerator(at: Self.cache(of: executable, in: caches), includingPropertiesForKeys: nil)
        while let file = files?.nextObject() as? URL {
            guard let found = file.lastPathComponent.firstMatch(of: /\.tmp\.(\d+)_/), let process = pid_t(found.1), process > 0 else { continue }
            files?.skipDescendants()
            if kill(process, 0) != 0, errno == ESRCH { try? FileManager.default.removeItem(at: file) }
        }
    }

    // MARK: A recording

    struct Heard {
        var segments: [TranscriptSegment] = []
        /// Seconds of sound in which it lost words.
        var missing = 0.0
    }

    private struct State {
        var heard = Heard(), done = false, failure: String?
        var usedNeuralEngine = false, compiling = false
    }

    /// The words of everything `audio` has left. It's fed as it's read, so however long a recording is, neither side
    /// holds more than a few minutes of it, and `pause` holds it back between two bits. `progress` hears the seconds done.
    func transcribe(_ audio: inout RecordingAudioReader, pause: RecordingPause, progress: @escaping @Sendable (Double) -> Void,
                    log: @escaping @Sendable (String) -> Void) async throws -> Heard {
        let process = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
        process.executableURL = executable
        // The person's language isn't given: a recording needn't be in the one they dictate in.
        process.arguments = ["transcribe"] + files + ["--language", "auto"] + options
        process.environment = Self.environment
        // Without this macOS may keep it on the slow cores while no window shows.
        process.qualityOfService = .userInitiated
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors

        let state = OSAllocatedUnfairLock(initialState: State()), ended = LineQueue(), lines = LockedData()
        // Read as they come: it stops working once its output has nowhere to go. Left open at the end, each run would hold on
        // to two of the app's files for minutes.
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                try? handle.close()
                ended.finish()
            }
            for line in lines.appendLines(chunk) { Self.take(line, into: state, progress: progress, log: log) }
        }
        errors.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard chunk.isEmpty else { return log("Cohere Transcribe: " + String(decoding: chunk, as: UTF8.self)) }
            handle.readabilityHandler = nil
            try? handle.close()
        }
        do { try process.run() } catch {
            // Nobody is there to end the reads.
            for pipe in [output, errors] { pipe.fileHandleForReading.readabilityHandler = nil }
            throw Failure(reason: "it wouldn't start: \(error.localizedDescription)")
        }
        let writer = input.fileHandleForWriting
        ToolProcess.surviveExit(whileWritingTo: writer)
        var failure: Error?
        do {
            try await withTaskCancellationHandler {
                while let samples = try audio.next() {
                    try await pause()
                    guard await write(samples, to: writer, of: process) else { break }
                }
                try? writer.close()
                _ = try? await ended.next(timeout: patience)
            } onCancel: { ToolProcess.stop(process) }
        } catch { failure = error }
        ToolProcess.stop(process)
        try? writer.close()
        let exited = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let stopped = ToolProcess.waitForExit(process)
                clearLeftovers()
                continuation.resume(returning: stopped)
            }
        }
        try Task.checkCancellation()
        if let failure { throw failure }
        guard exited else { throw ToolProcess.Failure.stillRunning }
        let end = state.withLock { $0 }
        guard end.done, end.failure == nil else { throw Failure(reason: end.failure ?? "it ended without saying why") }
        onEnd?(end.usedNeuralEngine, end.compiling)
        return end.heard
    }

    /// False once the program takes no more: it has gone, or has kept gob.lin waiting too long and is stopped.
    private func write(_ samples: [Float], to writer: FileHandle, of process: Process) async -> Bool {
        let alarm = DispatchWorkItem { ToolProcess.stop(process) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + patience, execute: alarm)
        defer { alarm.cancel() }
        // It blocks while the program works on what it has, so not on a thread other tasks need.
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: (try? writer.write(contentsOf: samples.withUnsafeBytes { Data($0) })) != nil)
            }
        }
    }

    // MARK: What it says

    private struct Line: Decodable { let event: String }
    private struct ReadyLine: Decodable { let neural_layers: Int, note: String? }
    private struct PartLine: Decodable { let words: [Word] }
    private struct ProgressLine: Decodable { let seconds: Double, neural_layers: Int? }
    private struct DoneLine: Decodable { let missing: Double, compiling: Bool? }
    private struct ErrorLine: Decodable { let message: String }
    private struct PreparedLine: Decodable { let settings: String, both_speed: Double? }

    /// A word with the space that belongs before it. Chinese and Japanese have one for every character, without spaces.
    struct Word: Decodable {
        let text: String
        let start, end: Double
    }

    private static func read<T: Decodable>(_ type: T.Type, _ line: Data) -> T? { try? JSONDecoder().decode(type, from: line) }
    private static func kind(_ line: Data) -> String? { read(Line.self, line)?.event }

    private static func take(_ line: Data, into state: OSAllocatedUnfairLock<State>, progress: (Double) -> Void, log: (String) -> Void) {
        switch kind(line) {
        case "ready":
            if let ready = read(ReadyLine.self, line) { log("Cohere Transcribe: \(ready.neural_layers) layers on the Neural Engine. \(ready.note ?? "")") }
        case "part":
            // One that can't be read would leave a hole nobody hears of.
            guard let part = read(PartLine.self, line) else { return state.withLock { $0.failure = "a part it wrote can't be read" } }
            if let segment = segment(part.words) { state.withLock { $0.heard.segments.append(segment) } }
        case "progress":
            guard let line = read(ProgressLine.self, line) else { return }
            if line.neural_layers ?? 0 > 0 { state.withLock { $0.usedNeuralEngine = true } }
            progress(line.seconds)
        case "done":
            let end = read(DoneLine.self, line)
            state.withLock { ($0.done, $0.heard.missing, $0.compiling) = (true, end?.missing ?? 0, end?.compiling == true) }
        case "error":
            let message = read(ErrorLine.self, line)?.message ?? "an error"
            state.withLock { $0.failure = message }
        default: break
        }
    }

    /// One part as a line. A transcript keeps its words apart with spaces, so characters written without any stay together
    /// up to the end of a sentence or a pause, where another voice can take over.
    static func segment(_ heard: [Word]) -> TranscriptSegment? {
        var words: [TranscriptWord] = []
        for word in heard {
            let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if let last = words.last, word.text.first?.isWhitespace == false, !"。！？".contains(last.text.last!), word.start - last.end < 0.5 {
                words[words.count - 1].text += text
                words[words.count - 1].end = max(last.end, word.end)
            } else {
                words.append(TranscriptWord(text: text, start: word.start, end: max(word.start, word.end)))
            }
        }
        guard let first = words.first, let last = words.last else { return nil }
        return TranscriptSegment(track: .system, start: first.start, end: last.end, text: words.map(\.text).joined(separator: " "), words: words,
                                 decodeMilliseconds: 0)
    }
}
#endif
