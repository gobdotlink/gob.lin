import CryptoKit
import Darwin
import Foundation
import os
import Synchronization

public enum SpeechModelStoreError: Error, LocalizedError {
    case invalidDirectory, busy, invalidCache
    public var errorDescription: String? {
        switch self {
        case .invalidDirectory: "The model cache must use its dedicated model folder."
        case .busy: "A model installation is already running."
        case .invalidCache: "The cached model failed its integrity check. Download it again to repair it."
        }
    }
}

/// Installs reviewed upstream bytes; runtime loading never owns acquisition.
public actor PinnedSpeechModelStore: SpeechModelAcquiring {
    public nonisolated let directory: URL
    private let cache: SpeechArtifactCache
    private let detector: SpeechArtifactCache
    private var acquiring = false
    private let cacheFolder: String
    /// The program that runs the model, where one does.
    private let program: URL?
    /// The part of its folder that's the model's, where recordings keep files of their own beside it.
    private let part: String?

    public init(model: SpeechModelDescriptor, directory: URL, program: URL? = nil, part: String? = nil) {
        self.directory = directory.standardizedFileURL
        self.program = program
        self.part = part
        cacheFolder = model.cacheFolder
        cache = SpeechArtifactCache(directory: directory, manifest: SpeechModelAssets.manifest(for: model.id))
        detector = SpeechArtifactCache(directory: directory.deletingLastPathComponent()
            .appendingPathComponent(SpeechActivityDetector.cacheFolder, isDirectory: true),
            manifest: SpeechModelAssets.manifest(for: "speech-detector"))
    }

    public func ensureAvailable(progress: @escaping @Sendable (SpeechModelPreparationProgress) -> Void) async throws -> SpeechModelCacheUse {
        guard !acquiring else { throw SpeechModelStoreError.busy }
        guard directory.lastPathComponent == cacheFolder else { throw SpeechModelStoreError.invalidDirectory }
        try checkProgram()
        acquiring = true
        defer { acquiring = false }
        let modelUse = try await cache.ensureAvailable(progress: progress)
        let detectorUse = try await detector.ensureAvailable { update in
            progress(.init(phase: update.phase, fractionCompleted: update.fractionCompleted, component: "Speech detection"))
        }
        return modelUse == .installed || detectorUse == .installed ? .installed : .cached
    }

    public func removeCachedModel() async throws {
        guard !acquiring else { throw SpeechModelStoreError.busy }
        guard directory.lastPathComponent == cacheFolder else { throw SpeechModelStoreError.invalidDirectory }
        // This is for a download that repairs it, which would be refused.
        try checkProgram()
        acquiring = true
        defer { acquiring = false }
        try await cache.remove(part: part)
        try await detector.remove()
    }

    private func checkProgram() throws {
        if let program, !FileManager.default.isExecutableFile(atPath: program.path) { throw SpeechRuntimeError.notIncluded }
    }

    public nonisolated static func isDownloaded(model: SpeechModelDescriptor, directory: URL) -> Bool {
        SpeechModelAssets.manifest(for: model.id).files.allSatisfy {
            let url = directory.appendingPathComponent($0.destination)
            return FileManager.default.isReadableFile(atPath: url.path)
                && (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == Int($0.size)
        }
    }
}

actor SpeechArtifactCache {
    let directory: URL
    private let manifest: SpeechModelManifest
    private let configuration: URLSessionConfiguration
    // Only reuse verification within this process and while the file is unchanged. A replacement
    // can have the same length and modification date, so also check its identity and change time.
    private struct FileStamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ url: URL, size: Int64) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == size else {
                throw SpeechModelStoreError.invalidCache
            }
            device = info.st_dev
            inode = info.st_ino
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }
    /// By path and expected digest, shared by every cache in the process: dictation, a meeting and the setup screens
    /// each make their own for the same files.
    private static let verified = Mutex<[String: FileStamp]>([:])
    /// The folders being filled or deleted now. Dictation and recordings can want the same model at the same time, and two
    /// downloads into one file would spoil it.
    private static let filling = Mutex<Set<String>>([])
    /// All of the model's folder, or the one in it that holds all of its files, as another version may have one beside it.
    private let place: String
    private var acquiring = false

    init(directory: URL, manifest: SpeechModelManifest, configuration: URLSessionConfiguration = .ephemeral) {
        self.directory = directory.standardizedFileURL
        self.manifest = manifest
        self.configuration = configuration
        let folders = Set(manifest.files.map { $0.destination.split(separator: "/").dropLast().first.map(String.init) ?? "" })
        place = directory.standardizedFileURL.appendingPathComponent(folders.count == 1 ? folders.first! : "").path
    }

    private func turn() async throws {
        while !Self.filling.withLock({ $0.insert(place).inserted }) { try await Task.sleep(for: .milliseconds(200)) }
    }
    private func turnEnds() { _ = Self.filling.withLock { $0.remove(place) } }

    func ensureAvailable(progress: @escaping @Sendable (SpeechModelPreparationProgress) -> Void) async throws -> SpeechModelCacheUse {
        guard !acquiring else { throw SpeechModelStoreError.busy }
        acquiring = true
        defer { acquiring = false }
        try Task.checkCancellation()
        guard directory.isFileURL, !manifest.files.isEmpty else { throw SpeechModelStoreError.invalidDirectory }
        progress(.init(phase: .checkingCache))
        try await turn()
        defer { turnEnds() }
        let total = manifest.files.reduce(Int64(0)) { $0 + $1.size }
        var complete: Int64 = 0
        var downloaded = false
        let connection = ModelDownloadConnection(configuration: configuration)
        for (index, file) in manifest.files.enumerated() {
            try Task.checkCancellation()
            let destination = try safeDestination(file)
            let key = "\(destination.path)\n\(file.sha256)"
            if FileManager.default.fileExists(atPath: destination.path) {
                let stamp = try FileStamp(destination, size: file.size)
                if Self.verified.withLock({ $0[key] }) != stamp {
                    guard try ModelAssetDownload.digest(destination) == file.sha256,
                          try FileStamp(destination, size: file.size) == stamp else { throw SpeechModelStoreError.invalidCache }
                    Self.verified.withLock { $0[key] = stamp }
                }
            } else {
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                       attributes: [.posixPermissions: 0o700])
                let prior = complete
                let component = "Downloading \(index + 1) of \(manifest.files.count) files"
                progress(.init(phase: .downloading, fractionCompleted: total == 0 ? nil : Double(prior) / Double(total), component: component))
                try await ModelAssetDownload.download(file, to: destination, connection: connection) { bytes in
                    progress(.init(phase: .downloading, fractionCompleted: total == 0 ? nil : Double(prior + bytes) / Double(total),
                                   component: component))
                }
                let stamp = try FileStamp(destination, size: file.size)
                Self.verified.withLock { $0[key] = stamp }
                downloaded = true
            }
            complete += file.size
        }
        return downloaded ? .installed : .cached
    }

    /// Deletes the model's folder, or only that part of it.
    func remove(part: String? = nil) async throws {
        guard !acquiring else { throw SpeechModelStoreError.busy }
        acquiring = true
        defer { acquiring = false }
        try await turn()
        defer { turnEnds() }
        guard directory.isFileURL, directory.pathComponents.count > 2,
              (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
            throw SpeechModelStoreError.invalidDirectory
        }
        let folder = part.map { directory.appendingPathComponent($0, isDirectory: true) } ?? directory
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
    }

    private func safeDestination(_ file: SpeechModelAsset) throws -> URL {
        let parts = file.destination.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              !file.destination.hasPrefix("/"), file.size >= 0,
              file.sha256.count == 64, file.sha256.allSatisfy(\.isHexDigit),
              file.revision.count == 40, file.revision.allSatisfy(\.isHexDigit) else {
            throw SpeechModelStoreError.invalidDirectory
        }
        let destination = directory.appendingPathComponent(file.destination)
        let root = directory.resolvingSymlinksInPath().path + "/"
        guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
              destination.resolvingSymlinksInPath().path.hasPrefix(root) else { throw SpeechModelStoreError.invalidDirectory }
        return destination
    }
}

/// Pinned files for a model that isn't a dictation engine (the meeting speaker model), checked and downloaded
/// the same way: exact upstream commit, size and SHA-256 from `speech-model-assets.json`, into gob.lin's model folder.
/// Concurrent callers share one acquisition.
public actor PinnedModelFiles {
    public nonisolated let manifestID: String
    public nonisolated let directory: URL
    private let cache: SpeechArtifactCache
    private var running: Task<SpeechModelCacheUse, Error>?
    /// Everyone waiting for the acquisition hears how far it is, whoever began it, starting with the latest.
    private struct Waiting {
        var latest: SpeechModelPreparationProgress?
        var hear: [UUID: @Sendable (SpeechModelPreparationProgress) -> Void] = [:]
    }
    /// Each acquisition has its own.
    private var waiting = OSAllocatedUnfairLock(initialState: Waiting())

    /// `directory` defaults to `gob.lin/models/<folder>`.
    public init(manifestID: String, folder: String) {
        self.init(manifestID: manifestID, directory: SpeechRuntimeFactory.modelRoot.appendingPathComponent(folder, isDirectory: true))
    }

    public init(manifestID: String, directory: URL, configuration: URLSessionConfiguration = .ephemeral) {
        self.manifestID = manifestID
        self.directory = directory.standardizedFileURL
        cache = SpeechArtifactCache(directory: directory, manifest: SpeechModelAssets.manifest(for: manifestID), configuration: configuration)
    }

    /// Hashes every file on first use, then rehashes changed files; downloads what's missing.
    public func ensureAvailable(progress: @escaping @Sendable (SpeechModelPreparationProgress) -> Void = { _ in })
        async throws -> SpeechModelCacheUse {
        let id = UUID(), task: Task<SpeechModelCacheUse, Error>
        if let running, !running.isCancelled { task = running } else {
            // `stop` finds nothing to stop before this, so a caller cancelled by then doesn't begin.
            try Task.checkCancellation()
            let previous = running
            waiting = OSAllocatedUnfairLock(initialState: Waiting())
            task = Task { [waiting] in
                // One that was stopped lets go of the files first.
                _ = try? await previous?.value
                return try await cache.ensureAvailable { update in
                    // Told under the lock, so whoever joins can't hear an older one last.
                    waiting.withLock { state in
                        state.latest = update
                        for hear in state.hear.values { hear(update) }
                    }
                }
            }
            running = task
        }
        let current = waiting
        current.withLock { state in
            state.hear[id] = progress
            if let latest = state.latest { progress(latest) }
        }
        defer {
            current.withLock { $0.hear[id] = nil }
            if running == task { running = nil }
        }
        return try await task.value
    }

    /// Ends the acquisition for everyone waiting on it. A caller's own cancellation doesn't, since others may share it.
    public func stop() { running?.cancel() }

    /// For a caller that gives up: ends the acquisition unless someone else is waiting for it too.
    public func leave() { if waiting.withLock({ $0.hear.count }) < 2 { stop() } }

    /// Every file present at its pinned size; no hashing, no network.
    public nonisolated var isDownloaded: Bool {
        SpeechModelAssets.manifest(for: manifestID).files.allSatisfy {
            let url = directory.appendingPathComponent($0.destination)
            return FileManager.default.isReadableFile(atPath: url.path)
                && (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == Int($0.size)
        }
    }

    /// Only destinations for this variant and resumable parts count toward finishing the download.
    public nonisolated var reusableBytes: Int64 {
        SpeechModelAssets.manifest(for: manifestID).files.reduce(0) { total, file in
            let url = directory.appendingPathComponent(file.destination)
            if ModelAssetDownload.fileSize(url) == file.size { return total + file.size }
            let partial = ModelAssetDownload.fileSize(url.appendingPathExtension("partial")) ?? 0
            return partial <= file.size ? total + partial : total
        }
    }

    /// The languages the model knows.
    public nonisolated var languages: [String] { SpeechModelAssets.manifest(for: manifestID).languages }

    public nonisolated var downloadBytes: Int64 { SpeechModelAssets.manifest(for: manifestID).files.reduce(0) { $0 + $1.size } }

    /// The model exactly as pinned: its ID and every file's SHA-256, so what one version made isn't taken for another's.
    public nonisolated var identity: String {
        ([manifestID] + SpeechModelAssets.manifest(for: manifestID).files.map(\.sha256).sorted()).joined(separator: " ")
    }
}
