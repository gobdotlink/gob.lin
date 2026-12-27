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
        let (first, second) = (Task { try await files.ensureAvailable() }, Task { try await files.ensureAvailable() })
        try await SilentServer.wait { $0.begun == round }
        // One caller giving up leaves the download to the other.
        first.cancel()
        try await Task.sleep(for: .milliseconds(100))
        #expect(SilentServer.requests.withLock { $0.ended } == round - 1)
        await files.stop()
        await #expect(throws: CancellationError.self) { try await second.value }
        _ = await first.result
        try await SilentServer.wait { $0.ended == round }
    }
    // A caller that had given up before doesn't begin one.
    let late = Task { try? await Task.sleep(for: .seconds(60)); return try await files.ensureAvailable() }
    late.cancel()
    await #expect(throws: CancellationError.self) { try await late.value }
    #expect(SilentServer.requests.withLock { $0.begun } == 2)
}
