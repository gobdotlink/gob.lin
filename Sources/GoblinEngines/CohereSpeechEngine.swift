#if os(macOS)
import FluidAudio
import Foundation

/// Cohere Transcribe 2.0 Nano for dictation. It runs in the program that transcribes recordings with it, which stays open while
/// the model is loaded. So unloading gives all of its memory back, and a crash there costs a reload, not gob.lin.
public actor CohereSpeechEngine: PCMSpeechEngine {
    public nonisolated let identifier = SpeechModelCatalog.cohereNano.id
    public nonisolated let maximumWindowSamples = 240_000
    private let directory: URL
    private let program: URL
    private var helper: SpeechHelper?
    private var detector: SpeechActivityDetector?
    /// Set from the moment it has to go, so that a request it ends isn't tried again.
    private var leaving = false
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// In the app it's among its helpers. The command-line tool runs from `.build/<platform>/<configuration>`, and
    /// scripts/build-transcriber.sh puts it into `.build/transcriber-nano`.
    public static let program: URL = {
        let name = "goblin-transcriber-nano"
        let inApp = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(name)")
        guard !FileManager.default.isExecutableFile(atPath: inApp.path), let tool = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return inApp }
        let build = tool.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let built = build.appendingPathComponent("transcriber-nano/\(name)")
        return FileManager.default.isExecutableFile(atPath: built.path) ? built : inApp
    }()

    public init(directory: URL, program: URL = CohereSpeechEngine.program) {
        self.directory = directory
        self.program = program
    }

    public func prepare() async throws {
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        if helper?.isRunning == true, detector != nil { return }
        guard PinnedSpeechModelStore.isDownloaded(model: SpeechModelCatalog.cohereNano, directory: directory) else { throw SpeechRuntimeError.modelNotInstalled }
        guard FileManager.default.isExecutableFile(atPath: program.path) else { throw SpeechRuntimeError.notIncluded }
        let detector = try SpeechActivityDetector.load(beside: directory)
        helper = try await start()
        self.detector = detector
    }

    public func unload() async {
        // Whoever still waits for an answer has been cancelled, and a program that hangs would keep this waiting too.
        leaving = true
        helper?.end()
        await acquire()
        defer {
            leaving = false
            release()
        }
        await helper?.stop()
        helper = nil
        detector = nil
    }

    public func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult {
        guard request.audioFileURL.isFileURL, FileManager.default.isReadableFile(atPath: request.audioFileURL.path),
              try request.audioFileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw RecordedAudioError.invalidFile }
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await recognize(AudioConverter().resampleAudioFile(request.audioFileURL), whole: true, options: request.options)
    }

    public func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult {
        guard samples.count <= maximumWindowSamples else { throw SpeechRuntimeError.windowTooLong }
        guard samples.allSatisfy({ $0.isFinite && abs($0) <= 1 }) else { throw SpeechRuntimeError.invalidSamples }
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await recognize(samples, whole: false, options: options)
    }

    private struct Request: Encodable {
        let samples: Int
        let language: String
        let whole: Bool
    }

    private struct Heard: Decodable {
        struct Word: Decodable { let text: String, start, end: Double }
        let words: [Word]
    }

    private func recognize(_ samples: [Float], whole: Bool, options: RecognitionOptions) async throws -> TranscriptionResult {
        let language = try options.validatedLanguage(for: SpeechModelCatalog.cohereNano)
        guard let detector else { throw SpeechRuntimeError.modelNotInstalled }
        let presence = try await detector.presence(in: samples)
        try Task.checkCancellation()
        guard presence != .notDetected else { return TranscriptionResult(text: "", speechPresence: .notDetected) }
        let request = Request(samples: samples.count, language: language ?? "auto", whole: whole)
        // It works through a minute of sound in a fraction of a second.
        let patience = 20 + Double(samples.count) / 16_000
        let answer: Data
        do { answer = try await running().ask(request, samples, patience: patience) } catch SpeechHelper.Failure.gone {
            // The sound is still here, so a program that crashed gets one more try.
            try Task.checkCancellation()
            guard !leaving else { throw CancellationError() }
            await helper?.stop()
            helper = nil
            answer = try await running().ask(request, samples, patience: patience)
        }
        try Task.checkCancellation()
        let words = try JSONDecoder().decode(Heard.self, from: answer).words
        return TranscriptionResult(text: words.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines), tokens: words.map {
            TranscriptionToken(text: $0.text, startSeconds: $0.start, endSeconds: max($0.start, $0.end), confidence: 1)
        }, speechPresence: presence)
    }

    /// Starts it again if it's gone, also when an earlier try to do that was cancelled.
    private func running() async throws -> SpeechHelper {
        if let helper { return helper }
        let started = try await start()
        helper = started
        return started
    }

    private func start() async throws -> SpeechHelper {
        try await SpeechHelper.start(program, ["dictate", "--model", directory.appendingPathComponent(SpeechModelCatalog.cohereNanoWeights).path])
    }

    private func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    private func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}

/// A program that keeps a model loaded and answers with a line of JSON for each request. It ends when gob.lin does, whose side of
/// the pipe then closes.
final class SpeechHelper: @unchecked Sendable {
    enum Failure: Error, LocalizedError {
        /// It has ended, or kept gob.lin waiting too long and was stopped.
        case gone
        case refused(String)
        var errorDescription: String? {
            switch self {
            case .gone: "The speech model stopped unexpectedly. The recording is kept; try again."
            case .refused(let reason): "The speech model couldn't do this: \(reason)."
            }
        }
    }

    private struct Event: Decodable { let event: String, message: String? }

    private let process = Process()
    private let input = Pipe(), output = Pipe()
    /// Requests are written and answers read here, where waiting holds up nobody else.
    private let queue = DispatchQueue(label: "app.goblin.speech-helper", qos: .userInitiated)
    /// What came after the last whole line. Used on `queue` only.
    private var rest = Data()

    var isRunning: Bool { process.isRunning }

    /// Returns once the model is loaded.
    static func start(_ program: URL, _ arguments: [String], patience: TimeInterval = 120) async throws -> SpeechHelper {
        let helper = SpeechHelper()
        try helper.launch(program, arguments)
        do {
            try await withTaskCancellationHandler {
                while try await helper.perform(patience: patience, { try helper.event() }).event != "ready" {}
            } onCancel: { helper.end() }
            try Task.checkCancellation()
            return helper
        } catch {
            await helper.stop()
            try Task.checkCancellation()
            throw error
        }
    }

    private func launch(_ program: URL, _ arguments: [String]) throws {
        guard FileManager.default.isExecutableFile(atPath: program.path) else { throw SpeechRuntimeError.notIncluded }
        process.executableURL = program
        process.arguments = arguments
        process.environment = ["HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        // Without this macOS may keep it on the slow cores while no window shows.
        process.qualityOfService = .userInitiated
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // Writing to it once it has gone is then an error here, not the end of gob.lin.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
    }

    /// One at a time; the engine sees to that. A cancelled caller still gets the answer, so the next one doesn't.
    func ask(_ request: some Encodable & Sendable, _ samples: [Float], patience: TimeInterval) async throws -> Data {
        let head = try JSONEncoder().encode(request) + Data([0x0A])
        return try await perform(patience: patience) {
            do {
                try self.input.fileHandleForWriting.write(contentsOf: head)
                try self.input.fileHandleForWriting.write(contentsOf: samples.withUnsafeBytes { Data($0) })
            } catch { throw Failure.gone }
            return try self.event().line
        }
    }

    private func perform<T: Sendable>(patience: TimeInterval, _ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let alarm = DispatchWorkItem { self.end() }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + patience, execute: alarm)
                defer { alarm.cancel() }
                continuation.resume(with: Result(catching: body))
            }
        }
    }

    /// The next line it writes.
    private func event() throws -> (event: String, line: Data) {
        while true {
            if let end = rest.firstIndex(of: 0x0A) {
                let line = Data(rest[..<end])
                rest = Data(rest[(end + 1)...])
                guard let said = try? JSONDecoder().decode(Event.self, from: line) else {
                    self.end()
                    throw Failure.gone
                }
                if said.event == "error" { throw Failure.refused(said.message ?? "an error") }
                return (said.event, line)
            }
            let more = output.fileHandleForReading.availableData
            if more.isEmpty { throw Failure.gone }
            rest.append(more)
        }
    }

    /// Its answers end with it, and so does whoever waits for one.
    func end() { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }

    /// Returns once it has gone, and its memory with it.
    func stop() async {
        try? input.fileHandleForWriting.close()
        end()
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                if self.process.processIdentifier > 0 { self.process.waitUntilExit() }
                continuation.resume()
            }
        }
    }
}
#endif
