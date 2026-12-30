import AppKit
import Combine
import CoreML
import CryptoKit
import FluidAudio
import Foundation
import GoblinCore
@testable import GoblinEngines
@testable import GoblinApp
import GoblinMeetings
import SwiftUI
import Synchronization

private struct CheckFailure: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
private func expect(_ value: Bool, _ message: String) throws {
    if !value { throw CheckFailure(message: message) }
}

private actor CheckEngine: PCMSpeechEngine {
    nonisolated let identifier: String
    nonisolated let maximumWindowSamples = 240_000
    var events: [String] = []
    var optionsUsed: [RecognitionOptions] = []
    var failNext = false
    private var compiles = false
    private var compiled: CheckedContinuation<Void, Never>?
    init(_ identifier: String = SpeechModelCatalog.parakeet.id) { self.identifier = identifier }
    func failOnce() { failNext = true }
    /// The next load goes on until `finishCompiling`, whatever is cancelled, as Core ML's does.
    func compileOnce() { compiles = true }
    func finishCompiling() { compiled?.resume(); compiled = nil }
    func prepare() async throws {
        events.append("prepare")
        if compiles {
            compiles = false
            await withCheckedContinuation { compiled = $0 }
        } else { try await Task.sleep(for: .milliseconds(40)) }
        if failNext { failNext = false; throw CheckFailure(message: "Simulated model load failure") }
        events.append("ready")
    }
    func unload() async {
        events.append("unload")
        try? await Task.sleep(for: .milliseconds(40))
        events.append("unloaded")
    }
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult {
        optionsUsed.append(request.options); return .init(text: "recognized")
    }
    func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult {
        optionsUsed.append(options); return .init(text: "recognized")
    }
}

private actor CheckStore: SpeechModelAcquiring {
    nonisolated let directory: URL
    let delay: Duration
    var attempts = 0
    var failNext = false
    var callback: (@Sendable (SpeechModelPreparationProgress) -> Void)?
    init(delay: Duration = .milliseconds(40), directory: URL = URL(fileURLWithPath: "/tmp/model-check-cache")) {
        self.delay = delay; self.directory = directory
    }
    func ensureAvailable(progress: @escaping @Sendable (SpeechModelPreparationProgress) -> Void) async throws -> SpeechModelCacheUse {
        attempts += 1
        callback = progress
        progress(.init(phase: .downloading, fractionCompleted: 0.4))
        try await Task.sleep(for: delay)
        if failNext { failNext = false; throw CheckFailure(message: "Simulated transfer failure") }
        return .cached
    }
    func failOnce() { failNext = true }
    func emitLateProgress() { callback?(.init(phase: .downloading, fractionCompleted: 0.1)) }
    func removeCachedModel() async throws { try await Task.sleep(for: .milliseconds(40)) }
}

private final class DownloadFixtureProtocol: URLProtocol, @unchecked Sendable {
    struct Reply: Sendable {
        let status: Int
        let body: Data
        var headers: [String: String] = [:]
        var suspend = false
        var omitLength = false
    }
    private static let handler = Mutex<(@Sendable (URLRequest) -> Reply)?>(nil)
    static func respond(_ value: @escaping @Sendable (URLRequest) -> Reply) { handler.withLock { $0 = value } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let reply = Self.handler.withLock { $0! }(request)
        var headers = reply.headers
        if !reply.omitLength, headers["Content-Length"] == nil { headers["Content-Length"] = String(reply.body.count) }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: reply.status,
            httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        if !reply.suspend { client?.urlProtocolDidFinishLoading(self) }
    }
    override func stopLoading() {}
}

@main private struct ModelChecks {
    @MainActor static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data("FAIL: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    @MainActor private static func run() async throws {
        if CommandLine.arguments.contains("--real") { try await realCache(); return }
        if let index = CommandLine.arguments.firstIndex(of: "--whisper-real"), CommandLine.arguments.count > index + 1 {
            try await realWhisper(hebrewSpeech: URL(fileURLWithPath: CommandLine.arguments[index + 1])); return
        }
        if let index = CommandLine.arguments.firstIndex(of: "--dictionary-real"), CommandLine.arguments.count > index + 2 {
            try await realDictionary(directory: URL(fileURLWithPath: CommandLine.arguments[index + 1]),
                                     audio: URL(fileURLWithPath: CommandLine.arguments[index + 2])); return
        }
        if let index = CommandLine.arguments.firstIndex(of: "--capture-dictionary"), CommandLine.arguments.count > index + 2 {
            try await captureDictionary(to: URL(fileURLWithPath: CommandLine.arguments[index + 1]),
                                        modelDirectory: URL(fileURLWithPath: CommandLine.arguments[index + 2])); return
        }
        if let index = CommandLine.arguments.firstIndex(of: "--capture"), CommandLine.arguments.count > index + 1 {
            try await capture(to: URL(fileURLWithPath: CommandLine.arguments[index + 1])); return
        }
        if let index = CommandLine.arguments.firstIndex(of: "--capture-real"), CommandLine.arguments.count > index + 1 {
            try await capture(to: URL(fileURLWithPath: CommandLine.arguments[index + 1]), real: true); return
        }
        try await lifecycle()
        for holdsTwoModels in [true, false] { try await switching(holdsTwoModels: holdsTwoModels) }
        try await switchingWhileCompiling()
        try await integrity()
        try downloadProgress()
        try await tokenizerBoundary()
        try whisperSuppression()
        try dictionaryCapacity()
        try await dictionaryRouting()
        try await expandedCatalog()
        try await recordingModel()
        print("PASS catalog, language, switching, leases, idle, cancellation, retry, acquisition and integrity checks")
    }

    /// Recordings stay with the model in use until the one chosen for them is here and has shown that it works.
    @MainActor private static func recordingModel() async throws {
        let name = "model-checks-\(UUID().uuidString)", defaults = UserDefaults(suiteName: name)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: folder) }
        let root = folder.appendingPathComponent("app/models", isDirectory: true), helpers = folder.appendingPathComponent("helpers", isDirectory: true)
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        for program in ["goblin-transcriber", "goblin-transcriber-nano"] {
            try FileManager.default.createSymbolicLink(at: helpers.appendingPathComponent(program), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        }
        var free: Int64 = 16_000_000_000
        func open(helpers: URL) -> RecordingSpeechModel {
            RecordingSpeechModel(defaults: defaults, servicesEnabled: true, root: root, helpers: helpers, chip: "Apple M4 Pro", caches: folder, freeSpace: { free })
        }
        /// Files at the right sizes with nothing in them, as if they had been checked before.
        func pretend(_ model: String, _ manifests: [String], record: String? = "prepared.json") throws {
            let home = root.appendingPathComponent(model, isDirectory: true)
            for file in manifests.flatMap({ SpeechModelAssets.manifest(for: $0).files }) {
                let url = home.appendingPathComponent(file.destination)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: url.path, contents: nil)
                let handle = try FileHandle(forWritingTo: url)
                try handle.truncate(atOffset: UInt64(file.size))
                try handle.close()
            }
            if let record { try Data(#"{"system":"\#(ProcessInfo.processInfo.operatingSystemVersionString)","prepared":{"settings":"s","usesNeuralEngine":true}}"#.utf8).write(to: home.appendingPathComponent(record)) }
        }
        defaults.set("cohere", forKey: RecordingSpeechModel.choiceKey)
        let without = open(helpers: root)
        for choice in [RecordingSpeechModel.Choice.nano, .cohere] {
            guard case .unavailable = without[choice].state else { throw CheckFailure(message: "A build without the transcriber offered it") }
            without.choose(choice)
        }
        try expect(without.active == .parakeet && without.pending == nil, "A model that can't run here was used")
        let empty = open(helpers: helpers)
        try expect(empty[.cohere].state == .notInstalled && empty.active == .parakeet, "A choice whose files are gone was kept")
        try expect(try await empty.transcriber() == nil, "A recording didn't use Parakeet")

        try pretend("cohere-transcribe-2", ["cohere-transcribe-2", "cohere-transcribe-2-neural"])
        let moved = RecordingSpeechModel(defaults: defaults, servicesEnabled: true, root: root, helpers: helpers, chip: "Apple M2", caches: folder)
        let oldEncoder = SpeechModelAssets.manifest(for: "cohere-transcribe-2-neural-fp16").files.reduce(Int64(0)) { $0 + $1.size }
        try expect(moved[.cohere].roomNeeded == oldEncoder + 4_000_000_000, "An incompatible encoder counted as downloaded")
        let full = open(helpers: helpers)
        try expect(full.active == .cohere && full[.nano].state == .notInstalled, "The choice made before there were two didn't keep its model")
        // What macOS compiled is gone: it's made again once, and then only after it was used.
        let program = folder.appendingPathComponent("restores"), fails = folder.appendingPathComponent("fails"), runs = folder.appendingPathComponent("runs")
        try "#!/bin/sh\necho $1 >> '\(runs.path)'\n[ ! -e '\(fails.path)' ]\n".write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        let transcriber = CohereTranscriber(identifier: "cohere-transcribe-2", executable: program, model: root, neural: root, caches: folder)
        func restored(used: Bool = false, compiling: Bool = true) async throws -> Int {
            full.ended(transcriber, used: used, compiling: compiling)
            try await Task.sleep(for: .milliseconds(20))
            for _ in 0..<500 where full.isRepairing { try await Task.sleep(for: .milliseconds(20)) }
            try expect(!full.isRepairing, "Repair never finished")
            return ((try? String(contentsOf: runs, encoding: .utf8)) ?? "").split(separator: "\n").filter { $0 == "restore" }.count
        }
        try expect(try await restored(compiling: false) == 0 && full.offersNeuralEngine, "A copy that isn't missing was made again")
        try expect(try await restored() == 1 && full.offersNeuralEngine, "A missing copy wasn't made again")
        try expect(try await restored(used: true, compiling: false) == 1 && full.offersNeuralEngine, "A copy that works was made again")
        try expect(try await restored() == 2 && full.offersNeuralEngine, "A copy lost after it was used wasn't made again")
        try expect(try await restored() == 2 && !full.offersNeuralEngine, "A copy that never lasts is made again and again")
        // With a byte too little it isn't tried, and no recording compiles either, until there's room. A try that fails is
        // the last one.
        free -= 1
        let next = open(helpers: helpers)
        func tries() async throws -> Int {
            for _ in 0..<500 where next.isRepairing { try await Task.sleep(for: .milliseconds(20)) }
            try expect(!next.isRepairing, "Repair never finished")
            return try String(contentsOf: runs, encoding: .utf8).split(separator: "\n").count
        }
        next.ended(transcriber, used: false, compiling: true)
        try expect(!next.isRepairing && !next.offersNeuralEngine, "A copy was made again without room for it")
        next.repairCopy(transcriber)
        try expect(try await tries() == 2 && !next.offersNeuralEngine, "Without room, the work wasn't left to the GPU")
        free += 1
        var busy = false
        next.isTranscribing = { busy }
        next.whenQuiet = {
            // Another recording started while waiting for dictation.
            if !busy {
                busy = true
                next.whenQuiet = {}
            }
        }
        next.repairCopy(transcriber)
        for _ in 0..<100 where !busy { try await Task.sleep(for: .milliseconds(10)) }
        try expect(busy && (try String(contentsOf: runs, encoding: .utf8)).split(separator: "\n").count == 2, "Repair started during a recording")
        busy = false
        try expect(next.isRepairing && !next.offersNeuralEngine, "Room that came back wasn't noticed, or a recording compiles beside the repair")
        try expect(try await tries() == 3 && next.offersNeuralEngine, "A copy made once there was room isn't used")
        next.ended(transcriber, used: true, compiling: false)
        FileManager.default.createFile(atPath: fails.path, contents: nil)
        next.ended(transcriber, used: false, compiling: true)
        try expect(try await tries() == 4 && !next.offersNeuralEngine && next[.cohere].state == .ready, "A repair that failed didn't leave the work to the GPU")
        try pretend("cohere-transcribe-2-nano", ["cohere-transcribe-2-nano"], record: "prepared-q8q4.json")
        // What's in use goes on while another is fetched, and after that is stopped.
        let model = open(helpers: helpers)
        model.choose(.nano)
        try expect(model.active == .nano && model.pending == nil && open(helpers: helpers).active == .nano, "A model that was ready wasn't used at once")
        model.remove(.cohere)
        try expect(model.active == .nano && model[.nano].state == .ready, "Deleting one model touched the other")
        let left = root.appendingPathComponent("cohere-transcribe-2")
        for _ in 0..<200 where FileManager.default.fileExists(atPath: left.path) { try await Task.sleep(for: .milliseconds(20)) }
        try expect(!FileManager.default.fileExists(atPath: left.path) && model[.cohere].state == .notInstalled, "Delete left files behind")
        model.choose(.cohere)
        try expect(model.pending == .cohere && model.active == .nano, "The model in use changed before the next one was ready")
        model.cancel()
        try expect(model.pending == nil && model.active == .nano && model[.cohere].state == .notInstalled, "A stopped download changed the model in use")
        await model.shutdown()

        // Deleted while a recording is about to use it: that one gets what's in use then, and nothing is left of the model.
        let deleted = open(helpers: helpers), nano = root.appendingPathComponent("cohere-transcribe-2-nano")
        let asked = Task.immediate { try await deleted.transcriber() }
        deleted.remove(.nano)
        try expect(try await asked.value == nil && deleted.active == .parakeet, "A recording failed because its model was deleted")
        for _ in 0..<200 where FileManager.default.fileExists(atPath: nano.path) { try await Task.sleep(for: .milliseconds(20)) }
        try expect(!FileManager.default.fileExists(atPath: nano.path) && deleted[.nano].state == .notInstalled, "A deleted model came back")
        defaults.set("cohere-nano", forKey: RecordingSpeechModel.choiceKey)
        try pretend("cohere-transcribe-2-nano", ["cohere-transcribe-2-nano"], record: "prepared-q8q4.json")

        // Files at the right sizes aren't enough: the first check of their contents finds these out.
        let damaged = open(helpers: helpers)
        try expect(damaged.active == .nano, "A prepared model wasn't found again")
        let used = try? await damaged.transcriber()
        try expect(used == nil, "A damaged model was used")
        guard case .failed = damaged[.nano].state else { throw CheckFailure(message: "A model that can't start stayed ready") }
        try expect(damaged.active == .parakeet && open(helpers: helpers).active == .parakeet, "A model that can't start was used again")
        damaged.remove(.nano)
        for _ in 0..<200 where FileManager.default.fileExists(atPath: nano.path) { try await Task.sleep(for: .milliseconds(20)) }

        try expect(!FileManager.default.fileExists(atPath: nano.path), "A damaged model wasn't deleted")

        // The first Nano that's here is used until dictation has fetched the smaller one, and after that if that one doesn't work.
        try pretend("cohere-transcribe-2-nano", ["cohere-transcribe-2-nano-fp16"])
        defaults.set("cohere-nano", forKey: RecordingSpeechModel.choiceKey)
        let first = open(helpers: helpers), size = SpeechModelAssets.manifest(for: "cohere-transcribe-2-nano-fp16").files.reduce(Int64(0)) { $0 + $1.size }
        try expect(first.active == .nano && first[.nano].downloadBytes == size, "The first Nano wasn't found again")
        try pretend("cohere-transcribe-2-nano", ["cohere-transcribe-2-nano"], record: nil)
        try expect(open(helpers: helpers)[.nano].downloadBytes == size, "The smaller Nano was used before it was checked")
        try pretend("cohere-transcribe-2-nano", [], record: "prepared-q8q4.json")
        try expect(open(helpers: helpers)[.nano].downloadBytes < size, "The smaller Nano wasn't used once it was checked")
        try FileManager.default.removeItem(at: nano.appendingPathComponent("prepared-q8q4.json"))
        // These stand-ins don't have the right contents, so the smaller one is refused.
        _ = try? await first.transcriber()
        try expect(FileManager.default.fileExists(atPath: nano.appendingPathComponent("model/weights.bin").path), "The first Nano was deleted for one that doesn't work")
        // After the first one failed, trying again takes the smaller one.
        try expect(!first.sharesNano, "The first Nano's files aren't dictation's")
        if case .failed = first[.nano].state {} else { throw CheckFailure(message: "A damaged first Nano stayed ready") }
        first.choose(.nano)
        try expect(first.sharesNano && first[.nano].downloadBytes < size, "Trying again took the damaged first Nano instead of the smaller one")
        first.cancel()
        await first.shutdown()
        // Dictation chooses it while the deletion waits for a transcript, so only the first one's files go.
        try pretend("cohere-transcribe-2-nano", ["cohere-transcribe-2-nano-fp16"])
        let older = open(helpers: helpers)
        try expect(older[.nano].state == .ready && !older.sharesNano, "The first Nano wasn't found again")
        var transcribing = true, waits = false
        older.isTranscribing = { waits = true; return transcribing }
        older.remove(.nano)
        for _ in 0..<200 where !waits { try await Task.sleep(for: .milliseconds(20)) }
        try expect(waits, "A model was deleted during a transcript")
        older.dictationUsesNano = { true }
        transcribing = false
        for _ in 0..<200 where !older.sharesNano { try await Task.sleep(for: .milliseconds(20)) }
        try expect(older[.nano].downloadBytes < size, "The first Nano is still offered after it was deleted")
        let kept = try FileManager.default.contentsOfDirectory(atPath: nano.path)
        try expect(kept == ["model-q8q4"], "Deleting it for recordings took dictation's files, or left the first Nano's")
        // Dictation has the smaller one and uses another model now. It's the dictation list's, so it stays too.
        try pretend("cohere-transcribe-2-nano", ["cohere-transcribe-2-nano-fp16"])
        let both = open(helpers: helpers)
        both.remove(.nano)
        for _ in 0..<200 where !both.sharesNano { try await Task.sleep(for: .milliseconds(20)) }
        let stays = try FileManager.default.contentsOfDirectory(atPath: nano.path)
        try expect(stays == ["model-q8q4"], "Deleting the first Nano took the smaller one too")
        // Where nobody has chosen, recordings start with the Nano that dictation has, if it knows this Mac's languages and works here.
        try FileManager.default.removeItem(at: nano)
        func start(_ languages: [String], saved: String? = nil) async throws -> RecordingSpeechModel {
            defaults.removeObject(forKey: RecordingSpeechModel.choiceKey)
            if let saved { defaults.set(saved, forKey: RecordingSpeechModel.choiceKey) }
            let model = open(helpers: helpers)
            model.startWithNano(languages: languages)
            for _ in 0..<500 where model.pending != nil { try await Task.sleep(for: .milliseconds(20)) }
            return model
        }
        func saved() -> String? { defaults.string(forKey: RecordingSpeechModel.choiceKey) }
        try expect(try await start(["en-GB"])[.nano].state == .notInstalled && saved() == nil, "Recordings downloaded Nano without being asked")
        try pretend("cohere-transcribe-2-nano", ["cohere-transcribe-2-nano"], record: nil)
        let refused = try await start(["en-GB"])
        guard case .failed = refused[.nano].state else { throw CheckFailure(message: "Recordings started with a Nano that wasn't checked") }
        try expect(refused.active == .parakeet && saved() == nil, "Recordings started with a Nano that doesn't work")
        refused.startWithNano(languages: ["en-GB"])
        try expect(refused.pending == nil, "A Nano that doesn't work is tried each time dictation loads its model")
        try pretend("cohere-transcribe-2-nano", ["cohere-transcribe-2-nano"], record: "prepared-q8q4.json")
        try expect(try await start(["uk-UA", "en-US"]).active == .parakeet, "Recordings started with a model that doesn't know this Mac's languages")
        try expect(try await start(["en-GB"], saved: "parakeet").active == .parakeet, "Parakeet was chosen for recordings and replaced")
        try expect(try await start(["en-GB"]).active == .nano && saved() == "cohere-nano", "Recordings didn't start with dictation's Nano")
        // Dictation's files went away while recordings used them: the next recording gets Parakeet instead of failing.
        try pretend("cohere-transcribe-2-nano", ["cohere-transcribe-2-nano"], record: "prepared-q8q4.json")
        defaults.set("cohere-nano", forKey: RecordingSpeechModel.choiceKey)
        let shared = open(helpers: helpers)
        try expect(shared.active == .nano, "A prepared model wasn't found again")
        try FileManager.default.removeItem(at: nano.appendingPathComponent("model-q8q4"))
        // While dictation is getting them again, the choice stays.
        shared.dictationUsesNano = { true }
        shared.refresh()
        try expect(try await shared.transcriber() == nil && shared.active == .nano && shared.isNanoGone, "Nano was dropped while dictation was downloading it again")
        // gob.lin is opened again before they're here: that recording gets Parakeet, and the ones after they came get Nano.
        let reopened = open(helpers: helpers)
        reopened.dictationUsesNano = { true }
        try expect(try await reopened.transcriber() == nil && reopened.active == .parakeet, "A recording waited for files that weren't here")
        try pretend("cohere-transcribe-2-nano", ["cohere-transcribe-2-nano"], record: "prepared-q8q4.json")
        reopened.refresh()
        try expect(reopened.active == .nano && reopened[.nano].state == .ready, "The chosen Nano wasn't used again once its files were back")
        try FileManager.default.removeItem(at: nano.appendingPathComponent("model-q8q4"))
        shared.dictationUsesNano = { false }
        try expect(try await shared.transcriber() == nil && shared.active == .parakeet && shared[.nano].state == .notInstalled, "A recording failed because dictation's files were gone")
        let cache = folder.appendingPathComponent("goblin-transcriber")
        let files = root.appendingPathComponent("cohere-transcribe-2")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let unavailable = open(helpers: root)
        unavailable.remove(.cohere)
        for _ in 0..<200 where FileManager.default.fileExists(atPath: cache.path) { try await Task.sleep(for: .milliseconds(20)) }
        try expect(!FileManager.default.fileExists(atPath: cache.path) && !FileManager.default.fileExists(atPath: files.path),
                   "A build without the helper left its files or compiled cache behind")
        let folders = ["Apple M1", "Apple M3 Max", "Apple M4 Pro", "Apple M5", "Apple M6", ""].map { RecordingSpeechModel.encoder(for: $0)?.folder }
        try expect(folders == ["encoder-fp16", "encoder-fp16", "encoder", "encoder", nil, nil], "A chip got another chip's Neural Engine files")
        print("PASS recordings start with Parakeet or dictation's Nano, go on with the model in use until another is ready, and fail where someone sees it")
    }

    @MainActor private static func settle(_ service: SpeechModelService) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while service.isPreparing, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try expect(!service.isPreparing, "Preparation did not settle")
    }

    @MainActor private static func lifecycle() async throws {
        let suite = "app.goblin.model-check.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("unknown-model", forKey: "speechModelID")
        defaults.set(77, forKey: "modelIdleUnloadMinutes")
        let runtime = CheckEngine(), store = CheckStore()
        let service = SpeechModelService(engine: runtime, store: store, defaults: defaults)
        try expect(service.idleTimeout == .fifteenMinutes && service.selectedModel.id == runtime.identifier, "Invalid settings were not healed")
        service.preload()
        let capture = try service.beginSession(), queuedRecognition = try service.beginSession()
        try expect(service.activeSessionCount == 2, "Capture leases must protect before loading")
        _ = try await service.readyEngine(for: capture)
        _ = try await service.readyEngine(for: queuedRecognition)
        let acquisitionCount = await store.attempts
        try expect(acquisitionCount == 1, "Concurrent sessions installed twice")
        service.unloadIfIdle(now: .now.advanced(by: .seconds(7_200)))
        try expect(service.state == .ready, "Unloaded during long capture")
        do { try await service.selectModel(id: runtime.identifier); throw CheckFailure(message: "Changed model during capture") }
        catch SpeechModelServiceError.modelInUse { }
        service.cancelPreparation()
        service.endSession(capture)
        service.unloadIfIdle(now: .now.advanced(by: .seconds(7_200)))
        try expect(service.state == .ready, "Unloaded during queued inference")
        service.endSession(queuedRecognition)
        service.endSession(queuedRecognition)
        service.idleTimeout = .never
        service.unloadIfIdle(now: .now.advanced(by: .seconds(7_200)))
        try expect(service.state == .ready, "Never policy unloaded")
        service.idleTimeout = .fiveMinutes
        service.unloadIfIdle()
        try expect(service.state == .ready, "Lease release did not reset idle")
        service.unloadIfIdle(now: .now.advanced(by: .seconds(301)))
        try expect(service.state == .unloading, "Idle model did not unload")
        let nextCapture = try service.beginSession()
        _ = try await service.readyEngine(for: nextCapture)
        let events = await runtime.events
        try expect(events == ["prepare", "ready", "unload", "unloaded", "prepare", "ready"], "Reload raced idle unload")
        await store.emitLateProgress()
        try await Task.sleep(for: .milliseconds(10))
        try expect(service.state == .ready, "Obsolete download callback overwrote ready state")
        service.endSession(nextCapture)
        do { _ = try await service.readyEngine(for: nextCapture); throw CheckFailure(message: "Expired lease was accepted") }
        catch SpeechModelServiceError.expiredLease { }
        let repair = Task { await service.repair() }
        try await Task.sleep(for: .milliseconds(5))
        do { _ = try service.beginSession(); throw CheckFailure(message: "Capture raced cache replacement") }
        catch SpeechModelServiceError.modelInUse { }
        await repair.value
        try await settle(service)
        try expect(service.state == .ready, "Repair did not restore readiness")
        await service.shutdown()
        try expect(service.state == .stopped, "Shutdown did not drain")
        do { _ = try service.beginSession(); throw CheckFailure(message: "New lease after shutdown") }
        catch SpeechModelServiceError.stopped { }

        let failingStore = CheckStore()
        await failingStore.failOnce()
        let failing = SpeechModelService(engine: CheckEngine(), store: failingStore, defaults: defaults)
        let lease = try failing.beginSession()
        _ = try? await failing.readyEngine(for: lease)
        failing.endSession(lease)
        if case .failed = failing.state { } else { throw CheckFailure(message: "Failure state missing") }
        failing.retry()
        let retryLease = try failing.beginSession()
        _ = try await failing.readyEngine(for: retryLease)
        failing.endSession(retryLease)
        let retryCount = await failingStore.attempts
        try expect(retryCount == 2, "Retry did not rerun acquisition")
        await failing.shutdown()

        let cancelled = SpeechModelService(engine: CheckEngine(), store: CheckStore(), defaults: defaults)
        cancelled.preload()
        cancelled.cancelPreparation()
        try await settle(cancelled)
        try expect(cancelled.state == .cancelled, "Cancel state missing")
        cancelled.retry()
        let resumed = try cancelled.beginSession()
        _ = try await cancelled.readyEngine(for: resumed)
        cancelled.endSession(resumed)
        try expect(cancelled.state == .ready, "Cancelled preparation could not resume")
        await cancelled.shutdown()

        let hotkeyRace = SpeechModelService(engine: CheckEngine(), store: CheckStore(), defaults: defaults)
        hotkeyRace.preload()
        hotkeyRace.cancelPreparation()
        let bufferedCapture = try hotkeyRace.beginSession()
        _ = try await hotkeyRace.readyEngine(for: bufferedCapture)
        try expect(hotkeyRace.state == .ready, "Hotkey joining cancelled preparation did not resume")
        hotkeyRace.endSession(bufferedCapture)
        await hotkeyRace.shutdown()
    }

    @MainActor private static func switching(holdsTwoModels: Bool) async throws {
        let suite = "app.goblin.model-switch-check.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let engines = Dictionary(uniqueKeysWithValues: SpeechModelCatalog.supported.map { ($0.id, CheckEngine($0.id)) })
        let stores = Dictionary(uniqueKeysWithValues: SpeechModelCatalog.supported.map { ($0.id, CheckStore()) })
        let factory: @Sendable (SpeechModelDescriptor) -> SpeechModelRuntime = {
            SpeechModelRuntime(engine: engines[$0.id]!, store: stores[$0.id]!)
        }
        let service = SpeechModelService(defaults: defaults, first: SpeechModelCatalog.parakeet, holdsTwoModels: holdsTwoModels, makeRuntime: factory)
        try expect(service.selectedModel == SpeechModelCatalog.parakeet, "Default model was not selected")
        let initial = try service.beginSession(vocabulary: ["Parakeet"])
        try expect(initial.options.vocabulary.isEmpty, "Parakeet received recognition terms; only Whisper's decoder takes them")
        _ = try await service.readyEngine(for: initial)
        service.endSession(initial)
        try await service.selectModel(id: SpeechModelCatalog.whisperTiny.id)
        try expect(service.selectedModel.id == SpeechModelCatalog.whisperTiny.id && service.state == .ready, "Selection did not activate a different runtime")
        try expect(defaults.string(forKey: "speechModelID") == service.selectedModel.id, "Successful switch was not persisted")
        try service.selectLanguage("ja-JP")
        let first = try service.beginSession(vocabulary: ["Postgres"])
        let runtime = try await service.readyEngine(for: first)
        try expect(runtime.identifier == SpeechModelCatalog.whisperTiny.id, "Selector only changed metadata")
        try service.selectLanguage("fr")
        let second = try service.beginSession(vocabulary: ["CodeRabbit"])
        try expect(first.options.language == "ja" && second.options.language == "fr", "Language change mutated an existing recording")
        try expect(first.options.vocabulary == ["Postgres"] && second.options.vocabulary == ["CodeRabbit"],
                   "Dictionary change mutated an existing recording")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("model-options-\(UUID()).wav")
        try Data([0]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        _ = try await RecordedAudioPipeline(engine: runtime, options: first.options).transcribe(file)
        let options = await engines[SpeechModelCatalog.whisperTiny.id]!.optionsUsed
        try expect(options == [first.options], "Original-file recovery used different language options")
        service.endSession(first); service.endSession(second)
        try service.selectLanguage("ja")
        try await service.selectModel(id: SpeechModelCatalog.parakeet.id)
        try expect(service.preferredLanguage == "ja" && service.recognitionOptions.language == nil, "Unsupported model overwrote language intent")
        try await service.selectModel(id: SpeechModelCatalog.whisperTiny.id)
        try expect(service.recognitionOptions.language == "ja", "Returning to a compatible model lost the preference")

        let turbo = engines[SpeechModelCatalog.whisperTurbo.id]!
        await turbo.failOnce()
        let failure = Task { try await service.selectModel(id: SpeechModelCatalog.whisperTurbo.id) }
        try await waitForSwitch(service)
        try expect(!service.canChangeModel, "Parallel switch remained available")
        let duringDownload = try service.beginSession()
        let downloadRuntime = try await service.readyEngine(for: duringDownload)
        try expect(downloadRuntime.identifier == SpeechModelCatalog.whisperTiny.id, "Candidate download interrupted current-model recording")
        do { try await service.selectModel(id: SpeechModelCatalog.parakeet.id); throw CheckFailure(message: "Two model switches overlapped") }
        catch SpeechModelServiceError.modelInUse { }
        try await Task.sleep(for: .milliseconds(70))
        try expect(service.state == .ready && service.activeSessionCount == 1, "Switch unloaded a leased model")
        service.endSession(duringDownload)
        do { try await failure.value; throw CheckFailure(message: "Model load failure was swallowed") }
        catch let error as CheckFailure { try expect(error.message == "Simulated model load failure", "Unexpected model failure") }
        try expect(service.selectedModel.id == SpeechModelCatalog.whisperTiny.id && service.state == .ready, "Failed switch did not restore the previous runtime")
        try expect(defaults.string(forKey: "speechModelID") == SpeechModelCatalog.whisperTiny.id, "Failed candidate replaced saved selection")
        try expect(service.selectionFailureModelID == SpeechModelCatalog.whisperTurbo.id && service.selectionFailure != nil,
                   "Failed switch lost the model needed to show its retry action after reopening Settings")
        await stores[SpeechModelCatalog.whisperTurbo.id]!.emitLateProgress()
        try await Task.sleep(for: .milliseconds(10))
        try expect(service.state == .ready, "Failed candidate's stale progress overwrote restored state")

        await stores[SpeechModelCatalog.whisperLarge.id]!.failOnce()
        do { try await service.selectModel(id: SpeechModelCatalog.whisperLarge.id); throw CheckFailure(message: "Download failure was swallowed") }
        catch let error as CheckFailure { try expect(error.message == "Simulated transfer failure", "Unexpected download failure") }
        try expect(service.state == .ready && service.selectedModel.id == SpeechModelCatalog.whisperTiny.id, "Download failure stranded the old model")
        let cancellation = Task { try await service.selectModel(id: SpeechModelCatalog.whisperTurbo.id) }
        try await waitForSwitch(service)
        service.cancelPreparation()
        do { try await cancellation.value; throw CheckFailure(message: "Cancelled switch completed") }
        catch is CancellationError { }
        try expect(service.state == .ready && service.canChangeModel && service.selectedModel.id == SpeechModelCatalog.whisperTiny.id,
                   "Cancelled switch did not drain and restore")
        try expect(service.selectionFailureModelID == nil, "Cancellation left an unrelated model marked as failed")
        try expect(service.switchFallback == nil, "Cancellation with a ready model left a setup fallback active")

        let leasedCancellation = Task { try await service.selectModel(id: SpeechModelCatalog.whisperTurbo.id) }
        try await waitForSwitch(service)
        let retained = try service.beginSession()
        service.cancelPreparation()
        do { try await leasedCancellation.value; throw CheckFailure(message: "An old-model lease prevented candidate cancellation") }
        catch is CancellationError { }
        _ = try await service.readyEngine(for: retained)
        try expect(service.state == .ready && service.activeSessionCount == 1, "Candidate cancellation disturbed an active old-model session")
        service.endSession(retained)

        try service.selectLanguage("auto")
        try await service.selectModel(id: SpeechModelCatalog.senseVoice.id)
        let batchOnly = try service.beginSession()
        try expect(batchOnly.options.language == nil && !batchOnly.livePreview && service.preferredLanguage == "auto", "Batch model lost automatic recognition or invented preview")
        service.endSession(batchOnly)
        let relaunched = SpeechModelService(defaults: defaults, first: SpeechModelCatalog.cohereNano, makeRuntime: factory)
        try expect(relaunched.selectedModel.id == SpeechModelCatalog.senseVoice.id && relaunched.recognitionOptions.language == nil, "Restart ignored selected backend")
        await stores[SpeechModelCatalog.whisperLarge.id]!.failOnce()
        do { try await relaunched.selectModel(id: SpeechModelCatalog.whisperLarge.id); throw CheckFailure(message: "Unloaded switch failure was swallowed") }
        catch let error as CheckFailure { try expect(error.message == "Simulated transfer failure", "Unexpected download failure") }
        try expect(relaunched.switchFallback == .failed(modelID: SpeechModelCatalog.whisperLarge.id),
                   "Failed switch from unloaded model did not record setup fallback")
        relaunched.retry()
        try expect(relaunched.switchFallback == nil, "Retrying selected model did not clear setup fallback")
        try expect(relaunched.selectionFailureModelID == SpeechModelCatalog.whisperLarge.id && relaunched.selectionFailure != nil,
                   "Retrying selected model erased failed candidate diagnostics for Advanced")
        await relaunched.shutdown()
        defaults.set("cohere-transcribe", forKey: "speechModelID")
        let excluded = SpeechModelService(defaults: defaults, first: SpeechModelCatalog.cohereNano, makeRuntime: factory)
        try expect(excluded.selectedModel == SpeechModelCatalog.cohereNano
                   && defaults.string(forKey: "speechModelID") == SpeechModelCatalog.cohereNano.id,
                   "An excluded saved model did not recover to the default")
        await excluded.shutdown()
        let shutdownSwitch = Task { try await service.selectModel(id: SpeechModelCatalog.whisperTiny.id) }
        try await waitForSwitch(service)
        await service.shutdown()
        _ = try? await shutdownSwitch.value
        try expect(service.state == .stopped && !service.isPreparing, "Shutdown left candidate work or restored a running service")

        for model in SpeechModelCatalog.supported {
            let manifest = SpeechModelAssets.manifest(for: model.id)
            try expect(model.downloadBytes > 0 && Set(manifest.files.map(\.destination)).count == manifest.files.count, "Catalog contains empty or overlapping assets")
            try expect(manifest.files.allSatisfy { $0.revision.count == 40 && $0.sha256.count == 64 && $0.size >= 0 }, "Catalog has mutable or unverified assets")
            try expect(Set(model.capabilities.languageCodes).count == model.capabilities.languageCodes.count, "Duplicate catalog languages")
            if model.kind == .parakeet {
                let components = Set(manifest.files.map { $0.destination.split(separator: "/").first.map(String.init)! })
                let version = ParakeetSpeechEngine.version(for: model)
                let required = version.hasFusedEncoder ? ModelNames.ASR.requiredModelsFused : ModelNames.ASR.requiredModelsV3(precision: .int8)
                try expect(required.isSubset(of: components), "Pinned assets do not match the loaded encoder precision")
            }
        }
        try expect(SpeechModelCatalog.whisperTiny.capabilities.options(for: "nb-NO").language == "no", "Norwegian alias was lost")
        try expect(SpeechModelCatalog.whisperTiny.capabilities.options(for: "fil").language == "tl", "Filipino alias was lost")
        print("PASS actual backend switching, rollback, cancellation, shutdown, immutable language leases, aliases and pinned catalog")
    }

    /// macOS takes up to a minute to compile a model it hasn't seen, and that can't be stopped.
    @MainActor private static func switchingWhileCompiling() async throws {
        let suite = "app.goblin.model-compile-check.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = SpeechModelCatalog.parakeet, new = SpeechModelCatalog.whisperTurbo
        @MainActor func open(holdsTwoModels: Bool = true, preload: Bool = true) async throws -> (SpeechModelService, CheckEngine, CheckEngine, CheckStore) {
            defaults.set(old.id, forKey: "speechModelID")
            let current = CheckEngine(old.id), candidate = CheckEngine(new.id), download = CheckStore()
            let service = SpeechModelService(defaults: defaults, holdsTwoModels: holdsTwoModels) {
                $0.id == old.id ? SpeechModelRuntime(engine: current, store: CheckStore()) : SpeechModelRuntime(engine: candidate, store: download)
            }
            if preload { service.preload(); try await settle(service) }
            await candidate.compileOnce()
            return (service, current, candidate, download)
        }
        func reached(_ event: String, _ engine: CheckEngine) async throws {
            for _ in 0..<400 where await !engine.events.contains(event) { try await Task.sleep(for: .milliseconds(5)) }
            try expect(await engine.events.contains(event), "The model never got to \(event)")
        }
        @MainActor func dictate(_ service: SpeechModelService, with model: String) async throws {
            let lease = try service.beginSession(), engine = try await service.readyEngine(for: lease)
            try expect(lease.modelID == model && engine.identifier == model, "A dictation got another model than the one it began with")
            try expect(try await engine.transcribe(samples: [0], options: lease.options).text == "recognized", "A dictation lost its text")
            service.endSession(lease)
        }
        @MainActor func refuses(_ service: SpeechModelService) throws {
            do { _ = try service.beginSession(); throw CheckFailure(message: "A dictation began without a model to serve it") }
            catch SpeechModelServiceError.modelInUse { }
        }

        // Dictation goes on through the compile, and the change waits for the last take without refusing the next.
        var (service, current, candidate, _) = try await open()
        let change = Task { [service] in try await service.selectModel(id: new.id) }
        try await reached("prepare", candidate)
        try await dictate(service, with: old.id)
        service.unloadIfIdle(now: .now.advanced(by: .seconds(7_200)))
        try expect(service.state == .ready, "The model in use was unloaded as idle, or stopped being ready, during the change")
        let first = try service.beginSession()
        await candidate.finishCompiling()
        try await reached("ready", candidate)
        try await Task.sleep(for: .milliseconds(20))
        let second = try service.beginSession()
        service.endSession(first)
        try await Task.sleep(for: .milliseconds(20))
        try expect(service.selectedModel.id == old.id && service.pendingModel?.id == new.id, "The model changed during a dictation")
        try expect(try await service.readyEngine(for: second).identifier == old.id, "A dictation lost the model it began with")
        try expect(await current.events == ["prepare", "ready"], "The model in use was let go during a dictation")
        service.endSession(second)
        try await change.value
        try expect(await current.events == ["prepare", "ready", "unload", "unloaded"], "The old model stayed in memory")
        try await dictate(service, with: new.id)
        await service.shutdown()

        // Cancelled: the compile goes on, and nothing else changes models until it's over.
        (service, current, candidate, _) = try await open()
        let cancelled = Task { [service] in try await service.selectModel(id: new.id) }
        try await reached("prepare", candidate)
        service.cancelPreparation()
        try await dictate(service, with: old.id)
        do { try await service.selectModel(id: SpeechModelCatalog.whisperTiny.id); throw CheckFailure(message: "Two model switches overlapped") }
        catch SpeechModelServiceError.modelInUse { }
        await service.repair()
        try expect(service.state == .ready && service.pendingModel?.id == new.id, "A repair ran beside a change")
        await candidate.finishCompiling()
        do { try await cancelled.value; throw CheckFailure(message: "A cancelled change went through") } catch is CancellationError { }
        try expect(await [candidate.events.suffix(1), current.events[...]] == [["unloaded"], ["prepare", "ready"]], "Cancelling kept the new model or let go of the old one")
        try expect(service.state == .ready && service.canChangeModel && service.selectedModel.id == old.id && service.switchFallback == nil, "Cancelling didn't end in the old model")
        try await dictate(service, with: old.id)
        // Failed, then quit during the compile.
        await candidate.failOnce()
        do { try await service.selectModel(id: new.id); throw CheckFailure(message: "A failed change went through") }
        catch let error as CheckFailure { try expect(error.message == "Simulated model load failure", error.message) }
        try expect(await [candidate.events.suffix(1), current.events[...]] == [["unloaded"], ["prepare", "ready"]], "A failure kept the new model or let go of the old one")
        try expect(service.state == .ready && service.selectionFailureModelID == new.id, "A failure didn't end in the old model")
        let seen = await candidate.events.count
        await candidate.compileOnce()
        let quit = Task { [service] in try await service.selectModel(id: new.id) }
        for _ in 0..<400 where await candidate.events.count == seen { try await Task.sleep(for: .milliseconds(5)) }
        let shutdown = Task { [service] in await service.shutdown() }
        try await Task.sleep(for: .milliseconds(20))
        await candidate.finishCompiling()
        await shutdown.value
        _ = try? await quit.value
        try expect(await [candidate.events.last, current.events.last] == ["unloaded", "unloaded"] && service.state == .stopped, "Quitting left a model loaded")

        // Unloaded as idle, the current model comes back for the change, also while the new one downloads.
        var download: CheckStore
        (service, current, candidate, download) = try await open()
        service.unloadIfIdle(now: .now.advanced(by: .seconds(7_200)))
        for _ in 0..<400 where service.state != .unloaded { try await Task.sleep(for: .milliseconds(5)) }
        let woken = Task { [service] in try await service.selectModel(id: new.id) }
        for _ in 0..<400 where await download.attempts == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try await dictate(service, with: old.id)
        try await reached("prepare", candidate)
        try await dictate(service, with: old.id)
        await candidate.finishCompiling()
        try await woken.value
        try expect(await current.events.last == "unloaded" && service.selectedModel.id == new.id, "The old model stayed in memory")
        await service.shutdown()

        // With little memory the old model goes first, as it does when none has worked yet.
        for loaded in [true, false] {
            (service, current, candidate, _) = try await open(holdsTwoModels: !loaded, preload: loaded)
            let change = Task { [service] in try await service.selectModel(id: new.id) }
            try await reached("prepare", candidate)
            try expect(await current.events == (loaded ? ["prepare", "ready", "unload", "unloaded"] : ["unload", "unloaded"]), "Two models were in memory")
            if case .preparing = service.state { } else { throw CheckFailure(message: "Settings doesn't show that no model is ready") }
            try refuses(service)
            await candidate.finishCompiling()
            try await change.value
            try await dictate(service, with: new.id)
            await service.shutdown()
        }
        print("PASS dictation goes on while a new model downloads and compiles, through cancelling, failing, quitting and an idle unload")
    }

    @MainActor private static func waitForSwitch(_ service: SpeechModelService) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while service.pendingModel == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        try expect(service.pendingModel != nil, "Switch did not start")
    }

    private static func integrity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("model-assets-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = Data("fixture".utf8)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let asset = SpeechModelAsset(repository: "test/speech", revision: String(repeating: "a", count: 40),
                                     path: "vocab.json", destination: "vocab.json", size: Int64(data.count), sha256: digest)
        let manifest = SpeechModelManifest(languages: ["en"], files: [asset])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DownloadFixtureProtocol.self]
        let destination = directory.appendingPathComponent(asset.destination)
        DownloadFixtureProtocol.respond { request in
            precondition(request.value(forHTTPHeaderField: "Accept-Encoding") == "gzip", "Text should allow compression")
            return .init(status: 200, body: data)
        }
        let store = SpeechArtifactCache(directory: directory, manifest: manifest, configuration: configuration)
        try expect(try await store.ensureAvailable(progress: { _ in }) == .installed, "Fresh verified acquisition failed")
        try expect(try Data(contentsOf: destination) == data, "Installed bytes differ from upstream hash")
        DownloadFixtureProtocol.respond { _ in .init(status: 400, body: Data()) }
        let reopened = SpeechArtifactCache(directory: directory, manifest: manifest, configuration: configuration)
        try expect(try await reopened.ensureAvailable(progress: { _ in }) == .cached, "Offline cache needed network")
        try Data("changed".utf8).write(to: destination)
        do {
            _ = try await SpeechArtifactCache(directory: directory, manifest: manifest, configuration: configuration).ensureAvailable(progress: { _ in })
            throw CheckFailure(message: "Same-size cache corruption was accepted")
        } catch SpeechModelStoreError.invalidCache { }
        try await store.remove()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let partial = destination.appendingPathExtension("partial")
        try data.prefix(3).write(to: partial)
        DownloadFixtureProtocol.respond { request in
            precondition(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity", "Range needs file offsets")
            precondition(request.value(forHTTPHeaderField: "Range") == "bytes=3-", "Interrupted transfer did not resume")
            return .init(status: 206, body: data.dropFirst(3), headers: ["Content-Range": "bytes 3-6/7"])
        }
        try await ModelAssetDownload.download(asset, to: destination, connection: .init(configuration: configuration), progress: { _ in })
        try expect(try Data(contentsOf: destination) == data, "Range resume duplicated or lost bytes")
        try FileManager.default.removeItem(at: destination)
        try data.prefix(3).write(to: partial)
        DownloadFixtureProtocol.respond { _ in .init(status: 200, body: data) }
        try await ModelAssetDownload.download(asset, to: destination, connection: .init(configuration: configuration), progress: { _ in })
        try expect(try Data(contentsOf: destination) == data, "Ignored Range did not restart safely")
        try FileManager.default.removeItem(at: destination)
        try data.write(to: partial)
        DownloadFixtureProtocol.respond { _ in .init(status: 400, body: Data()) }
        try await ModelAssetDownload.download(asset, to: destination, connection: .init(configuration: configuration), progress: { _ in })
        try expect(try Data(contentsOf: destination) == data, "Complete partial was not verified locally")
        try FileManager.default.removeItem(at: destination)
        DownloadFixtureProtocol.respond { _ in .init(status: 200, body: Data("changed".utf8)) }
        do {
            try await ModelAssetDownload.download(asset, to: destination, connection: .init(configuration: configuration), progress: { _ in })
            throw CheckFailure(message: "Wrong upstream hash was accepted")
        } catch ModelAssetDownloadError.invalidDigest { }
        try expect(!FileManager.default.fileExists(atPath: partial.path) && !FileManager.default.fileExists(atPath: destination.path), "Corrupt transfer was promoted or retained")
        let stream = Data(repeating: 0x62, count: 262_144)
        let streamDigest = SHA256.hash(data: stream).map { String(format: "%02x", $0) }.joined()
        let streamAsset = SpeechModelAsset(repository: asset.repository, revision: asset.revision, path: asset.path,
                                          destination: asset.destination, size: Int64(stream.count), sha256: streamDigest)
        // Early EOF without a transport error. Re-request only the unseen suffix.
        let first = Mutex(true)
        DownloadFixtureProtocol.respond { request in
            if first.withLock({ flag in defer { flag = false }; return flag }) {
                return .init(status: 200, body: stream.prefix(196_608), omitLength: true)
            }
            precondition(request.value(forHTTPHeaderField: "Range") == "bytes=196608-", "Short response was discarded")
            return .init(status: 206, body: stream.dropFirst(196_608), headers: ["Content-Range": "bytes 196608-262143/262144"])
        }
        try await ModelAssetDownload.download(streamAsset, to: destination, connection: .init(configuration: configuration), progress: { _ in })
        try expect(try Data(contentsOf: destination) == stream, "Short response did not resume correctly")
        try FileManager.default.removeItem(at: destination)
        let streamedPrefix = 65_536
        DownloadFixtureProtocol.respond { _ in .init(status: 200, body: stream.prefix(streamedPrefix), headers: ["Content-Length": "262144"], suspend: true) }
        let cancel = Task { try await ModelAssetDownload.download(streamAsset, to: destination, connection: .init(configuration: configuration), progress: { _ in }) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ModelAssetDownload.fileSize(partial) != Int64(streamedPrefix), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        cancel.cancel()
        do { try await cancel.value; throw CheckFailure(message: "Cancelled transfer completed") }
        catch is CancellationError { }
        try expect(try Data(contentsOf: partial) == stream.prefix(streamedPrefix), "Cancellation discarded received bytes")
        DownloadFixtureProtocol.respond { _ in .init(status: 206, body: stream.dropFirst(streamedPrefix), headers: ["Content-Range": "bytes 65536-262143/262144"]) }
        try await ModelAssetDownload.download(streamAsset, to: destination, connection: .init(configuration: configuration), progress: { _ in })
        try expect(try Data(contentsOf: destination) == stream, "Cancelled transfer could not resume")
        let outside = root.appendingPathComponent("outside.bin")
        try data.write(to: outside)
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: outside)
        do {
            _ = try await SpeechArtifactCache(directory: directory, manifest: manifest, configuration: configuration).ensureAvailable(progress: { _ in })
            throw CheckFailure(message: "Model cache followed an external symlink")
        } catch SpeechModelStoreError.invalidDirectory { }
        let unsafe = SpeechModelAsset(repository: asset.repository, revision: asset.revision, path: asset.path,
                                      destination: "../outside.bin", size: asset.size, sha256: asset.sha256)
        do {
            _ = try await SpeechArtifactCache(directory: directory, manifest: .init(languages: [], files: [unsafe]), configuration: configuration).ensureAvailable(progress: { _ in })
            throw CheckFailure(message: "Manifest escaped the dedicated cache")
        } catch SpeechModelStoreError.invalidDirectory { }
        print("PASS direct download, offline validation, corruption rejection, Range restart/resume, complete partial, cancellation and path boundaries")
    }

    private static func downloadProgress() throws {
        let start = ContinuousClock.now
        var trickle = ModelDownloadProgressWindow(now: start)
        try trickle.record(bytes: 1, at: start.advanced(by: .seconds(119)))
        do {
            try trickle.record(bytes: 1, at: start.advanced(by: .seconds(120)))
            throw CheckFailure(message: "A trickling transfer reset the useful-progress deadline")
        } catch let error as URLError { try expect(error.code == .timedOut, "Slow transfer was not retryable") }
        var healthy = ModelDownloadProgressWindow(now: start)
        try healthy.record(bytes: 1_048_576, at: start.advanced(by: .seconds(120)))
        try healthy.record(bytes: 1, at: start.advanced(by: .seconds(239)))
        do {
            try healthy.record(bytes: 1, at: start.advanced(by: .seconds(240)))
            throw CheckFailure(message: "Earlier useful progress hid a later stalled transfer")
        } catch let error as URLError { try expect(error.code == .timedOut, "Later stall was not retryable") }
        print("PASS trickling download deadline, useful-progress reset and retryable timeout")
    }

    private static func realCache() async throws {
        let store = ParakeetModelStore(directory: try ParakeetModelStore.defaultDirectory())
        ModelHub.offlineMode = true
        defer { ModelHub.offlineMode = false }
        let start = ContinuousClock.now
        let cache = try await store.ensureAvailable { progress in print("Cache phase: \(progress.phase)") }
        let runtime = ParakeetSpeechEngine(modelDirectory: store.directory)
        let first = ContinuousClock.now
        try await runtime.prepare()
        let firstDuration = first.duration(to: .now)
        await runtime.unload()
        let reload = ContinuousClock.now
        _ = try await store.ensureAvailable(progress: { _ in })
        try await runtime.prepare()
        print("Real offline cache=\(cache.rawValue), total validation=\(start.duration(to: .now)), initial local load=\(firstDuration), cached unload/reload=\(reload.duration(to: .now))")
        await runtime.unload()
    }

    private static func realWhisper(hebrewSpeech: URL) async throws {
        let engine = WhisperSpeechEngine(model: SpeechModelCatalog.whisperTiny,
            directory: SpeechRuntimeFactory.directory(for: SpeechModelCatalog.whisperTiny))
        try await engine.prepare()
        for language in ["he", nil] as [String?] {
            let result = try await engine.transcribe(.init(audioFileURL: hebrewSpeech, options: .init(language: language)))
            try expect(result.text.range(of: "[\\u0590-\\u05FF]", options: .regularExpression) != nil,
                       "Hebrew speech did not produce Hebrew in \(language ?? "auto") mode")
            try expect(!result.text.contains("[BLANK_AUDIO]"), "Non-speech annotation escaped model suppression")
        }
        let silence = try await engine.transcribe(samples: [Float](repeating: 0, count: 32_000), options: .init(language: "he"))
        try expect(silence.text.isEmpty && silence.speechPresence == .notDetected, "Silent input generated text")
        if let index = CommandLine.arguments.firstIndex(of: "--short-speech"), CommandLine.arguments.count > index + 1 {
            let file = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            let samples = try AudioConverter().resampleAudioFile(file)
            try expect(!samples.isEmpty && samples.count <= 16_000, "Short-speech fixture exceeds one second")
            let pcm = try await engine.transcribe(samples: samples, options: .init(language: "en"))
            let recorded = try await engine.transcribe(.init(audioFileURL: file, options: .init(language: "en")))
            guard case .detected = pcm.speechPresence else { throw CheckFailure(message: "Short fixture contains no detected speech") }
            try expect(!pcm.text.isEmpty && !recorded.text.isEmpty,
                       "Short speech-positive PCM or file skipped decoding")
            print("PASS real Whisper short speech on PCM and file paths (\(samples.count) samples)")
        }
        await engine.unload()
        try await engine.prepare()
        let reloaded = try await engine.transcribe(.init(audioFileURL: hebrewSpeech, options: .init(language: "he")))
        try expect(reloaded.text.range(of: "[\\u0590-\\u05FF]", options: .regularExpression) != nil,
                   "Unload/reload lost multilingual decoding")
        await engine.unload()
        print("PASS real Whisper Tiny Hebrew, automatic detection, silence and local unload/reload")
    }

    private static func whisperSuppression() throws {
        for endToken in [50256, 50257] {
            let config = try JSONDecoder().decode(WhisperGenerationConfiguration.self,
                from: Data("{\"suppress_tokens\":[58,59,90,91],\"begin_suppress_tokens\":[220,\(endToken)]}".utf8))
            let options = try config.decodingOptions(vocabularySize: 51865)
            try expect(!options.suppressBlank && options.suppressTokens == [58, 59, 90, 91] && options.skipSpecialTokens,
                       "Published non-speech suppression was lost or inferred whitespace suppression was used")
            let sampleBegin = endToken == 50256 ? 2 : 4
            let filter = WhisperBeginSuppressionFilter(tokens: config.beginSuppressTokens, sampleBegin: sampleBegin)
            let logits = try MLMultiArray(shape: [1, 1, 51865], dataType: .float16)
            logits[220] = 1; logits[endToken] = 1; logits[100] = 1
            _ = filter.filterLogits(logits, withTokens: [Int](repeating: 0, count: sampleBegin))
            try expect(logits[220].floatValue == -.infinity && logits[endToken].floatValue == -.infinity
                       && logits[100].floatValue == 1, "First-token filter suppressed the wrong published IDs")
            logits[220] = 1; logits[endToken] = 1
            _ = filter.filterLogits(logits, withTokens: [Int](repeating: 0, count: sampleBegin + 1))
            try expect(logits[220].floatValue == 1 && logits[endToken].floatValue == 1,
                       "First-token suppression prevented later spaces or end-of-text")
        }
        for json in ["{\"suppress_tokens\":[-1],\"begin_suppress_tokens\":[]}",
                     "{\"suppress_tokens\":[51865],\"begin_suppress_tokens\":[]}",
                     "{\"suppress_tokens\":[],\"begin_suppress_tokens\":[51865]}"] {
            let config = try JSONDecoder().decode(WhisperGenerationConfiguration.self, from: Data(json.utf8))
            do {
                _ = try config.decodingOptions(vocabularySize: 51865)
                throw CheckFailure(message: "Invalid suppression configuration reached decoding")
            } catch SpeechModelStoreError.invalidCache { }
        }
        print("PASS Whisper published suppression, English/multilingual first-token mapping and invalid-token rejection")
    }

    @MainActor private static func dictionaryCapacity() throws {
        // Character tokens make the exact boundary, separator cost and whole-entry behavior explicit.
        let encode: (String) -> [Int] = { $0.utf8.map(Int.init) }
        let empty = try WhisperDictionary.prompt(terms: [], encode: encode)
        try expect(empty.tokens.isEmpty && empty.usage.excluded.isEmpty, "Empty dictionary generated a prompt")
        let first = "A" + String(repeating: "x", count: WhisperDictionary.tokenLimit - 2)
        let boundary = try WhisperDictionary.prompt(terms: [first, "Z"], encode: encode)
        try expect(boundary.tokens.count == WhisperDictionary.tokenLimit && boundary.usage.included == [first]
                   && boundary.usage.excluded == ["Z"], "Exact-fit entry or separator boundary was truncated")
        let oversized = "A" + String(repeating: "x", count: WhisperDictionary.tokenLimit)
        let rejected = try WhisperDictionary.prompt(terms: [oversized, "Z"], encode: encode)
        try expect(rejected.tokens.isEmpty && rejected.usage.excluded == [oversized, "Z"],
                   "Oversized first entry was split or later terms silently jumped the cutoff")
        let ordered = try WhisperDictionary.prompt(terms: ["Zoo", "Beta", "alpha"], encode: encode)
        try expect(ordered.usage.included == ["Zoo", "Beta", "alpha"] && ordered.tokens == encode(" Zoo, Beta, alpha"),
                   "Dictionary prompt reordered the priority order it was given")
        // One-character terms fit the token limit, so only the active limit cuts the last one.
        let many = Array("abcdefghijklmnopqrstuvwxyz0123456789".prefix(DictionaryScope.activeLimit + 1)).map(String.init)
        let capped = try WhisperDictionary.prompt(terms: many, encode: encode)
        try expect(capped.usage.included == Array(many.dropLast()) && capped.usage.excluded == [many.last!],
                   "Dictionary prompt sent more terms than the active limit")
        let legacy = try JSONDecoder().decode(RecognitionOptions.self, from: Data("{\"language\":\"en\"}".utf8))
        try expect(legacy == .init(language: "en"), "Old recognition options no longer decode")
        // Options saved while Parakeet's dictionary correction existed carry a key that is now ignored.
        let corrected = try JSONDecoder().decode(RecognitionOptions.self,
            from: Data(#"{"language":"en","vocabulary":["Kalikin"],"dictionaryCorrection":true}"#.utf8))
        try expect(corrected == .init(language: "en", vocabulary: ["Kalikin"]), "Options saved with dictionary correction no longer decode")
        for model in SpeechModelCatalog.supported {
            try expect(model.capabilities.customVocabulary == (model.kind == .whisper), "Native dictionary capability routed to another backend")
        }
        for (word, known) in [("lunch", true), ("manages", true), ("Monday", true), ("lunch,", true), ("Kalican", false), ("postgas", false)] {
            try expect(TermSuggestions.isKnownEnglishWord(word) == known, "Spell checker disagrees about \(word)")
        }
        for type in [MLMultiArrayDataType.float16, .float32, .double] {
            let original = try MLMultiArray(shape: [8, 4], dataType: type)
            for index in 0..<32 { original[index] = NSNumber(value: index) }
            let shifted = try WhisperDictionarySegmentSeeker.alignmentView(original, dropping: 3)
            try expect(shifted.shape == [5, 4] && shifted[0].intValue == 12 && shifted[19].intValue == 31,
                       "Alignment prefix removal reads the wrong rows")
            original[12] = 99
            try expect(shifted[0].intValue == 99, "Alignment view unexpectedly copied its cache")
        }
        print("PASS dictionary whole-entry capacity, stable order, legacy options, backend gating and alignment strides")
    }

    /// Only Whisper's decoder takes preferred spellings; every other model leaves terms to aliases and Cleanup.
    @MainActor private static func dictionaryRouting() async throws {
        let suite = "app.goblin.dictionary-routing-check.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let engines = Dictionary(uniqueKeysWithValues: SpeechModelCatalog.supported.map { ($0.id, CheckEngine($0.id)) })
        let service = SpeechModelService(defaults: defaults, makeRuntime: {
            SpeechModelRuntime(engine: engines[$0.id]!, store: CheckStore())
        })
        service.preload()
        try await settle(service)
        for model in [SpeechModelCatalog.parakeet, SpeechModelCatalog.whisperTiny, SpeechModelCatalog.parakeetUltra, SpeechModelCatalog.parakeetCompact] {
            if service.selectedModel.id != model.id { try await service.selectModel(id: model.id) }
            let lease = try service.beginSession(vocabulary: ["Kalikin"])
            try expect(lease.options.vocabulary == (model.capabilities.customVocabulary ? ["Kalikin"] : []),
                       "\(model.name) received the wrong recognition terms")
            service.endSession(lease)
        }
        await service.shutdown()
        print("PASS dictionary terms reach recognition through Whisper's prompt only")
    }

    private static func realDictionary(directory: URL, audio: URL) async throws {
        let model: SpeechModelDescriptor
        if let index = CommandLine.arguments.firstIndex(of: "--model"), CommandLine.arguments.count > index + 1,
           let selected = SpeechModelCatalog.model(id: CommandLine.arguments[index + 1]) { model = selected }
        else { model = SpeechModelCatalog.whisperTurbo }
        let engine = WhisperSpeechEngine(model: model, directory: directory)
        try await engine.prepare()
        let samples = try AudioConverter().resampleAudioFile(audio)
        let terms = ["CodeRabbit", "Postgres", "Kalikin"]
        let options = RecognitionOptions(language: "en", vocabulary: terms)
        let preview = try await WhisperSpeechEngine.dictionaryUsage(terms: terms, model: model, directory: directory)
        let file = try await engine.transcribe(.init(audioFileURL: audio, options: options))
        let pcm = try await engine.transcribe(samples: samples, options: options)
        for result in [file, pcm] {
            try expect(!result.text.isEmpty && !result.tokens.isEmpty, "Dictionary prompting discarded recognized speech or word timing")
            try expect(result.dictionaryUsage == preview, "Recognition and Dictionary settings disagree about included terms")
            try expect(result.tokens.allSatisfy { $0.startSeconds.isFinite && $0.endSeconds.isFinite && $0.startSeconds >= 0
                && $0.endSeconds > $0.startSeconds && $0.endSeconds <= Double(samples.count) / 16_000 + 0.1 },
                "Prompted recognition returned invalid word timing")
        }
        let clean = try await engine.transcribe(samples: samples, options: .init(language: "en"))
        try expect(clean.dictionaryUsage?.included.isEmpty == true && !clean.text.isEmpty && !clean.tokens.isEmpty,
                   "A previous session's dictionary leaked into an empty-dictionary session")
        let silence = try await engine.transcribe(samples: [Float](repeating: 0, count: 16_000), options: options)
        try expect(silence.text.isEmpty && silence.dictionaryUsage == preview, "Dictionary produced words from silence")
        let automatic = try await engine.transcribe(samples: samples, options: .init(vocabulary: terms))
        try expect(!automatic.text.isEmpty && !automatic.tokens.isEmpty && automatic.dictionaryUsage == preview,
                   "Automatic language detection lost the dictionary or its word alignment")
        let live = LiveTranscriber(engine: Task<any PCMSpeechEngine, Error> { engine }, options: options)
        await live.append(samples, at: 0)
        let finished = try await live.finish()
        try expect(finished?.text.isEmpty == false, "Prompted live recognition required recovery or discarded its final text")
        if let index = CommandLine.arguments.firstIndex(of: "--long-file"), CommandLine.arguments.count > index + 1 {
            let file = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            let result = try await engine.transcribe(.init(audioFileURL: file, options: options))
            try expect(result.tokens.last?.endSeconds ?? 0 > 30 && result.text.lowercased().contains("order to the store"),
                       "Missing final-window speech or timing (last word: \(result.tokens.last?.endSeconds ?? 0)s; ending: \(result.text.suffix(90)))")
            print("PASS prompted long-file word timing through \(result.tokens.last!.endSeconds) seconds and final-window speech")
        }
        print("PASS real prompted Whisper file/PCM word timing, shared tokenizer preview, request isolation and silence; \(file.text)")
        await engine.unload()
    }

    private static func tokenizerBoundary() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("local-tokenizer-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var rejected = false
        do { _ = try await WhisperSpeechEngine.validateLocalTokenizer(model: SpeechModelCatalog.whisperTiny, directory: directory) }
        catch { rejected = true }
        try expect(rejected, "Missing tokenizer was allowed to enter the SDK network fallback")
        let conflicting = directory.appendingPathComponent("models/openai/whisper-tiny")
        try FileManager.default.createDirectory(at: conflicting, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: conflicting.appendingPathComponent("tokenizer.json"))
        do {
            _ = try await WhisperSpeechEngine.validateLocalTokenizer(model: SpeechModelCatalog.whisperTiny, directory: directory)
            throw CheckFailure(message: "A stale Hub tokenizer overrode the pinned local tokenizer")
        } catch SpeechModelStoreError.invalidCache { }
        print("PASS local tokenizer preflight and stale Hub-cache rejection")
    }

    private static func expandedCatalog() async throws {
        let all = SpeechModelCatalog.supported
        try expect(all.count == 18 && Set(all.map(\.id)).count == 18, "Expanded catalog contains missing or duplicate models")
        try expect(SpeechModelCatalog.recommended.count == 5, "Recommendation shortlist expanded with the full catalog")
        let japanese = SpeechModelCatalog.matching(language: "ja-JP", livePreviewOnly: true)
        try expect(japanese.contains(SpeechModelCatalog.nemotron) && !japanese.contains(SpeechModelCatalog.senseVoice)
                   && !japanese.contains(SpeechModelCatalog.whisperTinyEnglish), "Language/preview filters admit incompatible models")
        let englishTiny = SpeechModelCatalog.matching(query: "tiny english-only", language: "en")
        try expect(englishTiny == [SpeechModelCatalog.whisperTinyEnglish], "Catalog search lost the English-only choice")
        try expect(SpeechModelCatalog.matching(query: "does-not-exist").isEmpty, "Catalog search hides its empty result")
        try expect(SpeechModelCatalog.matching(recommendedOnly: true) == SpeechModelCatalog.recommended, "Recommendation filtering changes order or membership")
        for model in all {
            let directory = URL(fileURLWithPath: "/tmp/missing-expanded-model-\(UUID())/\(model.cacheFolder)")
            let runtime = SpeechRuntimeFactory.make(model, directory: directory)
            try expect(runtime.engine.identifier == model.id, "Catalog selection uses the wrong inference adapter")
            do { try await runtime.engine.prepare(); throw CheckFailure(message: "Missing model entered inference or acquisition") }
            catch SpeechRuntimeError.modelNotInstalled { }
            if model.capabilities.languageControl == .fixed {
                try expect(model.capabilities.options(for: "ja").language == "en" && !model.capabilities.automaticLanguage,
                           "A fixed English model advertises automatic detection or changes language")
                try expect(RecognitionOptions().validatedLanguage(for: model) == "en", "A monolingual default requires manual language setup")
            }
            if model.kind == .whisper {
                let variant = WhisperSpeechEngine.variant(for: model)
                let repository = SpeechModelAssets.manifest(for: model.id).files.first { $0.destination == "tokenizer.json" }!.repository
                try expect(repository == "openai/whisper-\(variant.description)", "Whisper uses another size's tokenizer")
            }
        }
        try expect(ParakeetSpeechEngine.version(for: SpeechModelCatalog.parakeetCompact).decoderLayers == 1,
                   "Compact transducer uses the larger model's decoder state")
        let indices = try [nil, "zh", "en", "yue", "ja", "ko"].map { try SenseVoiceSpeechEngine.languageIndex($0) }
        try expect(indices == [0, 3, 4, 7, 11, 12], "SenseVoice hints use token IDs instead of query indices")
        let dictionary = ["en": 0, "ja-JP": 10, "zh-CN": 4, "no": 27, "nb-NO": 103]
        try expect(NemotronSpeechEngine.promptLanguage("ja", dictionary: dictionary) == "ja-JP", "Bare language silently falls back to automatic Nemotron recognition")
        try expect(NemotronSpeechEngine.promptLanguage("no", dictionary: dictionary) == "nb-NO", "Bokmål uses an unsupported generic Norwegian prompt")
        do { _ = try NemotronSpeechEngine.promptLanguage("ko", dictionary: dictionary); throw CheckFailure(message: "A missing language prompt was ignored") }
        catch SpeechRuntimeError.unsupportedLanguage { }
        try expect(!SpeechModelCatalog.nemotron.capabilities.languageCodes.contains("th"), "Adaptation-only language is offered without trained weights")
        let windows = Mutex<[(Int, Float?)]>([])
        var samples = [Float](repeating: 0.1, count: 1_040_000)
        samples[samples.count - 1] = 0.2
        let transcript = try await SenseVoiceSpeechEngine.decodeWindows(samples) { audio in
            windows.withLock { $0.append((audio.count, audio.last)) }
            return "重复完整句子测试文本"
        }
        try expect(windows.withLock { $0.count == 3 && $0.allSatisfy { $0.0 <= 480_000 } && $0.last?.1 == 0.2 },
                   "SenseVoice long-file windows truncate the recording's tail")
        try expect(transcript == "重复完整句子测试文本 重复完整句子测试文本 重复完整句子测试文本", "Whole repeated hypotheses were erased")
        try expect(SenseVoiceSpeechEngine.merge("开头这些中文字符用于确认接缝", "这些中文字符用于确认接缝然后是结尾", overlapping: true)
                   == "开头这些中文字符用于确认接缝然后是结尾", "CJK overlap failed without whitespace word boundaries")
        try expect(SenseVoiceSpeechEngine.merge("hello repeated phrase", "hello repeated phrase", overlapping: false)
                   == "hello repeated phrase hello repeated phrase", "Repetition after silence was erased")
        print("PASS expanded recommendations/search, factory routing, fixed languages, tokenizer variants, decoder shapes, hints and long-file tails")
    }

    @MainActor private static func captureDictionary(to directory: URL, modelDirectory: URL) async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("dictionary-layout-\(UUID())")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let suite = "app.goblin.dictionary-layout.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = CheckStore(directory: modelDirectory)
        let service = SpeechModelService(defaults: defaults, makeRuntime: { model in
            SpeechModelRuntime(engine: CheckEngine(model.id), store: store)
        })
        let repository = DictionaryRepository(url: scratch.appendingPathComponent("dictionary.json"))
        try repository.save([DictionaryEntry(spelling: "CodeRabbit", aliases: ["code rabbit"]),
                             DictionaryEntry(spelling: "Postgres"), DictionaryEntry(spelling: "Kalikin")])
        let model = DictionaryModel(repository: repository, defaults: defaults)
        @MainActor func shoot(_ name: String, dark: Bool, accessible: Bool = false, height: CGFloat = 700, place: DictionaryPlace = .everywhere) async throws {
            app.appearance = NSAppearance(named: accessible
                ? (dark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua)
                : (dark ? .darkAqua : .aqua))
            let host = NSHostingView(rootView: Form { DictionarySettingsView(model: model, service: service, defaults: defaults, place: place) }
                .formStyle(PlateFormStyle()).preferredColorScheme(dark ? .dark : .light)
                .defaultScrollAnchor(.top)
                .environment(\._colorSchemeContrast, accessible ? .increased : .standard)
                .environment(\._accessibilityReduceMotion, accessible)
                .frame(width: 650, height: height, alignment: .topLeading).caseBackground())
            host.appearance = app.appearance
            host.frame = NSRect(x: 0, y: 0, width: 650, height: height)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(800))
            try snapshot(host, to: directory.appendingPathComponent(name + ".png"))
            print("Captured \(name)")
        }
        for dark in [false, true] { try await shoot("dictionary-parakeet-\(dark ? "dark" : "light")", dark: dark) }
        try await service.selectModel(id: SpeechModelCatalog.parakeetCompact.id)
        for dark in [false, true] { try await shoot("dictionary-unsupported-\(dark ? "dark" : "light")", dark: dark) }
        try await service.selectModel(id: SpeechModelCatalog.whisperTurbo.id)
        for dark in [false, true] { try await shoot("dictionary-supported-\(dark ? "dark" : "light")", dark: dark) }
        try expect(model.put(DictionaryEntry(spelling: "PostHog", aliases: ["post hog"], apps: ["com.apple.Terminal", "com.apple.TextEdit"])),
                   "Could not create app-scoped fixture")
        for dark in [false, true] { try await shoot("dictionary-scoped-\(dark ? "dark" : "light")", dark: dark, height: 900) }
        let scopeHost = NSHostingView(rootView: Form { DictionaryAppScopeEditor(apps: .constant(["com.apple.Terminal", "com.apple.TextEdit"])) }
            .formStyle(.grouped).frame(width: 460, height: 260))
        scopeHost.frame = NSRect(x: 0, y: 0, width: 460, height: 260)
        scopeHost.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        try snapshot(scopeHost, to: directory.appendingPathComponent("dictionary-entry-apps.png"))
        try expect(model.put(DictionaryEntry(spelling: "GPT 6.1 Sol", aliases: ["GPT six point one soul"],
                                             apps: ["com.apple.Terminal"], projects: ["gob.lin"])), "Could not create project-scoped fixture")
        model.lastContext = ("Terminal", "com.apple.Terminal", DetectedProject(name: "gob.lin", source: .repository))
        for dark in [false, true] {
            try await shoot("dictionary-projects-\(dark ? "dark" : "light")", dark: dark, height: 1000, place: .project("gob.lin", app: "com.apple.Terminal"))
        }
        let projectHost = NSHostingView(rootView: Form { DictionaryProjectScopeEditor(projects: .constant(["gob.lin"]), suggestions: ["gob.lin", "harbor"]) }
            .formStyle(.grouped).frame(width: 460, height: 220))
        projectHost.frame = NSRect(x: 0, y: 0, width: 460, height: 220)
        projectHost.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        try snapshot(projectHost, to: directory.appendingPathComponent("dictionary-entry-projects.png"))
        let fixtureRepository = scratch.appendingPathComponent("gob.lin")
        try FileManager.default.createDirectory(at: fixtureRepository.appendingPathComponent("GoblinCore"), withIntermediateDirectories: true)
        try #"let package = Package(name: "Goblin")"#.write(to: fixtureRepository.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        model.offerTerms(from: DetectedProject(name: "gob.lin", source: .repository, root: fixtureRepository))
        model.offerCorrection(dictated: "ship the go blin build", edited: "ship the gob.lin build", scope: DictionaryScope(application: "com.apple.Terminal", project: "gob.lin"))
        for _ in 0..<50 where model.suggestions.count < 3 { try await Task.sleep(for: .milliseconds(100)) }
        try expect(model.suggestions.map(\.spelling) == ["gob.lin", "PostHog", "GoblinCore"], "Unexpected suggestions: \(model.suggestions.map(\.spelling))")
        for dark in [false, true] { try await shoot("dictionary-suggestions-\(dark ? "dark" : "light")", dark: dark, height: 1300) }
        model.dismiss(model.suggestions[2])
        try expect(model.suggestions.count == 2 && defaults.stringArray(forKey: DictionaryModel.dismissedSuggestionsKey)?.count == 1, "Dismissal didn't stick")
        model.accept(model.suggestions[0])
        try expect(model.entries.last.map { ($0.spelling, $0.aliases, $0.projects) } ?? ("", [], []) == ("gob.lin", ["go blin"], ["gob.lin"]),
                   "Accepting didn't add the project term")
        model.suggestsTerms = false
        try expect(model.suggestions.isEmpty, "Turning suggestions off left the card")
        model.lastContext = nil
        var settings = RewriteSettings()
        settings.enabled = true
        settings.cleanup = .light
        try RewriteSettingsStore.save(settings, defaults: defaults)
        for entry in model.entries { model.delete(entry) }
        for number in 1...32 { try expect(model.put(DictionaryEntry(spelling: String(format: "Project %03d", number))), "Could not create cutoff fixture") }
        let usage = try await WhisperSpeechEngine.dictionaryUsage(terms: model.entries.map(\.spelling), model: service.selectedModel, directory: modelDirectory)
        try expect(!usage.included.isEmpty && !usage.excluded.isEmpty, "Capture fixture doesn't exercise a cutoff")
        for dark in [false, true] {
            try await shoot("dictionary-cutoff-\(dark ? "dark" : "light")", dark: dark, height: 2000)
            try await shoot("dictionary-accessible-\(dark ? "dark" : "light")", dark: dark, accessible: true, height: 2000)
        }
        for entry in model.entries { model.delete(entry) }
        // A dictionary big enough to scroll, across every kind of place.
        for number in 1...40 { try expect(model.put(DictionaryEntry(spelling: String(format: "Word%03d", number))), "Could not create everywhere fixture") }
        for number in 1...8 { try expect(model.put(DictionaryEntry(spelling: "AppTerm\(number)", apps: ["com.apple.Terminal"])), "Could not create app fixture") }
        for number in 1...40 {
            let aliases = number % 5 == 0 ? ["project word \(number)", "prodject \(number)", "pro term \(number)"] : []
            try expect(model.put(DictionaryEntry(spelling: "ProjectTerm\(number)", aliases: aliases, projects: ["gob.lin"])), "Could not create project fixture")
        }
        for number in 1...12 { try expect(model.put(DictionaryEntry(spelling: "EvalTerm\(number)", projects: ["evals"])), "Could not create unassigned fixture") }
        model.lastContext = ("Terminal", "com.apple.Terminal", DetectedProject(name: "gob.lin", source: .repository))
        for dark in [false, true] {
            try await shoot("dictionary-browser-\(dark ? "dark" : "light")", dark: dark, height: 1000, place: .project("gob.lin", app: "com.apple.Terminal"))
        }
        try await shoot("dictionary-browser-accessible", dark: false, accessible: true, height: 1000)
        let words = DictionaryPlace.project("gob.lin", app: "com.apple.Terminal").activeWords(in: model.entries)
        try expect(words.used.count == DictionaryScope.activeLimit && words.missed.count == 56, "Unexpected active words: \(words.used.count), \(words.missed.count)")
        app.appearance = NSAppearance(named: .aqua)
        let activeHost = NSHostingView(rootView: DictionaryActiveWords(used: words.used, missed: words.missed) {
            $0.projects.isEmpty ? ($0.apps.isEmpty ? "Everywhere" : "Terminal") : "gob.lin"
        }.background(GoblinBrand.plate).frame(width: 320, height: 420))
        activeHost.frame = NSRect(x: 0, y: 0, width: 320, height: 420)
        activeHost.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        try snapshot(activeHost, to: directory.appendingPathComponent("dictionary-active-words.png"))
        model.lastContext = nil
        for entry in model.entries { model.delete(entry) }
        try await shoot("dictionary-empty", dark: false)
        await service.shutdown()
        print("PASS production Dictionary views rendered offscreen in light, dark, high contrast and reduced motion; no app launch or microphone")
    }

    @MainActor private static func capture(to directory: URL, real: Bool = false) async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "app.goblin.model-layout.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let service: SpeechModelService
        if real {
            ModelHub.offlineMode = true
            let store = ParakeetModelStore(directory: try ParakeetModelStore.defaultDirectory())
            service = SpeechModelService(engine: ParakeetSpeechEngine(modelDirectory: store.directory), store: store, defaults: defaults)
        } else {
            let store = CheckStore(delay: .milliseconds(800))
            await store.failOnce()
            service = SpeechModelService(defaults: defaults, makeRuntime: { model in
                SpeechModelRuntime(engine: CheckEngine(model.id), store: store)
            })
        }
        defer { ModelHub.offlineMode = false }
        @MainActor func shoot(_ name: String, _ view: some View, width: CGFloat = 650, height: CGFloat = 980,
                              dark: Bool = false, accessible: Bool = false) async throws {
            app.appearance = NSAppearance(named: accessible
                ? (dark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua)
                : (dark ? .darkAqua : .aqua))
            let host = NSHostingView(rootView: view
                .preferredColorScheme(dark ? .dark : .light)
                .frame(width: width, height: height, alignment: .topLeading).caseBackground())
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            try await Task.sleep(for: .milliseconds(30))
            try snapshot(host, to: directory.appendingPathComponent(name + ".png"))
            print("Captured \(name)")
        }
        @MainActor func page(_ all: Bool = false, query: String = "", language: String = "all") -> some View {
            Form { ModelSettingsView(service: service, showAllModels: all, search: query, languageFilter: language) }
                .formStyle(PlateFormStyle())
        }
        service.preload()
        try await shoot("model-preparation-layout", page(), dark: true)
        if real {
            preparation: for await state in service.$state.values {
                switch state {
                case .ready: break preparation
                case .failed(let error): throw CheckFailure(message: error)
                default: break
                }
            }
        } else {
            try await settle(service)
            try await shoot("model-failure-layout", page(), dark: true)
            service.retry()
            try await settle(service)
        }
        for dark in [false, true] {
            let suffix = dark ? "dark" : "light"
            try await shoot("model-ready-" + suffix, page(), dark: dark)
            try await shoot("model-all-" + suffix, page(true), dark: dark)
            try await shoot("model-hebrew-" + suffix, page(language: "he"), dark: dark)
            try await shoot("model-empty-" + suffix, page(query: "sensevoice"), dark: dark)
            try await shoot("model-languages-" + suffix, ModelLanguagesPopover(name: SpeechModelCatalog.parakeet.name, codes: SpeechModelCatalog.parakeet.capabilities.languageCodes),
                            width: 320, height: 330, dark: dark)
            try await shoot("model-accessible-" + suffix, page(), dark: dark, accessible: true)
        }
        try await shoot("model-narrow", page(), width: 564, dark: true)
        if !real {
            let switching = Task { try await service.selectModel(id: SpeechModelCatalog.whisperTurbo.id) }
            while service.pendingModel == nil { await Task.yield() }
            try await shoot("model-switch-layout", page(), dark: true)
            try await shoot("model-pending-filter-layout", page(language: "zh"), dark: true)
            service.cancelPreparation()
            do { try await switching.value; throw CheckFailure(message: "Captured switch ignored cancellation") }
            catch is CancellationError { }
            try await shoot("model-cancelled-switch-layout", page(), dark: true)
        }
        await service.shutdown()
        print("Captured production plates/popover in light, dark and high-contrast appearances; isolated defaults, no app launch, microphone or permissions")
    }

    @MainActor private static func snapshot(_ view: NSView, to url: URL) throws {
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw CheckFailure(message: "No bitmap") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw CheckFailure(message: "No PNG") }
        try png.write(to: url)
    }
}
