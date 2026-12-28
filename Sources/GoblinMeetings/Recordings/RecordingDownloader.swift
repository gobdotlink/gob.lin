import Foundation
import Synchronization
import UniformTypeIdentifiers

/// Fetches a link's media into a folder.
public enum RecordingDownloader {
    public struct Fetched: Sendable {
        /// Inside the folder given.
        public var file: URL
        /// How large its picture was allowed to be, for a signed job.
        var maximumShortSide: Int?
        public var title: String?
        public var channel: String?
        public var chapters: [RecordingChapter]?
    }

    /// The most a signed job's picture may measure on its shorter side: 720 up to half an hour, 480 past that or when
    /// the length isn't known. Sites round lengths to a second, so the file itself gets that much `slack`.
    static func automaticShortSide(_ duration: Double?, slack: Double = 0) -> Int {
        guard let duration, duration > 0, duration <= 1800 + slack else { return 480 }
        return 720
    }

    /// yt-dlp with what it needs for YouTube: ffmpeg to join picture and sound, deno to run the page's player.
    public static let installCommand = "brew install yt-dlp ffmpeg deno"

    /// The most one fetch may take up.
    public static let maximumBytes: Int64 = 10_000_000_000

    /// What a fetch may use. Tests make it smaller.
    struct Limits: Sendable {
        var bytes = maximumBytes
        /// Left free on the disk, whatever the size of the media.
        var headroom: Int64 = 2_000_000_000
        /// Nothing arriving for this long ends it.
        var stall: TimeInterval = 120
        var overall: TimeInterval = 6 * 3600
    }

    /// Everything happens in a folder of its own inside `folder`, which goes whether this works, fails or is cancelled.
    static func fetch(_ link: RecordingLink, into folder: URL, progress: @escaping @Sendable (RecordingProgress) -> Void,
                      log: @escaping @Sendable (String) -> Void) async throws -> Fetched {
        let started = ContinuousClock.now
        do {
            let fetched = switch link.kind {
            case .media: try await fetchMedia(link, into: folder, progress: progress)
            case .page: try await fetchPage(link, into: folder, progress: progress)
            }
            log("fetched \(bytes(of: fetched.file)) bytes from \(link.site) in \(Int(started.duration(to: .now) / .seconds(1))) s")
            return fetched
        } catch {
            if !(error is CancellationError) { log("couldn't fetch from \(link.site): \((error as? RecordingError)?.localizedDescription ?? "\(type(of: error))")") }
            throw error
        }
    }

    /// Whether yt-dlp is installed on this Mac, for the paste sheet to say so before a link is added.
    public static func canFetchPages() async -> Bool {
        #if os(macOS)
        await NotesTools.locate(pageTool, path: NotesTools.searchPath()) != nil
        #else
        false
        #endif
    }

    /// Runs `work` in a new folder and moves the file it returns up into `folder`.
    static func inWorkFolder(_ folder: URL, _ work: (URL) async throws -> Fetched) async throws -> Fetched {
        let own = folder.appendingPathComponent("fetch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: own) }
        var fetched = try await work(own)
        try Task.checkCancellation()
        let kept = folder.appendingPathComponent(fetched.file.lastPathComponent)
        try? FileManager.default.removeItem(at: kept)
        try FileManager.default.moveItem(at: fetched.file, to: kept)
        fetched.file = kept
        return fetched
    }

    /// Throws `noSpace` unless `bytes` more fit with the headroom left over.
    static func checkSpace(for bytes: Int64, at folder: URL, _ limits: Limits) throws {
        // A URL remembers what it was told, so this asks through a new one each time.
        let values = try? URL(fileURLWithPath: folder.path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let free = values?.volumeAvailableCapacityForImportantUsage, free - bytes < limits.headroom { throw RecordingError.noSpace }
    }

    static func bytes(of file: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    // MARK: A media file's own address

    /// The configuration and the lookup are for tests, which have no network.
    static func fetchMedia(_ link: RecordingLink, into folder: URL, limits: Limits = Limits(), configuration: URLSessionConfiguration = .ephemeral,
                           lookUp: @escaping @Sendable (String) -> [[UInt8]] = { PublicHost.addresses(of: $0, asking: true) },
                           progress: @escaping @Sendable (RecordingProgress) -> Void) async throws -> Fetched {
        try await inWorkFolder(folder) { own in
            let file = try await MediaTransfer(link: link, folder: own, limits: limits, lookUp: lookUp) { fraction in
                progress(RecordingProgress(stage: .download, fraction: fraction))
            }.run(configuration)
            return Fetched(file: file, title: link.url.deletingPathExtension().lastPathComponent)
        }
    }

    /// The file extension for media that starts with `head`, told from its bytes; the type and name the site gives
    /// only settle what the bytes leave open. Throws for a page, and for media macOS doesn't play.
    static func mediaExtension(_ head: Data, type: String?, url: URL) throws -> String {
        let bytes = [UInt8](head.prefix(512)), type = type?.lowercased() ?? ""
        func text(_ range: Range<Int>) -> String { bytes.count >= range.upperBound ? String(decoding: bytes[range], as: UTF8.self) : "" }
        func unplayable(_ kind: String) -> RecordingError { .unsupported(url.lastPathComponent, kind) }
        switch text(4..<8) {
        case "ftyp":
            switch text(8..<12) {
            case "qt  ": return "mov"
            case "M4A ", "M4B ": return "m4a"
            default: return type.hasPrefix("audio/") ? "m4a" : "mp4"
            }
        case "moov", "mdat", "wide", "free", "skip", "pnot": return "mov"
        default: break
        }
        switch (text(0..<4), text(8..<12)) {
        case ("RIFF", "WAVE"), ("RF64", "WAVE"), ("BW64", "WAVE"): return "wav"
        case ("RIFF", "AVI "): return "avi"
        case ("FORM", "AIFF"), ("FORM", "AIFC"): return "aiff"
        case ("fLaC", _): return "flac"
        case ("caff", _): return "caf"
        case ("OggS", _): return "ogg"
        case ("#!AM", _): return "amr"
        default: break
        }
        if text(0..<3) == "ID3" { return type.contains("aac") ? "aac" : "mp3" }
        if text(0..<3) == "FLV" { throw unplayable("Flash video") }
        if bytes.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) { throw unplayable("WebM or Matroska media") }
        if bytes.starts(with: [0x30, 0x26, 0xB2, 0x75]) { throw unplayable("Windows Media") }
        if bytes.count > 1, bytes[0] == 0xFF {
            if bytes[1] & 0xF6 == 0xF0 { return "aac" }
            // The layer bits; without a layer it's the mark a UTF-16 text starts with.
            if bytes[1] & 0xE0 == 0xE0, [1, 2].contains(bytes[1] >> 1 & 3) { return "mp3" }
        }
        let first = bytes.first { !($0 == 0x20 || (0x09...0x0D).contains($0) || [0xEF, 0xBB, 0xBF].contains($0)) }
        let isText = type.hasPrefix("text/") || type.contains("json") || type.contains("xml") || first == UInt8(ascii: "<") || first == UInt8(ascii: "{")
        if isText || bytes.isEmpty {
            throw RecordingError.download("That address gave me a web page, not a recording. The link may have expired, or need you to be signed in.", code: .authRequired)
        }
        guard type.hasPrefix("audio/") || type.hasPrefix("video/") else { throw RecordingError.download("What's at that address isn't a video or sound I can read.", code: .unsupportedMedia) }
        return url.pathExtension.lowercased()
    }

    /// Why a request failed, without the address.
    static func reason(_ error: URLError, site: String) -> RecordingError {
        switch error.code {
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: .download("This Mac is offline. Connect it, then try again.", code: .networkError)
        case .cannotFindHost, .dnsLookupFailed: .download("I can't find \(site). Check the link, and that this Mac is online.", code: .networkError)
        case .cannotConnectToHost: .download("\(site) isn't answering. Try again later.", code: .networkError)
        case .timedOut: .download("\(site) stopped sending, so I gave up. Nothing was kept. Try again.", code: .networkError)
        case .networkConnectionLost: .download("The connection dropped partway, so nothing was kept. Try again.", code: .networkError)
        case .httpTooManyRedirects: .download("That link goes round in circles and never reaches a file.", code: .unsupportedMedia)
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid, .appTransportSecurityRequiresSecureConnection:
            .download("I couldn't make a secure connection to \(site).", code: .networkError)
        default: .download("I couldn't fetch that from \(site). Try again.", code: .networkError)
        }
    }

    static func reason(status: Int, site: String) -> RecordingError {
        switch status {
        case 401, 403: .download("\(site) wouldn't let me have it. The link may have expired, or need you to be signed in.", code: .authRequired)
        case 404, 410: .download("There's nothing at that address any more.", code: .mediaUnavailable)
        case 429: .download("\(site) has had too many requests from here. Wait a while, then try again.", code: .rateLimited)
        case 500...: .download("\(site) is having trouble (error \(status)). Try again later.", code: .networkError)
        default: .download("\(site) answered with something I didn't expect (\(status)).", code: .downloadFailed)
        }
    }
}

/// One media file over https, written as it arrives. No cookies, sign-ins or cache; every redirect is checked before
/// it's followed; the first bytes have to be media before any is written; and the size and disk limits hold whether
/// or not the site says how long the file is.
// shortcut: a dropped connection starts over on retry; keep the partial and ask for a Range if long files suffer.
private final class MediaTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct State {
        var task: URLSessionDataTask?
        var continuation: CheckedContinuation<URL, Error>?
        var cancelled = false
    }
    private let state = Mutex(State())
    private let link: RecordingLink
    private let folder: URL
    private let limits: RecordingDownloader.Limits
    private let lookUp: @Sendable (String) -> [[UInt8]]
    private let progress: @Sendable (Double) -> Void
    // Confined to the session's serial delegate queue.
    private var head = Data()
    private var type: String?
    private var expected: Int64?
    private var file: (url: URL, handle: FileHandle)?
    private var received: Int64 = 0
    private var checkedAt: Int64 = 0
    private var reportedAt = ContinuousClock.now
    private var failure: Error?

    init(link: RecordingLink, folder: URL, limits: RecordingDownloader.Limits, lookUp: @escaping @Sendable (String) -> [[UInt8]],
         progress: @escaping @Sendable (Double) -> Void) {
        self.link = link
        self.folder = folder
        self.limits = limits
        self.lookUp = lookUp
        self.progress = progress
    }

    func run(_ base: URLSessionConfiguration) async throws -> URL {
        let configuration = base.copy() as! URLSessionConfiguration
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Starts again each time something arrives.
        configuration.timeoutIntervalForRequest = limits.stall
        configuration.timeoutIntervalForResource = limits.overall
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: link.url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let task = session.dataTask(with: request)
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let cancelled = state.withLock { state in
                        state.continuation = continuation
                        state.task = task
                        return state.cancelled
                    }
                    // On the delegate's queue, because looking a name up can take a while.
                    queue.addOperation { [self] in
                        do { try PublicHost.check(link.url, lookUp: lookUp) } catch { failure = error }
                        if cancelled || failure != nil { task.cancel() } else { task.resume() }
                    }
                }
            } onCancel: {
                state.withLock { state in
                    state.cancelled = true
                    state.task?.cancel()
                }
            }
        } catch let error as URLError {
            throw RecordingDownloader.reason(error, site: link.site)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        do {
            guard let url = request.url else { throw URLError(.badServerResponse) }
            try PublicHost.check(url, lookUp: lookUp)
            completionHandler(request)
        } catch {
            failure = error
            completionHandler(nil)
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        do {
            if let failure { throw failure }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw RecordingDownloader.reason(status: status, site: link.site) }
            type = response.mimeType
            if response.expectedContentLength > 0 { expected = response.expectedContentLength }
            guard expected ?? 0 <= limits.bytes else { throw RecordingError.tooLarge(limits.bytes) }
            try RecordingDownloader.checkSpace(for: expected ?? 0, at: folder, limits)
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            received += Int64(data.count)
            guard received <= limits.bytes else { throw RecordingError.tooLarge(limits.bytes) }
            if received - checkedAt >= 64_000_000 {
                checkedAt = received
                try RecordingDownloader.checkSpace(for: max(0, (expected ?? 0) - received), at: folder, limits)
            }
            if let file {
                try file.handle.write(contentsOf: data)
            } else {
                head.append(data)
                if head.count >= 512 { try open() }
            }
            if let expected, reportedAt.duration(to: .now) >= .milliseconds(200) {
                reportedAt = .now
                progress(min(1, Double(received) / Double(expected)))
            }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    /// Creates the file, named for what its first bytes are.
    private func open() throws {
        let url = folder.appendingPathComponent("media." + (try RecordingDownloader.mediaExtension(head, type: type, url: link.url)))
        try head.write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        file = (url, handle)
        head = Data()
    }

    /// A name can be looked up twice and answer differently, so what was really connected to counts too.
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let reached = metrics.transactionMetrics.filter { !$0.isProxyConnection }.compactMap(\.remoteAddress)
        if failure == nil, reached.contains(where: { PublicHost.addresses(of: $0, asking: false).contains(where: PublicHost.isPrivate) }) {
            failure = RecordingError.unsupportedLink(PublicHost.refusal)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let result = Result<URL, Error> {
            defer { try? file?.handle.close() }
            if state.withLock({ $0.cancelled }) { throw CancellationError() }
            if let failure = failure ?? error { throw failure }
            if file == nil { try open() }
            // Some connections end early without saying so.
            if let expected, received < expected { throw URLError(.networkConnectionLost) }
            guard let file else { throw URLError(.badServerResponse) }
            progress(1)
            return file.url
        }
        state.withLock { state in
            defer { state.continuation = nil }
            return state.continuation
        }?.resume(with: result)
    }
}
