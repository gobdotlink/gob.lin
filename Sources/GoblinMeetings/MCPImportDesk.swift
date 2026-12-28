import CryptoKit
import Foundation
import Observation

/// What the MCP server, a process of its own, asks the app.
public enum MCPImportRequest: Codable, Sendable, Equatable {
    case file(String)
    case link(String)
    case automatic(UUID, String, String)
    case status(UUID)
}

public struct MCPImportReply: Codable, Sendable, Equatable {
    /// The import's, and the recording's own unless that was here already.
    public var id: UUID
    public var state: State

    public enum State: Codable, Sendable, Equatable {
        /// Waiting for the person's yes.
        case asking
        case adding
        case added(UUID)
        /// It was here already, as this recording.
        case existing(UUID)
        case declined
        case refused(String)
        case unknown

        var isOpen: Bool { self == .asking || self == .adding }
    }
}

extension MCPImportRequest {
    /// Whether a signed job's signature is right for its ID and address; true for any other request, which needs none. The app
    /// checks it itself: neither the MCP server nor its client can say which key file counts.
    func authorized(by file: URL) -> Bool {
        guard case .automatic(let job, let url, let signature) = self else { return true }
        #if os(macOS)
        guard url.utf8.count <= 128, signature.utf8.count == 44, let mac = Data(base64Encoded: signature) else { return false }
        let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o600,
              (64...65).contains(info.st_size), let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 66),
              let hex = String(data: data, encoding: .utf8), hex.wholeMatch(of: /[0-9a-f]{64}\n?/) != nil else { return false }
        let bytes = hex.matches(of: /[0-9a-f]{2}/).compactMap { UInt8($0.output, radix: 16) }
        let payload = Data("automatic-import-v1\n\(job.uuidString.lowercased())\n\(url)".utf8)
        return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: payload, using: SymmetricKey(data: bytes))
        #else
        return false
        #endif
    }
}

/// Takes what AI apps want added. A YouTube link, and a video job signed with the person's own key, go in on the standing
/// yes in Settings. A file, and any other address, waits on the Recordings page until the person says yes to that one.
/// Nothing comes up by itself.
@MainActor @Observable
public final class MCPImportDesk {
    public enum Source: Sendable, Equatable {
        case file(URL)
        case link(RecordingLink)
    }

    /// One waiting for a yes.
    public struct Ask: Sendable, Equatable, Identifiable {
        public let id: UUID
        public let source: Source

        /// The file's whole path, or the address without its query, which can hold a secret. A link can lead to a file whose
        /// name would read as something else here, so what would do that is replaced. The AI app isn't told.
        public var place: String {
            switch source {
            case .file(let file): String(String.UnicodeScalarView(file.path.unicodeScalars.map { MCPImportDesk.misleads($0) ? "\u{FFFD}" : $0 }))
            case .link(let link): link.saved.page.absoluteString
            }
        }
        /// The address goes on after what `place` shows.
        public var hidesQuery: Bool { if case .link(let link) = source { link.saved.needsFreshLink } else { false } }
    }

    private struct Import {
        let request: MCPImportRequest
        var state: MCPImportReply.State
    }

    nonisolated static let off = MCPLibraryAccess.refusal(.imports, meetings: false, recordings: false, imports: false) ?? "AI apps can't add recordings."
    nonisolated static let unsigned = "gob.lin couldn't confirm that this request was signed on this Mac, so nothing was added."
    nonisolated static let unusable = "gob.lin couldn't add that. Check that it's there, and that it's audio or video macOS can play."
    /// Asked for and not in the library yet, at most.
    static let limit = 20

    nonisolated static func refusalClassification(for reason: String) -> (status: String, code: RecordingFailureCode) {
        if reason == Self.off { return ("disabled", .importsDisabled) }
        if reason == Self.unsigned { return ("refused", .invalidSignature) }
        if reason.contains("already waiting") { return ("refused", .queueFull) }
        if reason == Self.unusable { return ("refused", .unusable) }
        return ("refused", .invalidRequest)
    }

    public private(set) var asked: [Ask] = []
    /// Since launch, by the ID the AI app was given. Only in memory, as a link can hold a secret.
    @ObservationIgnored private var imports: [UUID: Import] = [:]
    @ObservationIgnored private var port: MCPImportPort?
    private let automaticKey: URL
    private let allowed: @MainActor () -> Bool
    private let enqueue: @MainActor (@escaping @MainActor () async -> Void) -> Void
    private let bring: @MainActor (_ source: Source, _ id: UUID, _ approved: Bool) async throws -> (id: UUID, isNew: Bool)
    /// What came of one the person said yes to.
    @ObservationIgnored public var onApproved: @MainActor (Result<UUID, any Error>) -> Void = { _ in }

    /// `allowed` is asked for every request and again right before anything is read or fetched. `enqueue` runs work after
    /// what's being added now, and `bring` adds one under an ID or finds it already here: both the app's own. `bring` is
    /// told whether the person said yes to this one.
    public init(automaticKey: URL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".config/goblin/automatic-import.key"),
                allowed: @escaping @MainActor () -> Bool, enqueue: @escaping @MainActor (@escaping @MainActor () async -> Void) -> Void,
                bring: @escaping @MainActor (_ source: Source, _ id: UUID, _ approved: Bool) async throws -> (id: UUID, isNew: Bool)) {
        self.automaticKey = automaticKey
        self.allowed = allowed
        self.enqueue = enqueue
        self.bring = bring
    }

    /// Hears the MCP server from now on.
    public func open(root: URL) { port = MCPImportPort(root: root) { [weak self] in self?.answer($0) ?? .init(id: UUID(), state: .unknown) } }

    /// Hears nothing more. What's asked from now on reads as gob.lin being closed.
    public func close() { port = nil }

    /// Answers at once. Until the person said yes, it tells nothing about a file, not even whether there is one.
    @discardableResult
    public func answer(_ request: MCPImportRequest) -> MCPImportReply {
        if case .status(let id) = request { return .init(id: id, state: imports[id]?.state ?? .unknown) }
        let id = UUID()
        func refuse(_ why: String) -> MCPImportReply { .init(id: id, state: .refused(why)) }
        guard allowed() else {
            recheck()
            return refuse(Self.off)
        }
        guard request.authorized(by: automaticKey) else { return refuse(Self.unsigned) }
        if let same = imports.first(where: { $0.value.request == request && $0.value.state.isOpen }) { return .init(id: same.key, state: same.value.state) }
        guard imports.values.count(where: \.state.isOpen) < Self.limit else { return refuse("\(Self.limit) are already waiting to be added. Let the person look at those first.") }
        switch request {
        case .status: break
        case .file(let path):
            guard path.hasPrefix("/"), path.utf8.count < Int(PATH_MAX), !path.unicodeScalars.contains(where: Self.misleads) else {
                return refuse("That isn't a file's full path.")
            }
            imports[id] = Import(request: request, state: .asking)
            Task {
                // Where it really leads. Off the main thread: a disk on the network can take a while to say.
                let file = await Self.real(URL(fileURLWithPath: path))
                if imports[id]?.state == .asking { asked.append(Ask(id: id, source: .file(file))) }
            }
        case .automatic(_, let text, _):
            guard let link = try? RecordingLink(automatic: text) else { return refuse(Self.unusable) }
            imports[id] = Import(request: request, state: .adding)
            add(.link(link), id, approved: false)
        case .link(let text):
            let link: RecordingLink
            do { link = try RecordingLink(text) } catch { return refuse(error.localizedDescription) }
            // The person sees all of what they say yes to, and one that filled the page would push the buttons off it.
            guard link.saved.page.absoluteString.utf8.count < Int(PATH_MAX) else { return refuse("That address is too long to show in full, so I can't ask about it.") }
            imports[id] = Import(request: request, state: .asking)
            // Its address was made again from the video's ID, so nothing else goes along. Any other could carry off what
            // the AI app has read here.
            if link.saved.identity.hasPrefix("youtube:") { add(.link(link), id, approved: false) } else { asked.append(Ask(id: id, source: .link(link))) }
        }
        return .init(id: id, state: imports[id]?.state ?? .unknown)
    }

    public func approve(_ id: UUID) {
        recheck()
        guard let ask = asked.first(where: { $0.id == id }) else { return }
        asked.removeAll { $0.id == id }
        add(ask.source, id, approved: true)
    }

    public func decline(_ id: UUID) {
        guard asked.contains(where: { $0.id == id }) else { return }
        asked.removeAll { $0.id == id }
        imports[id]?.state = .declined
    }

    /// Lets go of everything still waiting once adding was turned off.
    public func recheck() {
        guard !allowed() else { return }
        if !asked.isEmpty { asked = [] }
        for (id, one) in imports where one.state == .asking { imports[id]?.state = .refused(Self.off) }
    }

    private func add(_ source: Source, _ id: UUID, approved: Bool) {
        imports[id]?.state = .adding
        enqueue { [self] in
            do {
                if case .file(let file) = source, await Self.real(file).path != file.path {
                    throw MCPIngest.Failure("\(file.lastPathComponent) isn't the file it was when I asked about it.")
                }
                // The key was taken away while others were being added.
                guard imports[id]?.request.authorized(by: automaticKey) == true else {
                    imports[id]?.state = .refused(Self.unsigned)
                    return
                }
                // Turned off while others were being added, or while a disk took its time.
                guard allowed() else { throw MCPIngest.Failure(Self.off) }
                let added = try await bring(source, id, approved)
                imports[id]?.state = added.isNew ? .added(added.id) : .existing(added.id)
                if approved { onApproved(.success(added.id)) }
            } catch {
                // The person sees what went wrong. An AI app doesn't: an error can name the file a link led to, or its folder.
                imports[id]?.state = .refused(allowed() ? Self.unusable : Self.off)
                if approved { onApproved(.failure(error)) }
            }
        }
    }

    @concurrent private static func real(_ file: URL) async -> URL { file.resolvingSymlinksInPath() }

    /// Would make a path read as something else on the page: a line break, or a mark that turns the text around.
    nonisolated private static func misleads(_ scalar: Unicode.Scalar) -> Bool {
        [.control, .lineSeparator, .paragraphSeparator].contains(scalar.properties.generalCategory) || scalar.properties.isBidiControl
    }
}

/// A named port on this Mac, for this login only, between the MCP server and the app. Nothing is written down on the way.
/// Its name comes from the library's folder, so a server on another library, or a test's, never reaches this one.
@MainActor
final class MCPImportPort {
    private let answer: @MainActor (MCPImportRequest) -> MCPImportReply
    private var port: CFMessagePort?

    /// Listens until it's let go. Nil when another copy of the app already does for this library.
    init?(root: URL, answer: @escaping @MainActor (MCPImportRequest) -> MCPImportReply) {
        self.answer = answer
        var context = CFMessagePortContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        port = CFMessagePortCreateLocal(nil, Self.name(root) as CFString, { _, _, data, info in
            guard let data = data as Data?, let address = info.map({ UInt(bitPattern: $0) }) else { return nil }
            // The port is only on the main run loop.
            let reply = MainActor.assumeIsolated { () -> Data? in
                guard let info = UnsafeRawPointer(bitPattern: address), let request = try? JSONDecoder().decode(MCPImportRequest.self, from: data) else { return nil }
                return try? JSONEncoder().encode(Unmanaged<MCPImportPort>.fromOpaque(info).takeUnretainedValue().answer(request))
            }
            return reply.map { Unmanaged.passRetained($0 as CFData) }
        }, &context, nil)
        guard let port else { return nil }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMessagePortCreateRunLoopSource(nil, port, 0), .commonModes)
    }

    isolated deinit { if let port { CFMessagePortInvalidate(port) } }

    nonisolated static func name(_ root: URL) -> String {
        let digest = SHA256.hash(data: Data(root.standardizedFileURL.path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return "app.goblin.dictation.imports.\(digest)"
    }

    /// Waits a few seconds at most.
    nonisolated static func send(_ request: MCPImportRequest, to root: URL) throws -> MCPImportReply {
        guard let port = CFMessagePortCreateRemote(nil, name(root) as CFString) else {
            throw MCPIngest.Failure("gob.lin isn't open, so nothing can be added. Ask the person to open it, then try again.",
                                    status: "app_unavailable", code: .appNotRunning, appOpen: false)
        }
        var reply: Unmanaged<CFData>?
        let sent = CFMessagePortSendRequest(port, 0, try JSONEncoder().encode(request) as CFData, 3, 3, CFRunLoopMode.defaultMode.rawValue, &reply)
        guard sent == kCFMessagePortSuccess, let data = reply?.takeRetainedValue() as Data? else {
            throw MCPIngest.Failure("gob.lin didn't answer in time. Try again in a moment.",
                                    status: "app_unavailable", code: .appTimeout, appOpen: false)
        }
        return try JSONDecoder().decode(MCPImportReply.self, from: data)
    }
}
