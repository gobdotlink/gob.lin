import Foundation
import Synchronization

/// Video pages, fetched with the yt-dlp the person installed. gob.lin doesn't ship it, update it, or let it fetch
/// code of its own.
extension RecordingDownloader {
    static let pageTool = "yt-dlp"

    #if !os(macOS)
    static func fetchPage(_ link: RecordingLink, into folder: URL, progress: @escaping @Sendable (RecordingProgress) -> Void) async throws -> Fetched {
        throw RecordingError.downloaderMissing
    }
    #else
    static func fetchPage(_ link: RecordingLink, into folder: URL, progress: @escaping @Sendable (RecordingProgress) -> Void) async throws -> Fetched {
        let path = await NotesTools.searchPath()
        guard let tool = NotesTools.locate(pageTool, path: path) else { throw RecordingError.downloaderMissing }
        return try await fetchPage(link, into: folder, tool: tool, path: path, joins: NotesTools.locate("ffmpeg", path: path) != nil, progress: progress)
    }

    /// `joins` is whether ffmpeg is there to put separate picture and sound together.
    static func fetchPage(_ link: RecordingLink, into folder: URL, tool: URL, path: String, joins: Bool, limits: Limits = Limits(),
                          progress: @escaping @Sendable (RecordingProgress) -> Void) async throws -> Fetched {
        // shortcut: only the pasted address is checked. yt-dlp follows a page's own redirects itself; a filtering
        // proxy would be the way to check those.
        if link.site != "YouTube" {
            try await Task.detached { try PublicHost.check(link.url) }.value
        }
        return try await inWorkFolder(folder) { own in
            let media = own.appendingPathComponent("media", isDirectory: true), temporary = own.appendingPathComponent("tmp", isDirectory: true)
            for folder in [media, temporary] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            var environment = NotesTools.environment(path: path, executable: tool)
            // Whatever it unpacks goes with the rest.
            environment["TMPDIR"] = temporary.path
            let run = PageRun(site: link.site, joins: joins, limits: limits, progress: progress)
            progress(RecordingProgress(stage: .download, detail: "Looking up the video"))
            let input = Data((link.url.absoluteString + "\n").utf8)
            let cap: Int?
            if link.saved.automatic == true {
                // A format can't be picked by the video's length, so that's asked first. No answer in time is an unknown length.
                let probe = try? await ToolProcess.run(tool, pageOptions(automatic: true) + [
                    "--simulate", "--no-check-formats", "--print", "pre_process:%(duration)j", "--batch-file", "-"], stdin: input, environment: environment, directory: own, timeout: limits.stall)
                try Task.checkCancellation()
                cap = automaticShortSide(probe.flatMap { $0.status == 0 ? try? JSONDecoder().decode(Double.self, from: $0.stdout) : nil })
            } else { cap = nil }
            let result = try await withThrowingTaskGroup(of: ToolProcess.Result?.self) { group in
                group.addTask { [environment] in
                    try await ToolProcess.run(tool, pageArguments(into: media, joins: joins, cap: cap), stdin: input,
                                              environment: environment, directory: own, timeout: limits.overall + 60, onOutput: run.hear)
                }
                group.addTask {
                    try await run.watch(media)
                    return nil
                }
                // The first to end: the tool, or the watch throwing the reason to stop it.
                defer { group.cancelAll() }
                return try await group.next() ?? nil
            }
            try Task.checkCancellation()
            guard let result else { throw RecordingError.download(PageRun.unexplained) }
            var fetched = try run.fetched(result, in: media)
            fetched.maximumShortSide = cap
            return fetched
        }
    }

    /// Every option is spelled out, so nothing in the person's own set-up changes what happens: no config, plugins,
    /// cache, cookies or commands to run, and no solver code fetched from the internet. The address goes in on stdin:
    /// it can hold a secret, and every process on the Mac can read another's arguments.
    private static func pageOptions(automatic: Bool) -> [String] {
        ["--ignore-config", "--no-plugin-dirs", "--no-remote-components", "--no-cache-dir", "--no-cookies", "--no-cookies-from-browser", "--no-exec",
         // Only sites it knows by name. Its guesswork for any other page would fetch whatever address the page
         // gives, one on the person's own network included.
         "--ies", automatic ? "youtube,twitter" : "default,-generic",
         // A region block is the site's to decide.
         "--xff", "never",
         // One video, not a stream that's still running. A page of several says how many instead.
         "--no-playlist", "--playlist-items", "1:2", "--match-filters", "live_status!=?is_live & live_status!=?post_live & n_entries<?2",
         "--socket-timeout", "30", "--retries", "3", "--fragment-retries", "3", "--abort-on-unavailable-fragments", "--concurrent-fragments", "4"]
    }

    static func pageArguments(into folder: URL, joins: Bool, cap: Int? = nil) -> [String] {
        // What macOS plays without converting: H.264 or HEVC (not tagged "hev1", which it refuses) with AAC, in an
        // MP4 or MOV. "?" lets through a site that doesn't name its codecs. "res~720" is 720p, or else the size nearest
        // to it, where "res:720" would take 240p over 1080p. It's the short side, so it holds for an upright video too.
        let picture = "[ext~='^(mp4|mov|m4v)$'][vcodec~=?'^(avc1|h264|hvc1)']", aac = "[acodec~=?'^(mp4a|aac)']"
        // The last resorts are other sound with the picture, then a picture that never had any.
        let sound = "ba[ext~='^(m4a|mp4|mp3|aac)$']"
        // A stream in pieces needs ffmpeg to become a file macOS opens, and so does sound packed for one: unrepaired,
        // it plays as twice as long. One plain file doesn't.
        let whole = "[protocol~='^https?$'][container!*=?dash]"
        // "res" sorts by the shorter side but can exceed it. Filter portrait first so a smaller
        // portrait that fits the landscape filter can't win over a full-size one. Last, one that only gives its width.
        func bounded(_ selector: String, _ suffix: String) -> String {
            guard let cap else { return selector + suffix }
            return ["[width<=\(cap)][aspect_ratio<1]", "[height<=\(cap)]", "[width<=\(cap)]"].map { selector + $0 + suffix }.joined(separator: "/")
        }
        let combined = bounded("b", picture + aac + (joins ? "" : whole))
        let other = bounded("b", "[ext~='^(m4a|mp3|aac|wav|flac)$']" + (joins ? "" : whole))
        let format = joins ? [bounded("bv*", picture + "+ba" + aac + "[ext~='^(m4a|mp4)$']"), combined, sound, other,
                              bounded("bv*", picture + "+ba"), bounded("bv*", picture)].joined(separator: "/")
            : [combined, sound + whole, other].joined(separator: "/")
        return pageOptions(automatic: cap != nil) + [
                "--format", format, "--format-sort", cap.map { "res:\($0)" } ?? "res~720", "--merge-output-format", "mp4",
                "--paths", folder.path, "--output", "media.%(ext)s",
                "--color", "never", "--newline", "--progress", "--progress-delta", "0.5",
                "--print", "pre_process:\(PageRun.Line.about.rawValue)%(.{title,channel,uploader,chapters,live_status})j",
                "--print", "before_dl:\(PageRun.Line.size.rawValue)%(filesize,filesize_approx|0)j",
                "--progress-template", "download:\(PageRun.Line.progress.rawValue)%(progress.{status,downloaded_bytes,total_bytes,total_bytes_estimate})j",
                "--print", "post_process:\(PageRun.Line.joining.rawValue)%(requested_formats.:.format_id)j",
                "--print", "after_move:\(PageRun.Line.file.rawValue)%(filepath)j",
                "--print", "playlist:\(PageRun.Line.list.rawValue)%(playlist_count|-1)j",
                "--batch-file", "-"]
    }
    #endif
}

#if os(macOS)
/// One run of yt-dlp: reads the lines it prints, stops it at the limits, and says in a sentence why it failed.
final class PageRun: Sendable {
    /// How each line gob.lin asked for starts; the rest of it is JSON.
    enum Line: String, CaseIterable {
        case about = "goblin-about ", size = "goblin-size ", progress = "goblin-progress ", joining = "goblin-joining ", file = "goblin-file ", list = "goblin-list "
    }

    private struct About: Decodable {
        struct Chapter: Decodable { var title: String?; var start_time: Double? }
        var title: String?, channel: String?, uploader: String?, chapters: [Chapter]?, live_status: String?
    }
    private struct Transfer: Decodable { var status: String?, downloaded_bytes: Double?, total_bytes: Double?, total_bytes_estimate: Double? }

    private struct State {
        var about: About?
        /// Of every part together, when the site says; 0 otherwise.
        var size: Double = 0
        /// The parts already here.
        var finished: Double = 0
        var isJoining = false
        var file: String?
        /// How many videos the page had, when it was a list of them; negative when it doesn't say.
        var listed = 0
        var heardAt = ContinuousClock.now
        /// Something it said that means stopping it.
        var refusal: RecordingError?
    }

    static let unexplained = "yt-dlp couldn't fetch that. If the video plays in your browser, yt-dlp may be out of date. Update it with brew upgrade yt-dlp, then try again."
    private static let live = "That's a live stream. Paste the link again once it's over and the recording is up."

    private let site: String
    private let joins: Bool
    private let limits: RecordingDownloader.Limits
    private let progress: @Sendable (RecordingProgress) -> Void
    private let pending = LockedData()
    private let state = Mutex(State())

    init(site: String, joins: Bool, limits: RecordingDownloader.Limits, progress: @escaping @Sendable (RecordingProgress) -> Void) {
        self.site = site
        self.joins = joins
        self.limits = limits
        self.progress = progress
    }

    @Sendable func hear(_ chunk: Data) {
        let lines = pending.appendLines(chunk)
        let report: RecordingProgress? = state.withLock { state in
            state.heardAt = .now
            return lines.reduce(nil) { read($1, &state) ?? $0 }
        }
        if let report { progress(report) }
    }

    private func read(_ line: Data, _ state: inout State) -> RecordingProgress? {
        guard let kind = Line.allCases.first(where: { line.starts(with: $0.rawValue.utf8) }) else { return nil }
        let json = line.dropFirst(kind.rawValue.utf8.count)
        func value<T: Decodable>(_ type: T.Type) -> T? { try? JSONDecoder().decode(type, from: json) }
        switch kind {
        case .about:
            state.about = value(About.self)
        case .size:
            state.size = value(Double.self) ?? 0
            if state.size > Double(limits.bytes) { state.refusal = .tooLarge(limits.bytes) }
        case .progress:
            guard let transfer = value(Transfer.self) else { return nil }
            let here = transfer.downloaded_bytes ?? 0
            // Without a size for all of it, only the first part's own length can be told.
            let total = state.size > 0 ? state.size : state.finished == 0 ? transfer.total_bytes ?? transfer.total_bytes_estimate ?? 0 : 0
            let fraction = total > 0 ? min(1, (state.finished + here) / total) : nil
            if transfer.status == "finished" { state.finished += here }
            return RecordingProgress(stage: .download, fraction: fraction)
        case .joining:
            // Null for a video that came as one file.
            guard value([String].self)?.count ?? 0 > 1 else { return nil }
            state.isJoining = true
            return RecordingProgress(stage: .download, detail: "Putting the picture and sound together")
        case .file:
            state.file = value(String.self)
        case .list:
            state.listed = value(Int.self) ?? 0
        }
        return nil
    }

    /// Never returns by itself: throws when the run has to stop.
    func watch(_ folder: URL) async throws {
        let started = ContinuousClock.now
        var size: Int64 = 0, changed = started
        while true {
            try await Task.sleep(for: .milliseconds(500))
            let (refusal, heard, isJoining) = state.withLock { ($0.refusal, $0.heardAt, $0.isJoining) }
            if let refusal { throw refusal }
            let now = Self.bytes(in: folder)
            if now != size { (size, changed) = (now, .now) }
            // Joining writes the whole video a second time, beside its parts.
            guard isJoining || size <= limits.bytes else { throw RecordingError.tooLarge(limits.bytes) }
            try RecordingDownloader.checkSpace(for: 0, at: folder, limits)
            guard max(heard, changed).duration(to: .now) < .seconds(limits.stall), started.duration(to: .now) < .seconds(limits.overall) else {
                throw RecordingError.download("\(site) stopped sending, so I gave up. Nothing was kept. Try again.", code: .networkError)
            }
        }
    }

    private static func bytes(in folder: URL) -> Int64 {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        return (files?.allObjects as? [URL] ?? []).reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
    }

    /// What came of it, or why nothing did.
    func fetched(_ result: ToolProcess.Result, in folder: URL) throws -> RecordingDownloader.Fetched {
        let state = state.withLock { $0 }
        if let refusal = state.refusal { throw refusal }
        guard result.status == 0 else { throw Self.reason(String(decoding: result.stderr, as: UTF8.self), site: site, joins: joins) }
        guard let name = state.file.map({ URL(fileURLWithPath: $0).lastPathComponent }) else {
            // It skipped what it was told to skip, which isn't an error to it.
            if ["is_live", "post_live"].contains(state.about?.live_status) { throw RecordingError.unsupportedLink(Self.live, code: .liveStream) }
            if state.listed != 0 { throw RecordingError.unsupportedLink("There's more than one video at that address. Paste the link of just one.", code: .unsupportedMedia) }
            throw RecordingError.download("I couldn't find a video on that page.", code: .unsupportedMedia)
        }
        let file = folder.appendingPathComponent(name)
        let size = RecordingDownloader.bytes(of: file)
        guard size > 0 else { throw RecordingError.download(Self.unexplained, code: .downloadFailed) }
        // The watch only looks now and then, and not at all while joining.
        guard size <= limits.bytes else { throw RecordingError.tooLarge(limits.bytes) }
        let chapters = state.about?.chapters?.compactMap { chapter in chapter.start_time.map { RecordingChapter(title: chapter.title ?? "", start: $0) } }
        return RecordingDownloader.Fetched(file: file, title: state.about?.title, channel: state.about?.channel ?? state.about?.uploader, chapters: chapters)
    }

    /// Errors are saved and logged. Only quote known phrases, since the rest of the line can hold a private link.
    static func reason(_ stderr: String, site: String, joins: Bool) -> RecordingError {
        let lines = stderr.split(whereSeparator: \.isNewline)
        let errors = lines.filter { $0.contains("ERROR:") || $0.contains("error:") }.joined(separator: "\n")
        let text = errors.lowercased()
        func says(_ words: String...) -> Bool { words.contains { text.contains($0) } }
        let outdated = "yt-dlp is out of date, so \(site) turned it away. Update it with brew upgrade yt-dlp, then try again."

        if says("no such option", "ambiguous option") { return .download("Your yt-dlp is too old for me to use. Update it with brew upgrade yt-dlp, then try again.", code: .toolUnavailable) }
        if says("no space left") { return .noSpace }
        if says("this live event", "premieres in", "live stream recording", "will begin in", "not currently live") { return .unsupportedLink(live, code: .liveStream) }
        if says("members-only", "members only", "channel's members", "join this channel") { return .download("That video is for the channel's members only, so I can't fetch it.", code: .authRequired) }
        if says("confirm your age", "age-restricted", "age restricted", "inappropriate for some") {
            return .download("That video is age-restricted. \(site) only shows it to someone signed in, and I don't use your sign-in.", code: .authRequired)
        }
        if let prompt = errors.firstMatch(of: /Sign in to confirm you['’]re not a bot/) {
            return .download("\(site) says “\(prompt.output).” I don't use your browser sign-in. Try again later or import the file.", code: .rateLimited)
        }
        if says("captcha challenge", "not a bot") {
            let check = says("captcha") ? "a CAPTCHA" : "human verification"
            return .download("\(site) requires \(check) that I can't complete. Try again later or import the file.", code: .rateLimited)
        }
        if says("http error 429") {
            return .download("\(site) returned HTTP Error 429 (Too Many Requests). Try again later.", code: .rateLimited)
        }
        if says("rate-limit", "rate limit", "too many requests") {
            return .download("\(site) received too many requests. Try again later.", code: .rateLimited)
        }
        if says("in your country", "from your location", "geo restrict", "geo-restrict", "in your region") { return .download("That video isn't available in your country.", code: .geoRestricted) }
        if says("drm protected", "drm-protected") { return .download("That video is copy-protected, so I can't fetch it.", code: .protectedMedia) }
        if says("requires payment", "purchase", "to rent") { return .download("That video has to be paid for, so I can't fetch it.", code: .authRequired) }
        if says("private video", "video is private", "is private") { return .download("That video is private, so I can't fetch it.", code: .privateMedia) }
        if says("login required", "log in", "logged in", "logged-in", "sign in", "registered users", "--cookies", "authentication") {
            return .download("\(site) only shows that to someone signed in, and I don't use your sign-in.", code: .authRequired)
        }
        if says("removed", "terminated", "no longer available", "video unavailable", "isn't available", "is not available anymore", "does not exist",
                "http error 404", "http error 410", "deleted") {
            return .download("That video isn't there any more. It was removed, or the link is wrong.", code: .mediaUnavailable)
        }
        if says("unsupported url", "no suitable extractor", "no video could be found", "no video in this", "there's no video") {
            return .unsupportedLink("I couldn't find a video on that page. yt-dlp doesn't know the site, or the page has none.", code: .unsupportedMedia)
        }
        if says("nodename nor servname", "failed to resolve", "name resolution", "network is unreachable", "network is down", "no route to host") {
            return .download("I can't reach \(site). Check that this Mac is online, then try again.", code: .networkError)
        }
        if says("timed out", "connection reset", "connection refused", "connection aborted", "remote end closed", "incompleteread", "bytes read", "http error 5") {
            return .download("The connection to \(site) kept dropping. Nothing was kept. Try again.", code: .networkError)
        }
        if !joins, says("requested format is not available") {
            return .download("That video's picture and sound come apart, and I need ffmpeg to join them. Install it with brew install ffmpeg, then try again.", code: .toolUnavailable)
        }
        // YouTube changes often, and these are how an old yt-dlp finds out. Without Deno it can't work the page out either.
        if site == "YouTube", says("requested format is not available", "http error 403", "no video formats", "unable to extract", "failed to extract", "signature") {
            guard !stderr.contains("No supported JavaScript runtime") else {
                return .download("yt-dlp needs Deno to fetch from YouTube. Install it with brew install deno, then try again.", code: .toolUnavailable)
            }
            return .download(outdated, code: .toolUnavailable)
        }
        if says("http error 401", "http error 403") {
            return .download("\(site) only shows that to someone signed in, and I don't use your sign-in.", code: .authRequired)
        }
        if says("requested format is not available", "no video formats") { return .download("That video only comes in a format macOS doesn't play.", code: .unsupportedMedia) }
        return .download(unexplained, code: .downloadFailed)
    }
}
#endif
