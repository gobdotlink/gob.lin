import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import GoblinEngines

@Test(arguments: ["offline", "fast32", "fast128"])
func theMeetingSpeakerModelIsPinnedLikeTheSpeechModels(preset: String) throws {
    let manifest = SpeechModelAssets.manifest(for: "nemotron-3-diarization-\(preset)")
    let bundle = "Nemotron3Diarizer_\(preset).mlmodelc/"
    #expect(Set(manifest.files.map(\.destination)) == [bundle + "analytics/coremldata.bin", bundle + "coremldata.bin",
                                                       bundle + "model.mil", bundle + "weights/weight.bin", "learnable_sil_emb.bin"])
    #expect(manifest.files.allSatisfy { $0.repository == "FluidInference/nemotron-3-diarization-coreml" })
    #expect(Set(manifest.files.map(\.revision)).count == 1)
    #expect(manifest.files.allSatisfy { $0.revision.count == 40 && $0.revision.allSatisfy(\.isHexDigit) })
    #expect(manifest.files.allSatisfy { $0.sha256.count == 64 && $0.sha256.allSatisfy(\.isHexDigit) && $0.size > 0 })
    // The model's own files come from the FluidAudio 0.17.7 layout (monolithic/v2), the silence embedding from the root.
    #expect(manifest.files.allSatisfy { $0.path == ($0.destination == "learnable_sil_emb.bin" ? "" : "monolithic/v2/") + $0.destination })
}

@Test func theIPhoneSpeakerModelIsPinnedWithItsProjection() throws {
    let manifest = SpeechModelAssets.manifest(for: "nemotron-3-diarization-c128-split-w8a8")
    let bundle = "Nemotron3Diarizer_c128_split_w8a8.mlmodelc/"
    // A split build loads only with the projection beside it.
    #expect(Set(manifest.files.map(\.destination)) == [bundle + "analytics/coremldata.bin", bundle + "coremldata.bin",
                                                       bundle + "model.mil", bundle + "weights/weight.bin",
                                                       "learnable_sil_emb.bin", "pre_encode_proj_t.bin"])
    // The same conversion as the Mac's presets, so both tell voices apart with one checkpoint.
    #expect(Set(manifest.files.map(\.revision)) == Set(SpeechModelAssets.manifest(for: "nemotron-3-diarization-offline").files.map(\.revision)))
    #expect(manifest.files.allSatisfy { $0.sha256.count == 64 && $0.sha256.allSatisfy(\.isHexDigit) && $0.size > 0 })
}

@Test func pinnedFilesInAnEmptyFolderAreNotDownloaded() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pinned-\(UUID().uuidString)")
    let files = PinnedModelFiles(manifestID: "nemotron-3-diarization-offline", directory: directory)
    #expect(!files.isDownloaded)
    #expect(files.downloadBytes > 190_000_000)
}

@Test func onlyParakeetsWithTheMeetingsLanguagesAreLentToMeetings() {
    #expect(SpeechModelCatalog.parakeet.servesMeetings)
    // English-only Parakeets would fail a meeting held in another language.
    #expect(!SpeechModelCatalog.phonon.servesMeetings)
    #expect(!SpeechModelCatalog.parakeetCompact.servesMeetings)
    #expect(!SpeechModelCatalog.whisperLarge.servesMeetings)
    #expect(!SpeechModelCatalog.cohereNano.servesMeetings)
}

@Test func bothNanosArePinnedToFoldersOfTheirOwn() throws {
    let small = SpeechModelAssets.manifest(for: SpeechModelCatalog.cohereNano.id), first = SpeechModelAssets.manifest(for: "cohere-transcribe-2-nano-fp16")
    // They share a parent, and the first one is deleted by its folder.
    for (manifest, folder) in [(small, SpeechModelCatalog.cohereNanoWeights), (first, "model")] {
        #expect(manifest.files.map(\.destination).sorted() == ["alignment.json", "check.wav", "index.json", "vocab.json", "weights.bin"].map { "\(folder)/\($0)" })
        #expect(manifest.files.allSatisfy { $0.revision.count == 40 && $0.sha256.count == 64 && $0.size > 0 })
        #expect(Set(manifest.languages) == Set(SpeechModelCatalog.cohereNano.capabilities.languageCodes))
    }
}

@Test func theVoiceModelIsPinnedToTheV2Conversion() throws {
    let manifest = SpeechModelAssets.manifest(for: "campplus-v2")
    let bundles = ["CamPlusPreprocessor_v2.mlmodelc/", "CamPlusPlus_v2.mlmodelc/"]
    let files = ["analytics/coremldata.bin", "coremldata.bin", "metadata.json", "model.mil", "weights/weight.bin"]
    #expect(Set(manifest.files.map(\.destination)) == Set(bundles.flatMap { bundle in files.map { bundle + $0 } }))
    #expect(manifest.files.allSatisfy { $0.repository == "FluidInference/campplus-coreml" && $0.path == $0.destination })
    #expect(Set(manifest.files.map(\.revision)).count == 1)
    #expect(manifest.files.allSatisfy { $0.revision.count == 40 && $0.sha256.count == 64 && $0.size > 0 })
    // v1 gave unrelated voiceprints at some lengths; only v2 may be pinned.
    #expect(!manifest.files.contains { $0.destination.hasPrefix("CamPlusPlus.mlmodelc") || $0.destination.hasPrefix("CamPlusPreprocessor.mlmodelc") })
}

@Test func theEchoCancellerIsPinnedToOneLocalVQEBundle() throws {
    let manifest = SpeechModelAssets.manifest(for: "localvqe-v1.3-256ms")
    // v1.3 in 256 ms calls, the file FluidAudio 0.17.7 loads for that configuration; the other variants aren't needed.
    let bundle = "localvqe-v1.3-4.8M-256ms.mlmodelc/"
    #expect(Set(manifest.files.map(\.destination)) == Set(["analytics/coremldata.bin", "coremldata.bin", "model.mil", "weights/weight.bin"]
        .map { bundle + $0 }))
    #expect(manifest.files.allSatisfy { $0.repository == "FluidInference/localvqe-coreml" && $0.path == $0.destination })
    #expect(Set(manifest.files.map(\.revision)).count == 1)
    #expect(manifest.files.allSatisfy { $0.revision.count == 40 && $0.sha256.count == 64 && $0.size > 0 })
}

@Test func downloadingNanoAgainForDictationLeavesWhatRecordingsKeepBesideIt() async throws {
    let model = SpeechModelCatalog.cohereNano, root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appendingPathComponent(model.cacheFolder)
    for file in ["model/weights.bin", "prepared.json", "\(SpeechModelCatalog.cohereNanoWeights)/weights.bin", "prepared-q8q4.json"] {
        let url = folder.appendingPathComponent(file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
    }
    func store(program: String) -> PinnedSpeechModelStore {
        PinnedSpeechModelStore(model: model, directory: folder, program: URL(fileURLWithPath: program), part: SpeechModelCatalog.cohereNanoWeights)
    }
    // Without the program it couldn't be downloaded again.
    await #expect(throws: SpeechRuntimeError.self) { try await store(program: "/nowhere").removeCachedModel() }
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 4)
    try await store(program: "/usr/bin/true").removeCachedModel()
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["model", "prepared-q8q4.json", "prepared.json"])
}

@Test func aVerifiedModelIsCheckedAgainAfterASameSizeChange() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("model")
    try Data("good".utf8).write(to: url)
    let asset = SpeechModelAsset(repository: "test/model", revision: String(repeating: "a", count: 40),
                                 path: "model", destination: "model", size: 4, sha256: try ModelAssetDownload.digest(url))
    // A new cache each time, since a check is shared by every cache in the process.
    var cache: SpeechArtifactCache { SpeechArtifactCache(directory: directory, manifest: .init(languages: [], files: [asset])) }
    for mode in [Data.WritingOptions.atomic, []] {
        #expect(try await cache.ensureAvailable(progress: { _ in }) == .cached)
        try Data("oops".utf8).write(to: url, options: mode)
        do {
            _ = try await cache.ensureAvailable(progress: { _ in })
            Issue.record("A changed file was treated as verified")
        } catch SpeechModelStoreError.invalidCache { }
        try Data("good".utf8).write(to: url)
    }
}

/// A server that takes a request and never answers.
private final class SilentServer: URLProtocol, @unchecked Sendable {
    static let requests = Mutex((begun: 0, ended: 0))
    static func wait(until done: ((begun: Int, ended: Int)) -> Bool) async throws {
        for _ in 0..<500 where !done(requests.withLock { $0 }) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done(requests.withLock { $0 }))
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.requests.withLock { $0.begun += 1 } }
    override func stopLoading() { Self.requests.withLock { $0.ended += 1 } }
}

@Test func stoppingADownloadEndsItsRequestAndTheNextTryBegins() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SilentServer.self]
    let files = PinnedModelFiles(manifestID: "nemotron-3-diarization-offline", directory: directory, configuration: configuration)
    for round in 1...2 {
        let first = Task { try await files.ensureAvailable() }
        try await SilentServer.wait { $0.begun == round }
        // Cancelling a caller leaves the shared download running.
        first.cancel()
        try await Task.sleep(for: .milliseconds(100))
        #expect(SilentServer.requests.withLock { $0.ended } == round - 1)
        await files.stop()
        await #expect(throws: CancellationError.self) { try await first.value }
        try await SilentServer.wait { $0.ended == round }
    }
    // A caller that had given up before doesn't begin one.
    let late = Task { try? await Task.sleep(for: .seconds(60)); return try await files.ensureAvailable() }
    late.cancel()
    await #expect(throws: CancellationError.self) { try await late.value }
    #expect(SilentServer.requests.withLock { $0.begun } == 2)
}

/// A server that sends a byte now and then, and never all of them.
private class SlowServer: URLProtocol, @unchecked Sendable {
    static let ended = Mutex(0)
    /// Then it says nothing more.
    class var bytes: Int { 100 }
    private let stopped = Mutex(false)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                                                  // Without a type macOS holds the first bytes back to guess one.
                                                                  headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        send(Self.bytes)
    }
    private func send(_ left: Int) {
        guard left > 0, !stopped.withLock({ $0 }) else { return }
        client?.urlProtocol(self, didLoad: Data([0]))
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { self.send(left - 1) }
    }
    override func stopLoading() {
        stopped.withLock { $0 = true }
        Self.ended.withLock { $0 += 1 }
    }
}

@Test(.timeLimit(.minutes(1))) func aSharedDownloadTellsBothAndLeaveEndsItOnlyForTheLast() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SlowServer.self]
    let files = PinnedModelFiles(manifestID: "nemotron-3-diarization-offline", directory: directory, configuration: configuration)
    func wait() -> (hears: AsyncStream<Void>, Task<SpeechModelCacheUse, Error>) {
        let (hears, tell) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        return (hears, Task { try await files.ensureAvailable { if $0.phase == .downloading { tell.yield() } } })
    }
    let (first, begun) = wait()
    _ = await first.first { true }
    let (second, joined) = wait()
    _ = await second.first { true }
    await files.leave()
    // Two wait for it, so it goes on. The first may be from before.
    for _ in 0..<2 { _ = await first.first { true } }
    #expect(SlowServer.ended.withLock { $0 } == 0)
    await files.stop()
    await #expect(throws: CancellationError.self) { try await begun.value }
    await #expect(throws: CancellationError.self) { try await joined.value }
    // With one waiting, leaving ends it.
    let (third, alone) = wait()
    _ = await third.first { true }
    await files.leave()
    await #expect(throws: CancellationError.self) { try await alone.value }
}

/// Stalls just after the first progress, which comes every 200 ms.
private final class StallingServer: SlowServer, @unchecked Sendable {
    override class var bytes: Int { 4 }
}

@Test(.timeLimit(.minutes(1))) func whoeverJoinsAStalledDownloadHearsAtOnceHowFarItIs() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StallingServer.self]
    let files = PinnedModelFiles(manifestID: "nemotron-3-diarization-offline", directory: directory, configuration: configuration)
    typealias Heard = Mutex<[Double?]>
    let one = Heard([]), other = Heard([])
    let first = Task { try await files.ensureAvailable { update in one.withLock { $0.append(update.fractionCompleted) } } }
    for _ in 0..<1000 where one.withLock({ ($0.last ?? 0) ?? 0 }) == 0 { try await Task.sleep(for: .milliseconds(10)) }
    // Any byte still on its way.
    try await Task.sleep(for: .milliseconds(500))
    let second = Task { try await files.ensureAvailable { update in other.withLock { $0.append(update.fractionCompleted) } } }
    for _ in 0..<200 where other.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(10)) }
    let far = one.withLock { $0.last! }
    #expect(far != 0 && far != nil)
    #expect(other.withLock { $0 } == [far])
    await files.stop()
    await #expect(throws: CancellationError.self) { try await first.value }
    await #expect(throws: CancellationError.self) { try await second.value }
}

/// Serves one pinned file the way a bad connection would. Each test's file has its own repository, so tests can run side by side.
private final class DroppingServer: URLProtocol, @unchecked Sendable {
    /// Bytes sent before the connection drops (nil sends the rest), or a status with no file behind it.
    enum Reply { case send(Int?), restart(Int?), status(Int), wrongRange, tooMuch, hang(Int) }
    private struct Site { var data: Data, replies: [Reply], after: Reply, offsets: [Int] = [] }
    private static let sites = Mutex<[String: Site]>([:])

    static func serve(_ data: Data, _ replies: [Reply] = [], then after: Reply, sha256: String? = nil,
                      as name: String = "weight.bin") -> SpeechModelAsset {
        let repository = "test/\(UUID().uuidString)"
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        sites.withLock { $0[repository] = Site(data: data, replies: replies, after: after) }
        return SpeechModelAsset(repository: repository, revision: String(repeating: "a", count: 40), path: name,
                                destination: name, size: Int64(data.count), sha256: sha256 ?? digest)
    }

    /// Where each request asked to start.
    static func offsets(_ asset: SpeechModelAsset) -> [Int] { sites.withLock { $0[asset.repository]?.offsets ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let repository = request.url!.pathComponents[1...2].joined(separator: "/")
        let asked = request.value(forHTTPHeaderField: "Range").flatMap { Int($0.dropFirst("bytes=".count).dropLast()) } ?? 0
        let (data, reply) = Self.sites.withLock { sites in
            sites[repository]!.offsets.append(asked)
            let site = sites[repository]!
            if !site.replies.isEmpty { sites[repository]!.replies.removeFirst() }
            return (site.data, site.replies.first ?? site.after)
        }
        switch reply {
        case .send(let count): send(data, from: asked, count: count)
        case .restart(let count): send(data, from: 0, count: count)
        case .status(let status): respond(status); client?.urlProtocolDidFinishLoading(self)
        case .hang(let count):
            respond(200)
            client?.urlProtocol(self, didLoad: data.prefix(count))
        case .wrongRange: respond(206, ["Content-Range": "bytes 0-1/2"]); client?.urlProtocolDidFinishLoading(self)
        case .tooMuch:
            respond(200)
            client?.urlProtocol(self, didLoad: data + Data([0]))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private func respond(_ status: Int, _ headers: [String: String] = [:]) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!,
                            cacheStoragePolicy: .notAllowed)
    }

    /// Ends early without an error, which the downloader takes for a lost connection: a stub's error can overtake its bytes.
    private func send(_ data: Data, from start: Int, count: Int?) {
        respond(start > 0 ? 206 : 200, start > 0 ? ["Content-Range": "bytes \(start)-\(data.count - 1)/\(data.count)"] : [:])
        let end = min(data.count, start + (count ?? data.count))
        if end > start { client?.urlProtocol(self, didLoad: data[start..<end]) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite struct InterruptedModelDownloadTests {
    private static let mebibyte = 1_048_576
    private static let file = Data((0..<(8 * mebibyte)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 13) })
    private let data = Self.file
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var destination: URL { directory.appendingPathComponent("weight.bin") }
    private var partial: URL { destination.appendingPathExtension("partial") }

    private struct Outcome { var error: Error?, pauses: [Int64] = [], progress: [Int64] = [] }

    /// Downloads without waiting out the pauses between attempts, which it returns in seconds.
    private func download(_ asset: SpeechModelAsset, keeping: Data? = nil) async throws -> Outcome {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try keeping?.write(to: partial)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DroppingServer.self]
        let pauses = Mutex<[Int64]>([]), progress = Mutex<[Int64]>([])
        var outcome = Outcome()
        do {
            try await ModelAssetDownload.download(asset, to: destination, connection: .init(configuration: configuration), pause: { pause in
                pauses.withLock { $0.append(pause.components.seconds) }
            }, progress: { bytes in progress.withLock { $0.append(bytes) } })
        } catch { outcome.error = error }
        outcome.pauses = pauses.withLock { $0 }
        outcome.progress = progress.withLock { $0 }
        return outcome
    }

    private func cleanUp() { try? FileManager.default.removeItem(at: directory) }

    @Test func aFileOutlastsMoreDropsThanAttemptsWhileItKeepsGrowing() async throws {
        defer { cleanUp() }
        let step = Self.mebibyte
        let asset = DroppingServer.serve(data, then: .send(step))
        let outcome = try await download(asset)
        #expect(outcome.error == nil)
        #expect(try Data(contentsOf: destination) == data)
        // Every request carries on from the last byte kept, after the shortest pause.
        #expect(DroppingServer.offsets(asset) == (0..<8).map { $0 * step })
        #expect(outcome.pauses == Array(repeating: 1, count: 7))
        #expect(outcome.progress == outcome.progress.sorted() && outcome.progress.last == asset.size)
    }

    @Test func smallGainsCountOnceTheyAddUp() async throws {
        defer { cleanUp() }
        let asset = DroppingServer.serve(data, then: .send(Self.mebibyte / 2))
        let outcome = try await download(asset)
        #expect(outcome.error == nil && DroppingServer.offsets(asset).count == 16)
        #expect(outcome.pauses.max() == 1)
    }

    @Test(arguments: [0, 1_000]) func aTrickleOrNothingStillGivesUpAfterFourAttempts(bytes: Int) async throws {
        defer { cleanUp() }
        let asset = DroppingServer.serve(data, then: .send(bytes))
        let outcome = try await download(asset)
        #expect((outcome.error as? URLError)?.code == .networkConnectionLost)
        #expect(DroppingServer.offsets(asset) == (0..<4).map { $0 * bytes })
        #expect(outcome.pauses == [1, 2, 4])
        #expect(ModelAssetDownload.fileSize(partial) == Int64(4 * bytes))
    }

    @Test func pausesGrowOnlyWhileNothingArrives() async throws {
        defer { cleanUp() }
        let step = 2 * Self.mebibyte
        let asset = DroppingServer.serve(data, [.send(step), .status(500), .status(503), .status(500), .send(step), .status(429), .send(0)], then: .send(nil))
        let outcome = try await download(asset)
        #expect(outcome.error == nil && outcome.pauses == [1, 1, 2, 4, 1, 1, 2])
        #expect(try Data(contentsOf: destination) == data)
    }

    @Test func aServerThatStartsAgainEachTimeRunsOutOfAttempts() async throws {
        defer { cleanUp() }
        let asset = DroppingServer.serve(data, then: .restart(3 * Self.mebibyte))
        #expect(try await download(asset).error is URLError)
        // The first attempt broke new ground; the four after it only cover it again.
        #expect(DroppingServer.offsets(asset).count == 5)
    }

    @Test(arguments: [DroppingServer.Reply.status(416), .wrongRange, .tooMuch])
    fileprivate func losingThePartialIsNeverProgress(reply: DroppingServer.Reply) async throws {
        defer { cleanUp() }
        // The file regrows between refusals, but never past where it had been.
        let grow = DroppingServer.Reply.send(3 * Self.mebibyte)
        let asset = DroppingServer.serve(data, [grow, reply, grow, reply, reply], then: .send(nil))
        #expect(try await download(asset).error is ModelAssetDownloadError)
        #expect(DroppingServer.offsets(asset) == [0, 3 * Self.mebibyte, 0, 3 * Self.mebibyte, 0])
        #expect(!FileManager.default.fileExists(atPath: partial.path) && !FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func aRefusalOrBadChecksumAfterProgressIsFinal() async throws {
        defer { cleanUp() }
        let missing = DroppingServer.serve(data, [.send(2 * Self.mebibyte)], then: .status(404))
        guard case ModelAssetDownloadError.response(404)? = try await download(missing).error else { Issue.record("A 404 was retried"); return }
        #expect(DroppingServer.offsets(missing).count == 2)
        #expect(ModelAssetDownload.fileSize(partial) == Int64(2 * Self.mebibyte))
        try FileManager.default.removeItem(at: partial)

        let damaged = DroppingServer.serve(data, then: .send(3 * Self.mebibyte), sha256: String(repeating: "0", count: 64))
        guard case ModelAssetDownloadError.invalidDigest? = try await download(damaged).error else { Issue.record("Damaged bytes were accepted"); return }
        #expect(DroppingServer.offsets(damaged).count == 3)
        #expect(!FileManager.default.fileExists(atPath: partial.path) && !FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func bytesKeptFromAnEarlierLaunchAreNotProgress() async throws {
        defer { cleanUp() }
        let kept = data.prefix(5 * Self.mebibyte)
        let stuck = DroppingServer.serve(data, then: .send(0))
        #expect(try await download(stuck, keeping: kept).error is URLError)
        #expect(DroppingServer.offsets(stuck) == Array(repeating: kept.count, count: 4))

        let working = DroppingServer.serve(data, then: .send(Self.mebibyte))
        #expect(try await download(working, keeping: kept).error == nil)
        #expect(DroppingServer.offsets(working) == [5, 6, 7].map { $0 * Self.mebibyte })
        #expect(try Data(contentsOf: destination) == data)
    }

    @Test func cancellingBetweenAttemptsStopsAtOnceAndKeepsTheBytes() async throws {
        defer { cleanUp() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let asset = DroppingServer.serve(data, then: .send(2 * Self.mebibyte))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DroppingServer.self]
        let (paused, pausing) = AsyncStream.makeStream(of: Void.self)
        let task = Task { [destination] in
            defer { pausing.finish() }
            try await ModelAssetDownload.download(asset, to: destination, connection: .init(configuration: configuration), pause: { _ in
                pausing.yield()
                try await Task.sleep(for: .seconds(3_600))
            }, progress: { _ in })
        }
        for await _ in paused { break }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(DroppingServer.offsets(asset) == [0])
        #expect(ModelAssetDownload.fileSize(partial) == Int64(2 * Self.mebibyte))
    }
}

@Suite struct ModelDownloadConnectionTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let configuration: URLSessionConfiguration = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DroppingServer.self]
        return configuration
    }()

    private func bytes(_ count: Int, seed: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 13 &+ seed) }) }
    private func cleanUp() { try? FileManager.default.removeItem(at: directory) }

    @Test func aModelsFilesArriveIntactOverOneConnectionThatDrops() async throws {
        defer { cleanUp() }
        let contents = [300, 3_000_000, 1, 2_500_000, 70_000].enumerated().map { bytes($1, seed: $0) }
        let files = contents.enumerated().map { index, data in
            DroppingServer.serve(data, index == 1 ? [.send(1_200_000)] : [], then: .send(nil), as: "\(index)/weight.bin")
        }
        let cache = SpeechArtifactCache(directory: directory, manifest: .init(languages: [], files: files), configuration: configuration)
        let fractions = Mutex<[Double]>([]), onMain = Mutex(false)
        let use = try await cache.ensureAvailable { update in
            if Thread.isMainThread { onMain.withLock { $0 = true } }
            if let fraction = update.fractionCompleted { fractions.withLock { $0.append(fraction) } }
        }
        #expect(use == .installed)
        for (file, data) in zip(files, contents) {
            #expect(try Data(contentsOf: directory.appendingPathComponent(file.destination)) == data)
        }
        #expect(files.map { DroppingServer.offsets($0) } == [[0], [0, 1_200_000], [0], [0], [0]])
        let seen = fractions.withLock { $0 }
        #expect(seen == seen.sorted() && seen.last == 1)
        #expect(!onMain.withLock { $0 })
    }

    @Test func onlyAWorkingConnectionIsUsedAgain() async throws {
        defer { cleanUp() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Never idle too long here, however slow the machine.
        let connection = ModelDownloadConnection(configuration: configuration, idleLimit: .seconds(86_400))
        func download(_ replies: [DroppingServer.Reply], then after: DroppingServer.Reply) async throws {
            let name = UUID().uuidString
            try await ModelAssetDownload.download(DroppingServer.serve(bytes(1_000, seed: 0), replies, then: after, as: name),
                                                  to: directory.appendingPathComponent(name), connection: connection, pause: { _ in }, progress: { _ in })
        }
        let first = connection.session()
        try await download([], then: .send(nil))
        #expect(connection.session() === first)
        // A connection that dropped, or whose response was refused, is never the one retried on.
        for bad in [DroppingServer.Reply.send(500), .status(503), .wrongRange] {
            let before = connection.session()
            try await download([bad], then: .send(nil))
            #expect(connection.session() !== before)
        }
        let last = connection.session()
        await #expect(throws: ModelAssetDownloadError.self) { try await download([], then: .status(404)) }
        #expect(connection.session() !== last)
    }

    @Test func aConnectionLeftIdleIsReplaced() {
        let connection = ModelDownloadConnection(configuration: configuration)
        let start = ContinuousClock.now
        let first = connection.session(at: start)
        #expect(connection.session(at: start + .seconds(9)) === first)
        #expect(connection.session(at: start + .seconds(18)) === first)
        #expect(connection.session(at: start + .seconds(28)) !== first)
    }

    @Test func aConnectionKeepsNothingAndPassesItsConfigurationOn() {
        let session = ModelDownloadConnection(configuration: configuration).session()
        #expect(session.configuration.timeoutIntervalForRequest == 60 && session.configuration.timeoutIntervalForResource == 86_400)
        #expect(session.configuration.httpCookieStorage == nil && session.configuration.urlCache == nil
            && session.configuration.urlCredentialStorage == nil)
        #expect(session.configuration.protocolClasses?.contains { $0 == DroppingServer.self } == true)
        // Chunks are written as they arrive, so they must come one at a time and off the main thread.
        #expect(session.delegateQueue.maxConcurrentOperationCount == 1 && session.delegateQueue !== OperationQueue.main)
    }

    @Test func cancellingOneDownloadLeavesTheOthersAlone() async throws {
        defer { cleanUp() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = bytes(2_000_000, seed: 1)
        // Two on one connection is harsher than the model store, which gives each model its own.
        let connection = ModelDownloadConnection(configuration: configuration)
        let assets = ["cancelled", "running"].map { DroppingServer.serve(data, then: .hang(500_000), as: $0) }
        let tasks = assets.map { asset in
            Task { [directory] in
                try await ModelAssetDownload.download(asset, to: directory.appendingPathComponent(asset.destination), connection: connection,
                                                      pause: { _ in }, progress: { _ in })
            }
        }
        for asset in assets {
            let partial = directory.appendingPathComponent(asset.destination + ".partial")
            while ModelAssetDownload.fileSize(partial) != 500_000 { try await Task.sleep(for: .milliseconds(5)) }
        }
        tasks[0].cancel()
        await #expect(throws: CancellationError.self) { try await tasks[0].value }
        let next = DroppingServer.serve(data, then: .send(nil), as: "next")
        try await ModelAssetDownload.download(next, to: directory.appendingPathComponent("next"), connection: connection, progress: { _ in })
        #expect(try Data(contentsOf: directory.appendingPathComponent("next")) == data)
        // Still on its first request: neither ended nor retried.
        #expect(DroppingServer.offsets(assets[1]) == [0])
        tasks[1].cancel()
        await #expect(throws: CancellationError.self) { try await tasks[1].value }
    }
}

@Test(arguments: [(["en-GB"], true), (["de-DE", "en-US"], true), (["ja-JP"], true), ([], true), (["hi-IN", "en-IN"], true),
                  (["uk-UA"], false), (["en-US", "cs-CZ"], false), (["sv-SE", "en-SE"], false)])
func dictationStartsWithNanoWhereItKnowsTheLanguages(languages: [String], nano: Bool) {
    #expect(SpeechModelCatalog.firstModel(languages: languages, runsNano: true) == (nano ? SpeechModelCatalog.cohereNano : SpeechModelCatalog.parakeet))
    #expect(SpeechModelCatalog.firstModel(languages: languages, runsNano: false) == SpeechModelCatalog.parakeet)
}

@Test func aLineWithLittleRoomNamesTheModelShortly() {
    #expect(SpeechModelCatalog.cohereNano.shortName == "Cohere Nano" && SpeechModelCatalog.parakeet.shortName == "Parakeet v3")
    #expect(SpeechModelCatalog.whisperTurbo.shortName == "Whisper Large v3 Turbo" && SpeechModelCatalog.parakeetCompact.shortName == "Parakeet TDT-CTC 110M")
}
