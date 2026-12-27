import AVFoundation
import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// A web address someone pasted, checked and understood before anything is asked for.
public struct RecordingLink: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// The address of a media file.
        case media
        /// A video page on a known site, fetched with yt-dlp.
        case page
    }

    public let kind: Kind
    /// The full address to fetch, which can hold a secret query: never saved, shown or logged.
    public let url: URL
    /// What may be saved.
    public let saved: RecordingSource.Link
    /// "YouTube", or the host.
    public let site: String

    /// Throws `notALink` or `unsupportedLink` with the reason.
    public init(_ text: String) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 8192, !text.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            guard text.components(separatedBy: "https://").count > 2 else { throw RecordingError.notALink }
            throw RecordingError.unsupportedLink("That's more than one link. Paste them one at a time.")
        }
        guard var parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased() else { throw RecordingError.notALink }
        guard scheme != "http" else { throw RecordingError.unsupportedLink("That link isn't secure. Paste one that starts with https.") }
        guard scheme == "https", var host = parts.encodedHost?.lowercased(), !host.isEmpty else { throw RecordingError.notALink }
        guard parts.user == nil, parts.password == nil else {
            throw RecordingError.unsupportedLink("That link has a name or password in it. Paste one without, so I never hold it.")
        }
        if host.hasSuffix(".") { host.removeLast() }
        // Any other character, or one written as a % code, is a name that could be read two ways.
        guard host.hasPrefix("[") || host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-._".contains($0)) }) else { throw RecordingError.notALink }
        guard !PublicHost.isLocal(host) else { throw RecordingError.unsupportedLink(PublicHost.refusal) }

        // A media fragment ("#t=90"). Fragments never reach the site, so the rest of one is dropped.
        let fragmentStart = parts.fragment.flatMap { $0.hasPrefix("t=") ? Self.seconds(String($0.dropFirst(2))) : nil }
        parts.fragment = nil
        parts.scheme = "https"
        parts.encodedHost = host

        if ["youtu.be", "youtube.com", "youtube-nocookie.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            let id = try Self.youTubeVideo(host: host, path: parts.path, query: parts.queryItems ?? [])
            guard let page = URL(string: "https://www.youtube.com/watch?v=\(id)") else { throw RecordingError.notALink }
            let asked = ["t", "start", "time_continue"].lazy.compactMap { name in parts.queryItems?.first { $0.name == name }?.value }.first
            self.init(kind: .page, url: page, saved: .init(identity: "youtube:\(id)", page: page, startAt: asked.flatMap(Self.seconds) ?? fragmentStart), site: "YouTube")
            return
        }

        let query = parts.percentEncodedQueryItems ?? []
        guard let url = parts.url else { throw RecordingError.notALink }
        parts.query = nil
        guard let bare = parts.url else { throw RecordingError.notALink }
        let kind = try Self.kind(of: bare, hasQuery: !query.isEmpty)
        self.init(kind: kind, url: url,
                  saved: .init(identity: Self.identity(bare, query), page: bare, needsFreshLink: !query.isEmpty, startAt: fragmentStart),
                  site: host.hasPrefix("www.") ? String(host.dropFirst(4)) : host)
    }

    /// A signed job's address: exactly one YouTube video or X clip, in the one spelling that's signed.
    init(automatic text: String) throws {
        guard text.utf8.allSatisfy({ $0 < 128 }) else { throw RecordingError.notALink }
        let link: RecordingLink
        if text.wholeMatch(of: #/https://www\.youtube\.com/watch\?v=[a-zA-Z0-9_-]{11}/#) != nil {
            link = try RecordingLink(text)
        } else if let post = text.wholeMatch(of: #/https://x\.com/(?:[a-z0-9_]{1,15}|i/web)/status/[0-9]{1,20}(?:/video/([1-9][0-9]{0,5}))?/#), post.1 != "1" {
            // Even the first attachment must be explicit: a bare post can resolve to a playlist or another page.
            link = try RecordingLink(post.1 == nil ? text + "/video/1" : text)
        } else { throw RecordingError.notALink }
        var saved = link.saved
        saved.automatic = true
        self.init(kind: .page, url: link.url, saved: saved, site: link.site)
    }

    /// The link again from what was saved, for a retry after a relaunch; nil when the full address wasn't kept.
    init?(saved: RecordingSource.Link) throws {
        guard !saved.needsFreshLink else { return nil }
        let link = try RecordingLink(saved.page.absoluteString)
        self.init(kind: link.kind, url: link.url, saved: saved, site: link.site)
    }

    private init(kind: Kind, url: URL, saved: RecordingSource.Link, site: String) {
        self.kind = kind
        self.url = url
        self.saved = saved
        self.site = site
    }

    // MARK: YouTube

    /// The video's ID from any of YouTube's addresses, whatever playlist or tracking came along with it.
    private static func youTubeVideo(host: String, path: String, query: [URLQueryItem]) throws -> String {
        let steps = path.split(separator: "/").map(String.init)
        let first = steps.first ?? ""
        let candidate: String? = if host.hasSuffix("youtu.be") {
            first
        } else if first == "watch" {
            query.first { $0.name == "v" }?.value ?? steps.dropFirst().first
        } else if ["shorts", "live", "embed", "v", "e"].contains(first) {
            steps.dropFirst().first
        } else {
            nil
        }
        // "embed/videoseries" (a playlist) and "embed/live_stream" (a channel) are as long as an ID.
        if let candidate, !["videoseries", "live_stream"].contains(candidate), candidate.wholeMatch(of: /[A-Za-z0-9_\-]{11}/) != nil { return candidate }
        if query.contains(where: { $0.name == "list" }) || first == "playlist" {
            throw RecordingError.unsupportedLink("That's a whole playlist. Paste the link of one video in it.")
        }
        if first.hasPrefix("@") || ["channel", "c", "user"].contains(first) || candidate == "live_stream" {
            throw RecordingError.unsupportedLink("That's a channel. Paste the link of one of its videos.")
        }
        throw RecordingError.unsupportedLink("That YouTube link doesn't lead to a video. Paste the link of the video itself.")
    }

    /// "90", "90s" or "1h2m3s" in seconds.
    static func seconds(_ text: String) -> Double? {
        guard !text.isEmpty, let match = text.lowercased().wholeMatch(of: /(?:(\d{1,3})h)?(?:(\d{1,4})m)?(?:(\d{1,6})s?)?/) else { return nil }
        func number(_ part: Substring?) -> Double { part.flatMap { Double($0) } ?? 0 }
        return number(match.1) * 3600 + number(match.2) * 60 + number(match.3)
    }

    // MARK: Everywhere else

    private static func kind(of url: URL, hasQuery: Bool) throws -> Kind {
        let ending = url.pathExtension.lowercased()
        let type = UTType(filenameExtension: ending)
        // macOS itself has no type for Matroska.
        if ending == "mkv" || type?.conforms(to: .audiovisualContent) == true {
            guard let type, AVURLAsset.audiovisualTypes().contains(where: { $0.rawValue == type.identifier }) else {
                throw RecordingError.unsupportedLink("That's a .\(ending) file, which macOS doesn't play. Paste a link to an MP4, MOV, MP3 or M4A instead.")
            }
            return .media
        }
        if let type, [UTType.image, .archive, .diskImage, .compositeContent, .spreadsheet, .presentation].contains(where: { type.conforms(to: $0) }) {
            throw RecordingError.unsupportedLink("That's a .\(ending) file, not a recording. Paste a link to a video or some sound.")
        }
        guard url.path.contains(where: { $0 != "/" }) || hasQuery else {
            throw RecordingError.unsupportedLink("That's a site's front page. Paste the link of the page the video is on.")
        }
        return .page
    }

    /// What only signs a storage address, by the services that document it: each takes the path as the file's name, so
    /// a link signed again is still the same file.
    private static let signing: Set = ["awsaccesskeyid", "googleaccessid", "signature", "expires", "key-pair-id", "policy",
                                       "sig", "se", "sp", "sv", "sr", "st", "spr", "sks", "ske", "skoid", "sktid", "skt", "skv"]

    /// Two addresses are one recording when their paths match and so does everything in the query but a storage
    /// signature. Elsewhere the query can be what picks the media ("/download.mp4?id=5"), so addresses that differ
    /// there stay apart, also in its order: a site can take the first of two "part"s. What's left of the query is kept
    /// only as a digest, since it can hold a secret. `query` is still percent-encoded, so no two read the same.
    private static func identity(_ bare: URL, _ query: [URLQueryItem]) -> String {
        func name(_ item: URLQueryItem) -> String { (item.name.removingPercentEncoding ?? item.name).lowercased() }
        let signed = query.contains { ["x-amz-signature", "x-goog-signature", "signature", "sig"].contains(name($0)) }
        let telling = query.filter { item in
            let name = name(item)
            return !signed || !(signing.contains(name) || ["x-amz-", "x-goog-", "response-content-"].contains { name.hasPrefix($0) })
        }
        guard !telling.isEmpty else { return bare.absoluteString }
        let text = telling.map { $0.name + ($0.value.map { "=" + $0 } ?? "") }.joined(separator: "&")
        return bare.absoluteString + "#" + SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

/// Keeps links on the public internet. A page or a redirect could otherwise have gob.lin ask this Mac, the person's
/// router or their company's servers for something.
enum PublicHost {
    static let refusal = "That address is on this Mac or a private network, so I won't fetch it."

    /// Told from the name alone, asking nobody.
    static func isLocal(_ host: String) -> Bool {
        let numeric = addresses(of: host, asking: false)
        guard numeric.isEmpty else { return numeric.contains(where: isPrivate) }
        return !host.contains(".") || [".local", ".localhost", ".internal", ".home.arpa", ".lan"].contains { host.hasSuffix($0) }
    }

    /// Looks the name up and refuses it when any address it has is private. A name that can't be looked up passes:
    /// a proxy may know it, and otherwise the request fails with the real reason.
    static func check(_ url: URL, lookUp: (String) -> [[UInt8]] = { addresses(of: $0, asking: true) }) throws {
        guard url.scheme?.lowercased() == "https", let host = url.host()?.lowercased(), url.user() == nil else {
            throw RecordingError.unsupportedLink("That link leads to an address that isn't secure, so I stopped.")
        }
        guard !isLocal(host), !lookUp(host).contains(where: isPrivate) else { throw RecordingError.unsupportedLink(refusal) }
    }

    /// The IPv4 (4 bytes) and IPv6 (16) addresses of a host. Without `asking`, only of one that is an address itself,
    /// in any spelling the system would connect to ("127.1", "0x7f.1", "2130706433").
    static func addresses(of host: String, asking: Bool) -> [[UInt8]] {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = asking ? 0 : AI_NUMERICHOST
        var found: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), nil, &hints, &found) == 0 else { return [] }
        defer { freeaddrinfo(found) }
        return sequence(first: found, next: { $0?.pointee.ai_next }).compactMap { entry in
            guard let info = entry?.pointee, let address = info.ai_addr else { return nil }
            switch info.ai_family {
            case AF_INET: return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) } }
            case AF_INET6: return address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) } }
            default: return nil
            }
        }
    }

    /// Loopback, private, shared (100.64/10), link-local, unique-local, multicast and unassigned addresses.
    static func isPrivate(_ address: [UInt8]) -> Bool {
        guard address.count == 16 else {
            switch (address[0], address[1]) {
            case (0, _), (10, _), (127, _), (100, 64...127), (169, 254), (172, 16...31), (192, 168), (224..., _): return true
            default: return false
            }
        }
        // An IPv4 address written as an IPv6 one (::1 and :: land here too) is judged as itself.
        let start = Array(address.prefix(12)), zeros = [UInt8](repeating: 0, count: 10)
        if [zeros + [0, 0], zeros + [0xff, 0xff], [0, 0x64, 0xff, 0x9b] + zeros.prefix(8)].contains(start) { return isPrivate(Array(address.suffix(4))) }
        return address[0] & 0xfe == 0xfc || (address[0] == 0xfe && address[1] >= 0x80) || address[0] == 0xff
    }
}
