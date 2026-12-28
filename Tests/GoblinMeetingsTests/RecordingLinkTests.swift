import Foundation
import Testing
@testable import GoblinMeetings

struct RecordingLinkTests {
    // However a video's link was copied, it's one recording with one page to go back to, and the time it asked for stays.
    @Test(arguments: [
        ("https://www.youtube.com/watch?v=SkVqJ1SGeL0", nil),
        ("https://youtu.be/SkVqJ1SGeL0?si=abc&t=90", 90),
        ("https://m.youtube.com/watch?app=desktop&v=SkVqJ1SGeL0&t=1h2m3s", 3723),
        ("https://music.youtube.com/watch?v=SkVqJ1SGeL0&list=RDAMVMSkVqJ1SGeL0", nil),
        ("https://www.youtube.com/watch?v=SkVqJ1SGeL0&list=PL123&index=4&start=12", 12),
        ("https://youtube.com/shorts/SkVqJ1SGeL0", nil),
        ("https://www.youtube.com/live/SkVqJ1SGeL0?feature=share", nil),
        ("https://www.youtube-nocookie.com/embed/SkVqJ1SGeL0?start=5", 5),
        ("  HTTPS://WWW.YouTube.com/watch?v=SkVqJ1SGeL0#t=2m5s\n", 125),
    ] as [(String, Double?)])
    func everyFormOfAYouTubeLinkIsOneVideo(text: String, start: Double?) throws {
        let link = try RecordingLink(text)
        #expect(link.kind == .page)
        #expect(link.site == "YouTube")
        #expect(link.url.absoluteString == "https://www.youtube.com/watch?v=SkVqJ1SGeL0")
        #expect(link.saved == .init(identity: "youtube:SkVqJ1SGeL0", page: link.url, startAt: start))
        #expect(try RecordingLink(saved: link.saved) == link)
    }

    @Test(arguments: [
        ("https://example.com/talks/Talk%201.mp4", RecordingLink.Kind.media),
        ("https://www.example.com/episode.MP3#t=30", .media),
        ("https://vimeo.com/123456", .page),
        ("https://example.com/live/master.m3u8", .page),
        ("https://example.com/watch.php?id=4", .page),
    ])
    func otherAddressesAreMediaOrAPage(text: String, kind: RecordingLink.Kind) throws {
        #expect(try RecordingLink(text).kind == kind)
    }

    // Refused before anything is asked for, and the ones a person can put right say how.
    @Test(arguments: [
        ("", nil), ("hello there", nil), ("ftp://example.com/a.mp4", nil), ("file:///etc/passwd", nil), ("https://", nil),
        ("--exec=ls", nil), ("https://%6c%6fcalhost/a.mp4", nil),
        ("http://example.com/a.mp4", "secure"),
        ("https://a.example.com/1.mp4 https://a.example.com/2.mp4", "one at a time"),
        ("https://me:secret@example.com/a.mp4", "password"),
        ("https://example.com", "front page"),
        ("https://example.com/slides.pdf", ".pdf"),
        ("https://example.com/film.mkv", ".mkv"),
        ("https://example.com/film.webm", ".webm"),
        ("https://www.youtube.com/playlist?list=PL123", "playlist"),
        ("https://www.youtube.com/watch?list=PL123", "playlist"),
        ("https://www.youtube.com/embed/videoseries?list=PL123", "playlist"),
        ("https://www.youtube.com/embed/live_stream?channel=UC123", "channel"),
        ("https://www.youtube.com/@Blender/videos", "channel"),
        ("https://www.youtube.com/channel/UCSMOQeBJ2RAnuFungnQOxLg", "channel"),
        ("https://www.youtube.com/watch?v=short", "doesn't lead to a video"),
        ("https://localhost/a.mp4", "private network"),
        ("https://printer.local/a.mp4", "private network"),
        ("https://127.1/a.mp4", "private network"),
        ("https://2130706433/a.mp4", "private network"),
        ("https://192.168.1.1/a.mp4", "private network"),
        ("https://[::1]/a.mp4", "private network"),
        ("https://[::ffff:10.0.0.1]/a.mp4", "private network"),
        ("https://[fd00::1]/a.mp4", "private network"),
    ] as [(String, String?)])
    func refusesWhatItCantFetch(text: String, reason: String?) {
        let error = #expect(throws: RecordingError.self) { try RecordingLink(text) }
        guard let reason else { #expect(error == .notALink); return }
        #expect(error?.localizedDescription.contains(reason) == true, "\(error?.localizedDescription ?? "")")
        #expect(error?.localizedDescription.contains("secret") == false)
    }

    // A query can hold a password, so it's never in what gets saved. A file signed twice is one file; anything else
    // in the query might be what picks the media, so it keeps two addresses apart.
    @Test func aQueryStaysInMemory() throws {
        let first = try RecordingLink("https://bucket.s3.amazonaws.com/a/meeting.mp4?X-Amz-Date=1&X-Amz-Signature=secret1&response-content-type=video%2Fmp4")
        let again = try RecordingLink("https://bucket.s3.amazonaws.com/a/meeting.mp4?X-Amz-Date=2&X-Amz-Signature=secret2")
        #expect(first.url.query()?.contains("secret1") == true)
        #expect(first.saved.page.absoluteString == "https://bucket.s3.amazonaws.com/a/meeting.mp4")
        #expect(first.saved.needsFreshLink)
        #expect(try RecordingLink(saved: first.saved) == nil)
        #expect(first.saved.identity == again.saved.identity)

        let five = try RecordingLink("https://example.com/download.mp4?id=5&token=secret"), six = try RecordingLink("https://example.com/download.mp4?id=6&token=secret")
        #expect(five.saved.identity != six.saved.identity)
        #expect(five.saved.identity != (try RecordingLink("https://example.com/download.mp4")).saved.identity)
        #expect(try RecordingLink("https://example.com/download.mp4?part=1&part=2").saved.identity
                != RecordingLink("https://example.com/download.mp4?part=2&part=1").saved.identity)
        for link in [first, again, five, six] {
            #expect(!String(decoding: try JSONEncoder().encode(link.saved), as: UTF8.self).contains("secret"))
        }
    }
}

/// Answers each address with what the test gave it.
private final class SiteStub: URLProtocol, @unchecked Sendable {
    enum Answer {
        case body(Data, type: String, length: Int? = nil)
        case status(Int)
        case redirect(String)
        /// Sends these and then nothing.
        case hangs(Data)
    }
    nonisolated(unsafe) static var answers: [String: Answer] = [:]
    nonisolated(unsafe) static var asked: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.asked.append(request)
        func respond(_ status: Int, _ headers: [String: String]) -> HTTPURLResponse {
            HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        }
        func send(_ data: Data, _ headers: [String: String]) {
            client?.urlProtocol(self, didReceive: respond(200, headers), cacheStoragePolicy: .notAllowed)
            for start in stride(from: 0, to: data.count, by: 1000) { client?.urlProtocol(self, didLoad: data[start..<min(start + 1000, data.count)]) }
        }
        switch Self.answers[request.url!.absoluteString] {
        case .body(let data, let type, let length):
            send(data, ["Content-Type": type].merging(length.map { ["Content-Length": "\($0)"] } ?? [:]) { $1 })
            client?.urlProtocolDidFinishLoading(self)
        case .hangs(let data):
            send(data, ["Content-Type": "video/mp4"])
        case .status(let status):
            client?.urlProtocol(self, didReceive: respond(status, [:]), cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .redirect(let target):
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: target)!), redirectResponse: respond(302, ["Location": target]))
        case nil:
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
        }
    }
}

@Suite(.serialized)
struct RecordingDownloadTests {
    private let page = "https://media.example/talk.mp4?key=secret"
    private let clip = Data([0, 0, 0, 24]) + Data("ftypisom".utf8) + Data(repeating: 7, count: 20_000)

    private func fetch(_ answers: [String: SiteStub.Answer], limits: RecordingDownloader.Limits = .init(), into folder: URL) async throws -> RecordingDownloader.Fetched {
        SiteStub.answers = answers
        SiteStub.asked = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SiteStub.self]
        return try await RecordingDownloader.fetchMedia(RecordingLink(page), into: folder, limits: limits, configuration: configuration,
                                                        lookUp: { $0 == "inside.example" ? [[93, 184, 216, 34], [10, 0, 0, 8]] : [[93, 184, 216, 34]] }, progress: { _ in })
    }

    private func isEmpty(_ folder: URL) throws -> Bool { try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty }

    @Test func aPrivateAddressNeverStartsTheRequest() async throws {
        let root = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SiteStub.self]
        SiteStub.asked = []
        await #expect(throws: RecordingError.self) {
            try await RecordingDownloader.fetchMedia(RecordingLink(page), into: root, configuration: configuration,
                                                      lookUp: { _ in [[10, 0, 0, 1]] }, progress: { _ in })
        }
        #expect(SiteStub.asked.isEmpty)
    }

    @Test func followsARedirectAndKeepsTheMedia() async throws {
        let root = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        // The type is wrong and the length unsaid: the bytes decide.
        let fetched = try await fetch([page: .redirect("https://cdn.example/1"), "https://cdn.example/1": .body(clip, type: "application/octet-stream")], into: root)
        #expect(fetched.file.path == root.appendingPathComponent("media.mp4").path)
        #expect(try Data(contentsOf: fetched.file) == clip)
        #expect(fetched.title == "talk")
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["media.mp4"])
        #expect(SiteStub.asked.allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == nil })
    }

    // Each hop is checked before it's asked, and a name counts as private when any address it has is.
    @Test(arguments: ["http://cdn.example/1", "https://127.0.0.1/admin", "https://router.local/", "https://inside.example/1", "https://[fe80::1]/"])
    func stopsAtAnUnsafeRedirect(target: String) async throws {
        let root = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: RecordingError.self) { try await fetch([page: .redirect(target), target: .body(clip, type: "video/mp4")], into: root) }
        #expect(SiteStub.asked.count == 1)
        #expect(try isEmpty(root))
    }

    @Test func refusesWhatIsntMediaOrIsTooBig() async throws {
        let root = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let html = Data("\n<!DOCTYPE html><html>Sign in</html>".utf8)
        let small = RecordingDownloader.Limits(bytes: 5000)
        let cases: [(SiteStub.Answer, RecordingDownloader.Limits, String)] = [
            (.body(html, type: "video/mp4"), .init(), "web page"),
            (.body(Data(repeating: 1, count: 900), type: "application/octet-stream"), .init(), "isn't a video"),
            (.body(clip, type: "video/mp4", length: clip.count), small, "over the"),
            (.body(clip, type: "video/mp4"), small, "over the"),
            (.body(clip, type: "video/mp4", length: clip.count * 2), .init(), "dropped"),
            (.body(clip, type: "video/mp4"), .init(headroom: .max / 2), "free space"),
            (.hangs(clip), .init(stall: 1), "stopped sending"),
            (.status(403), .init(), "expired"),
            (.status(404), .init(), "nothing at that address"),
            (.status(429), .init(), "too many requests"),
        ]
        for (answer, limits, reason) in cases {
            let error = await #expect(throws: RecordingError.self) { try await fetch([page: answer], limits: limits, into: root) }
            let message = error?.localizedDescription ?? ""
            #expect(message.contains(reason), "\(message)")
            #expect(!message.contains("secret"))
            #expect(try isEmpty(root))
        }
    }

    @Test func cancellingADownloadLeavesNothing() async throws {
        let root = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let task = Task { try await fetch([page: .hangs(clip)], into: root) }
        // The folder is there before any of the media is.
        try await waitUntil {
            try FileManager.default.subpathsOfDirectory(atPath: root.path)
                .contains { $0.hasSuffix("/media.mp4") && RecordingDownloader.bytes(of: root.appendingPathComponent($0)) > 0 }
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try isEmpty(root))
    }

    private func waitUntil(_ condition: () throws -> Bool) async throws {
        for _ in 0..<600 {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("waited too long")
    }

    #if os(macOS)
    /// Fetches a video with a script standing in for yt-dlp. It gets the media folder in `$media` and writes its
    /// arguments to a file beside it.
    private func fetchPage(_ script: String, automatic: Bool = false, length: String = "echo 1800", limits: RecordingDownloader.Limits = .init(), root: URL) async throws -> RecordingDownloader.Fetched {
        let tool = root.appendingPathComponent("yt-dlp"), folder = root.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try """
        #!/bin/bash
        printf '%s\\n' "$@" > '\(root.path)/arguments'
        cat > '\(root.path)/address'
        if [[ " $* " == *" --simulate "* ]]; then echo > '\(root.path)/asked'; \(length); exit 0; fi
        while [ $# -gt 1 ]; do [ "$1" = --paths ] && media=$2; shift; done
        \(script)
        """.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let link = try automatic ? RecordingLink(automatic: "https://www.youtube.com/watch?v=SkVqJ1SGeL0") : RecordingLink("https://youtu.be/SkVqJ1SGeL0?list=PL1")
        return try await RecordingDownloader.fetchPage(link, into: folder, tool: tool, path: "/usr/bin:/bin",
                                                       joins: true, limits: limits, progress: { _ in })
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [RecordingProgress] = []
        func add(_ progress: RecordingProgress) { lock.withLock { all.append(progress) } }
        var values: [RecordingProgress] { lock.withLock { all } }
    }

    // Picture and sound come one after the other, and count as one download.
    @Test func progressRunsOnceOverEveryPart() {
        let seen = Seen(), run = PageRun(site: "YouTube", joins: true, limits: .init(), progress: seen.add)
        for text in ["goblin-size 400\n", #"goblin-progress {"status": "downloading", "downloaded_bytes": 150, "total_bytes": 300}"# + "\n",
                     #"goblin-progress {"status": "finished", "downloaded_bytes": 300, "total_bytes": 300}"# + "\ngoblin-progress {\"status\": \"downl",
                     #"oading", "downloaded_bytes": 50, "total_bytes": 100}"# + "\n", "goblin-joining [\"137\", \"140\"]\n"] {
            run.hear(Data(text.utf8))
        }
        #expect(seen.values.map(\.fraction) == [0.375, 0.75, 0.875, nil])
        #expect(seen.values.last?.detail != nil)
    }

    @Test func automaticVideoLimitsEveryDownloadChoice() async throws {
        let root = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fetched = try await fetchPage(#"""
        echo video > "$media/media.mp4"
        echo "goblin-file \"$media/media.mp4\""
        """#, automatic: true, root: root)
        #expect(fetched.maximumShortSide == 720)
        for (seconds, limit) in [(20.933, 720), (1800, 720), (1800.001, 480), (0, 480), (nil, 480)] as [(Double?, Int)] {
            #expect(RecordingDownloader.automaticShortSide(seconds) == limit)
            for joins in [true, false] {
                let args = RecordingDownloader.pageArguments(into: root, joins: joins, cap: limit)
                #expect(args.contains("res:\(limit)") && args.contains("--no-cookies") && args.contains("--no-playlist"))
                let format = args[try #require(args.firstIndex(of: "--format")) + 1]
                let video = format.split(separator: "/").filter { !$0.hasPrefix("ba[") }
                #expect(video.contains { $0.contains("[width<=\(limit)][aspect_ratio<1]") })
                // An upright video can come without its height.
                #expect(video.contains { $0.contains("[width<=\(limit)]") && !$0.contains("aspect_ratio") })
                #expect(video.allSatisfy { $0.contains("[width<=\(limit)]") || $0.contains("[height<=\(limit)]") })
            }
        }
    }

    @Test func anAutomaticVideoOfUnknownLengthIsKeptSmallAndCanStillBeStopped() async throws {
        let root = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let video = #"""
        echo video > "$media/media.mp4"
        echo "goblin-file \"$media/media.mp4\""
        """#
        for length in ["echo null", "exit 1", "sleep 30"] {
            let limits = RecordingDownloader.Limits(stall: length == "sleep 30" ? 1 : 120)
            #expect(try await fetchPage(video, automatic: true, length: length, limits: limits, root: root).maximumShortSide == 480, "\(length)")
        }
        let asked = root.appendingPathComponent("asked"), address = root.appendingPathComponent("arguments")
        try FileManager.default.removeItem(at: asked)
        let stopped = Task { try await fetchPage(video, automatic: true, length: "sleep 30", root: root) }
        defer { stopped.cancel() }
        try await waitUntil { FileManager.default.fileExists(atPath: asked.path) }
        stopped.cancel()
        await #expect(throws: CancellationError.self) { try await stopped.value }
        // It never went on to fetch.
        #expect(try String(contentsOf: address, encoding: .utf8).contains("--simulate"))
    }

    @Test func readsWhatTheToolSaysAboutAVideo() async throws {
        let root = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fetched = try await fetchPage(#"""
        echo 'goblin-about {"title": "Caf\u00e9 talk", "channel": "Ann", "uploader": "ann", "live_status": "not_live", "chapters": [{"start_time": 0.0, "title": "Hello", "end_time": 9.5}, {"start_time": 9.5, "title": "More"}]}'
        echo picture > "$media/media.f137.mp4"
        echo video > "$media/media.mp4"
        echo "goblin-file \"$media/media.mp4\""
        """#, root: root)
        #expect(fetched.title == "Café talk")
        #expect(fetched.channel == "Ann")
        #expect(fetched.chapters == [.init(title: "Hello", start: 0), .init(title: "More", start: 9.5)])
        #expect(try String(contentsOf: fetched.file, encoding: .utf8) == "video\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("work").path) == ["media.mp4"])

        let arguments = try String(contentsOf: root.appendingPathComponent("arguments"), encoding: .utf8).split(separator: "\n").map(String.init)
        // In on stdin, never where another process could read it.
        #expect(try String(contentsOf: root.appendingPathComponent("address"), encoding: .utf8) == "https://www.youtube.com/watch?v=SkVqJ1SGeL0\n")
        #expect(arguments.suffix(2) == ["--batch-file", "-"] && !arguments.contains { $0.contains("SkVqJ1SGeL0") })
        #expect(arguments.contains("default,-generic"))
        // 720p, or the size nearest to it when a site has none.
        #expect(arguments.firstIndex(of: "--format-sort").map { arguments[$0 + 1] } == "res~720")
        #expect(Set(["--ignore-config", "--no-plugin-dirs", "--no-remote-components", "--no-playlist", "--no-exec"]).isSubset(of: arguments))
    }

    @Test func saysWhyAVideoCouldntBeFetched() async throws {
        let root = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        func error(_ line: String) -> String { "echo 'WARNING: something' >&2; echo \"ERROR: [youtube] SkVqJ1SGeL0: \(line) https://x.example/?key=secret\" >&2; exit 1" }
        let cases = [
            (error("Private video. Sign in if you've been granted access to this video"), "is private"),
            (error("Video unavailable. This video has been removed by the uploader"), "isn't there any more"),
            (error("Sign in to confirm your age. This video may be inappropriate for some users."), "age-restricted"),
            (error("Join this channel to get access to members-only content like this video"), "members only"),
            (error("The uploader has not made this video available in your country"), "in your country"),
            (error("This live event will begin in 2 hours."), "live stream"),
            (error("Sign in to confirm you’re not a bot. Use --cookies"), "Sign in to confirm you’re not a bot"),
            (error("Sign in to confirm you're not a bot. Use --cookies-from-browser"), "Sign in to confirm you're not a bot"),
            (error("Verify that you're not a bot"), "human verification"),
            (error("YouTube is requiring a captcha challenge before playback"), "CAPTCHA"),
            (error("Unable to download webpage: HTTP Error 429: Too Many Requests"), "HTTP Error 429"),
            (error("This content isn't available, try again later. The current session has been rate-limited by YouTube for up to an hour."), "too many requests"),
            (error("Unsupported URL:"), "couldn't find a video"),
            (error("No suitable extractor (Generic) found for URL"), "couldn't find a video"),
            (error("Unable to download webpage: [Errno 8] nodename nor servname provided"), "online"),
            (error("unable to download video data: HTTP Error 403: Forbidden"), "brew upgrade yt-dlp"),
            (error("Something nobody has seen before"), "brew upgrade yt-dlp"),
            ("echo 'yt-dlp: error: no such option: --no-remote-components' >&2; exit 2", "too old"),
            (#"echo 'goblin-about {"title": "Radio", "live_status": "is_live"}'"#, "live stream"),
            ("echo 'goblin-list 2'", "more than one video"),
            ("echo 'goblin-size 20000000000'; sleep 60", "over the"),
            (#"head -c 9000 /dev/zero > "$media/media.mp4.part"; sleep 60"#, "over the"),
            ("sleep 60", "stopped sending"),
        ]
        for (script, reason) in cases {
            let limits = RecordingDownloader.Limits(bytes: script.contains("/dev/zero") ? 5000 : RecordingDownloader.maximumBytes, stall: script == "sleep 60" ? 1 : 30)
            let error = await #expect(throws: RecordingError.self) { try await fetchPage(script, limits: limits, root: root) }
            let message = error?.localizedDescription ?? ""
            #expect(message.contains(reason), "\(script): \(message)")
            #expect(!message.contains("secret") && !message.contains("http") && !message.contains("--cookies"))
            #expect(try isEmpty(root.appendingPathComponent("work")))
        }
    }

    @Test func completedFileIsCheckedEvenWithoutTheWatcher() throws {
        let root = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(count: 501).write(to: root.appendingPathComponent("media.mp4"))
        let run = PageRun(site: "example.com", joins: false, limits: .init(bytes: 500)) { _ in }
        run.hear(Data("goblin-file \"media.mp4\"\n".utf8))
        #expect(throws: RecordingError.tooLarge(500)) {
            try run.fetched(.init(status: 0, stdout: Data(), stderr: Data()), in: root)
        }
    }

    // A joining ffmpeg would go on writing after the tool that started it is gone, even one that ignores being asked.
    @Test func cancellingEndsTheToolAndWhatItStarted() async throws {
        let root = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let child = root.appendingPathComponent("child")
        let task = Task {
            try await fetchPage(#"""
            export media
            /bin/bash -c 'trap "" TERM; echo $$ > "$0"; while true; do echo more >> "$media/media.temp.mp4"; sleep 0.1; done' '\#(child.path)' > /dev/null 2>&1 &
            wait
            """#, root: root)
        }
        try await waitUntil { (try? String(contentsOf: child, encoding: .utf8))?.hasSuffix("\n") == true }
        let pid = try #require(Int32(String(contentsOf: child, encoding: .utf8).trimmingCharacters(in: .newlines)))
        #expect(kill(pid, 0) == 0)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(kill(pid, 0) == -1)
        #expect(try isEmpty(root.appendingPathComponent("work")))
    }
    #endif
}

@Test func copiedAddressesKeepPairedEmphasisOutsideTheCode() {
    #expect(RecordingSummaryMarkdown.plain("**https://example.com**.") == "**`https://example.com`**.")
    #expect(RecordingSummaryMarkdown.plain("See*https://example.com/report*.") == "See*`https://example.com/report`*.")
    #expect(RecordingSummaryMarkdown.plain("source_https://example.com/report_") == "source_`https://example.com/report_`")
    #expect(RecordingSummaryMarkdown.plain("_https://example.com/report_") == "_`https://example.com/report`_")
    #expect(RecordingSummaryMarkdown.plain("https://example.com/a_") == "`https://example.com/a_`")
}
