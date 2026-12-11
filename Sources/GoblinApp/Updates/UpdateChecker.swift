import AppKit
import Combine
import CryptoKit
import GoblinCore

enum UpdateFailure: Error, LocalizedError {
    case authentication, noReleases, http(Int), invalidRelease, invalidArchive, signature, incompatible
    case notPackaged, notInstalled, busy(UpdateBlocker), command, checksum

    var errorDescription: String? {
        switch self {
        case .authentication: "GitHub access is unavailable. Sign in with gh or save a token with Contents read access to gobdotlink/gob.lin."
        case .noReleases: "No release found. If you have repository access, no release may have been published yet."
        case .http(let status): "GitHub returned HTTP \(status). Try again later."
        case .invalidRelease: "The release is missing its versioned gob.lin ZIP."
        case .invalidArchive: "The update archive is invalid. The installed app has not changed."
        case .signature: "The update does not match this app’s signing identity. Install a trusted release manually when changing certificates."
        case .incompatible: "This release requires a newer macOS version or a different Mac architecture."
        case .notPackaged: "Run a certificate-signed copy of gob.lin to install updates."
        case .notInstalled: UpdateBlocker.notInstalled.message
        case .busy(let blocker): blocker.message
        case .command: "The update could not be prepared. The installed app has not changed."
        case .checksum: "The update download failed its integrity check. Try again."
        }
    }

    /// For the development log: the case, plus a blocker or status, and nothing a person typed.
    var kind: String {
        switch self {
        case .busy(let blocker): "busy.\(blocker.rawValue)"
        case .http(let status): "http.\(status)"
        default: String(describing: self)
        }
    }

    static func kind(of error: Error) -> String {
        switch error {
        case let error as UpdateFailure: error.kind
        case let error as URLError: "network.\(error.code.rawValue)"
        case is DecodingError: "decoding"
        default: "other"
        }
    }
}

struct GitHubRelease: Decodable, Sendable {
    struct Asset: Decodable, Sendable {
        let id: Int
        let name: String
        let size: Int64
        let digest: String?
    }
    let tag_name: String
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]

    var version: ReleaseVersion? { ReleaseVersion(tag_name) }
    var archive: Asset? {
        guard !draft, !prerelease, let version else { return nil }
        return assets.first { $0.name == "gob.lin-\(version).zip" && $0.size > 0 && $0.size <= 250_000_000 }
    }
}

/// Keep only decoded metadata in memory. Even a manual check must contact GitHub.
struct ReleaseValidator {
    private let credential: SHA256.Digest?
    let tag: String
    let release: GitHubRelease

    init?(response: URLResponse, token: String?, release: GitHubRelease) {
        guard let tag = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag"),
              !tag.isEmpty, release.archive != nil else { return nil }
        self.tag = tag
        self.release = release
        credential = token.map { SHA256.hash(data: Data($0.utf8)) }
    }

    func matches(_ token: String?) -> Bool {
        credential == token.map { SHA256.hash(data: Data($0.utf8)) }
    }
}

@MainActor
final class UpdateChecker: ObservableObject {
    enum Phase: Equatable {
        case idle, checking, upToDate, available(String), downloading, installing, failed(String)
    }
    static let repository = "gobdotlink/gob.lin"
    // ponytail: same preferences compromise as RewriteKeyStore; move back to Keychain with the certificate.
    private static let tokenKey = "updateGitHubToken"
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var ghAuthenticated = false
    /// Why the last install attempt failed, other than a blocker (which the menu reads live). A failed check isn't one.
    @Published private(set) var installFailure: String?
    /// What stops a relaunch right now. Unset, nothing has said one is safe.
    var blocker: () -> UpdateBlocker? = { .dictating }
    /// Called once the installer is running, just before quitting, to let go of anything that would otherwise ask to stay.
    var beforeRelaunch: () -> Void = {}
    /// Each check or install that fails, as its step and `UpdateFailure.kind(of:)`.
    var onFailure: (_ step: String, _ kind: String) -> Void = { _, _ in }
    private var timer: Timer?
    private var task: Task<Void, Never>?
    private var release: GitHubRelease?
    private var validator: ReleaseValidator?

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? GoblinMetadata.version
    }
    var isBusy: Bool { phase == .checking || phase == .downloading || phase == .installing }
    var availableVersion: String? { release?.version?.description }
    var status: String {
        switch phase {
        case .idle: "Checks GitHub Releases at launch and every hour."
        case .checking: "Checking for updates…"
        case .upToDate: "You’re up to date · v\(currentVersion)"
        case .available(let version): "v\(version) is available."
        case .downloading: "Downloading and verifying update…"
        case .installing: "Restarting to install update…"
        case .failed(let message): message
        }
    }

    func start() {
        guard timer == nil else { return }
        check()
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
    }

    func stop() { timer?.invalidate(); timer = nil; task?.cancel() }

    func saveToken(_ value: String) {
        guard !isBusy else { return }
        let token = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if token.isEmpty { UserDefaults.standard.removeObject(forKey: Self.tokenKey) }
        else { UserDefaults.standard.set(token, forKey: Self.tokenKey) }
        check()
    }

    func check() {
        guard !isBusy else { return }
        phase = .checking
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let token = try await credentials()
                let latest = try await latestRelease(token: token)
                try Task.checkCancellation()
                guard let version = latest.version, latest.archive != nil,
                      let current = ReleaseVersion(currentVersion) else { throw UpdateFailure.invalidRelease }
                release = version > current ? latest : nil
                installFailure = nil
                phase = release == nil ? .upToDate : .available(version.description)
            } catch is CancellationError { phase = .idle }
            catch { fail(error, step: "check") }
        }
    }

    func install() {
        guard !isBusy, let release, let asset = release.archive, let version = release.version else { return }
        installFailure = nil
        if let blocker = blocker() { fail(UpdateFailure.busy(blocker), step: "install"); return }
        phase = .downloading
        task = Task { [weak self] in
            guard let self else { return }
            var staging: URL?
            var handedOff = false
            defer { if !handedOff, let staging { try? FileManager.default.removeItem(at: staging) } }
            do {
                let token = try await credentials()
                let bundle = Bundle.main.bundleURL
                staging = try UpdateInstaller.stagingDirectory(for: bundle)
                let request = request(path: "releases/assets/\(asset.id)", token: token, accept: "application/octet-stream")
                let session = URLSession(configuration: .ephemeral, delegate: UpdateRedirects(), delegateQueue: nil)
                defer { session.invalidateAndCancel() }
                let (download, response) = try await session.download(for: request)
                defer { try? FileManager.default.removeItem(at: download) }
                try validate(response, authenticated: token != nil)
                let archive = staging!.appendingPathComponent("update.zip")
                try FileManager.default.moveItem(at: download, to: archive)
                let directory = staging!
                let requirement = try UpdateInstaller.currentRequirement()
                try await Task.detached {
                    try UpdateInstaller.prepare(archive: archive, in: directory, asset: asset,
                                                version: version, requirement: requirement)
                }.value
                try Task.checkCancellation()
                if let blocker = blocker() { throw UpdateFailure.busy(blocker) }
                try UpdateInstaller.launchHelper(in: directory, replacing: bundle)
                handedOff = true
                beforeRelaunch()
                phase = .installing
                Self.requestTermination()
            } catch is CancellationError { phase = .idle }
            catch { fail(error, step: "install") }
        }
    }

    private func fail(_ error: Error, step: String) {
        // Quitting cancels a check or download; that isn't a failure to show or log.
        if Task.isCancelled || (error as? URLError)?.code == .cancelled { phase = .idle; return }
        phase = .failed(message(error))
        // A blocker comes and goes; the menu reads it live instead.
        if step == "install" {
            if case .busy = error as? UpdateFailure {} else { installFailure = message(error) }
        }
        onFailure(step, UpdateFailure.kind(of: error))
    }

    /// The app's own quit, set by its delegate: it closes any sheet first, since AppKit ignores a terminate while
    /// one is up. Unset, as in the standalone check, AppKit's terminate is asked directly.
    static var quit: (target: NSObject, action: Selector)?

    static func requestTermination() {
        // AppKit enters a nested event loop while awaiting async shutdown. Enter
        // termination from a run-loop callback, outside both the Swift task and
        // the main dispatch queue, so shutdown can use the main actor's queue.
        if let quit {
            quit.target.perform(quit.action, with: nil, afterDelay: 0)
        } else {
            NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
        }
    }

    private func credentials() async throws -> String? {
        let token = await Task.detached { () -> String? in
            for path in ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"] where FileManager.default.isExecutableFile(atPath: path) {
                if let data = try? UpdateInstaller.run(path, ["auth", "token", "--hostname", "github.com"]),
                   let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                    return value
                }
            }
            return nil
        }.value
        try Task.checkCancellation()
        ghAuthenticated = token != nil
        return token ?? UserDefaults.standard.string(forKey: Self.tokenKey)
    }

    private func request(path: String, token: String?, accept: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repository)/\(path)")!)
        request.timeoutInterval = 60
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("gob.lin/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    private func latestRelease(token: String?) async throws -> GitHubRelease {
        let session = URLSession(configuration: .ephemeral, delegate: UpdateRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = request(path: "releases/latest", token: token, accept: "application/vnd.github+json")
        if validator?.matches(token) != true { validator = nil }
        request.setValue(validator?.tag, forHTTPHeaderField: "If-None-Match")
        let (data, response) = try await session.data(for: request)
        if (response as? HTTPURLResponse)?.statusCode == 304, let validator { return validator.release }
        try validate(response, authenticated: token != nil)
        let latest = try JSONDecoder().decode(GitHubRelease.self, from: data)
        validator = ReleaseValidator(response: response, token: token, release: latest)
        return latest
    }

    private func validate(_ response: URLResponse, authenticated: Bool) throws {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 404 { throw authenticated ? UpdateFailure.noReleases : UpdateFailure.authentication }
        if code == 401 || code == 403 { throw UpdateFailure.authentication }
        guard code == 200 else { throw UpdateFailure.http(code) }
    }

    private func message(_ error: Error) -> String {
        if error is URLError { return "Could not reach GitHub. Check your connection and try again." }
        if let error = error as? UpdateFailure { return error.localizedDescription }
        return "The update could not be completed. The installed app has not changed. Try again."
    }
}

/// Asset requests redirect to signed storage URLs; credentials must stay on api.github.com.
final class UpdateRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard request.url?.scheme == "https" else { return nil }
        var request = request
        if request.url?.host != "api.github.com" { request.setValue(nil, forHTTPHeaderField: "Authorization") }
        return request
    }
}
