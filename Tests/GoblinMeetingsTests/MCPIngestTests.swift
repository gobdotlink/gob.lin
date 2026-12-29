import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import GoblinMeetings

/// The MCP server's import tools against the app's side of them, over the real port, store and queue. The library and its
/// files are synthetic, and the worker only marks stages done: nothing is fetched, read or transcribed.
@MainActor
private final class Bench {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ingest-" + UUID().uuidString, isDirectory: true).resolvingSymlinksInPath()
    let store: RecordingStore
    let queue: RecordingQueue
    let on = Mutex((recordings: true, imports: true))
    /// What the worker was given to fetch.
    let fetched = Mutex<[String]>([])
    var brought: [MCPImportDesk.Source] = []
    var approved: [Bool] = []
    private(set) var desk: MCPImportDesk!
    /// Holds what's being added, as another add before it would.
    var held: [@MainActor () async -> Void]?

    init(open: Bool = true) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = RecordingStore(root: folder.appendingPathComponent("Recordings", isDirectory: true))
        self.store = store
        let holder = Holder()
        queue = RecordingQueue(store: store) { id, link, _ in
            if let link { holder.bench?.fetched.withLock { $0.append(link.url.absoluteString) } }
            try await store.update(id) { recording in
                recording.download = RecordingWork(.done)
                recording.transcript = RecordingWork(.failed, message: "SENTINEL https://example.com/SENTINEL.mp4 in /Users/SENTINEL")
                recording.pictures = RecordingWork(.skipped, message: "SENTINEL")
            }
        }
        holder.bench = self
        desk = MCPImportDesk(automaticKey: folder.appendingPathComponent("key"), allowed: { [unowned self] in on.withLock { $0.recordings && $0.imports } },
                             // The work reaches back here, so it keeps the bench until it's through: a test can end before it.
                             enqueue: { [unowned self] work in
                                 if held != nil { held?.append(work) } else { Task { [self] in await work(); withExtendedLifetime(self) {} } }
                             }) { [unowned self] source, id, approved in
            brought.append(source)
            let made: RecordingSource, link: RecordingLink?
            switch source {
            case .file(let file): (made, link) = (RecordingSource(name: file.lastPathComponent, file: try RecordingStore.reference(file)), nil)
            case .link(let given): (made, link) = (RecordingSource(name: given.site, link: given.saved), given)
            }
            if let here = await self.store.existing(made) {
                if link != nil, here.fetchesAgain(askedByPerson: approved) {
                    try await self.store.update(here.id) { $0.wait(for: [.download], link: link) }
                    queue.add(here.id, link: link)
                }
                return (here.id, false)
            }
            try await self.store.add(Recording(id: id, title: made.name, source: made))
            queue.add(id, link: link)
            return (id, true)
        }
        desk.onApproved = { [unowned self] in if case .success = $0 { approved.append(true) } else { approved.append(false) } }
        if open { desk.open(root: store.root) }
    }

    private final class Holder: @unchecked Sendable { weak var bench: Bench? }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func file(_ name: String) throws -> URL {
        let file = folder.appendingPathComponent(name)
        try Data(name.utf8).write(to: file)
        return file
    }

    func call(_ name: String, _ args: JSONValue) async throws -> String {
        let on = on.withLock { $0 }
        let context = MCPLibraryContext(recordings: store, search: LibrarySearch(meetings: MeetingStore(root: folder.appendingPathComponent("Meetings")), recordings: store),
                                        meetingsEnabled: { false }, recordingsEnabled: { on.recordings }, importsEnabled: { on.imports })
        return try await MCPIngest.call(name, args, context: context).compactMap { $0["text"]?.string }.joined()
    }

    func status(_ id: UUID) async throws -> String { try await call("get_import_status", ["recording_id": .string(id.uuidString)]) }

    func until(_ location: SourceLocation = #_sourceLocation, _ condition: () async throws -> Bool) async throws {
        for _ in 0..<400 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(try await condition(), sourceLocation: location)
    }

    func fails(_ name: String, _ args: JSONValue) async -> String? {
        do { _ = try await call(name, args); return nil } catch { return (error as? any LocalizedError)?.errorDescription }
    }
}

private func id(in answer: String) throws -> UUID {
    try #require(answer.split(separator: "\n").first { $0.hasPrefix("recording_id: ") }.flatMap { UUID(uuidString: String($0.dropFirst(14))) })
}

@MainActor @Test func mcpImportOfAFileWaitsForAYesAndTellsNothingBefore() async throws {
    let bench = try Bench()
    let file = try bench.file("talk.mp4"), missing = bench.folder.appendingPathComponent("gone.mp4")
    let asked = try await bench.call("import_recording", ["path": .string(file.path)])
    let there = try id(in: asked)
    // One that isn't there reads the same, but for its ID.
    let absent = try await bench.call("import_recording", ["path": .string(missing.path)]), gone = try id(in: absent)
    #expect(asked.contains("status: waiting for approval"))
    #expect(asked.replacingOccurrences(of: there.uuidString, with: "") == absent.replacingOccurrences(of: gone.uuidString, with: ""))
    #expect(try id(in: try await bench.call("import_recording", ["path": .string(file.path)])) == there)
    try await bench.until { bench.desk.asked.count == 2 }
    #expect(bench.brought.isEmpty)

    bench.desk.approve(there)
    try await bench.until { try await bench.status(there).contains("status: stopped") }
    let status = try await bench.status(there)
    #expect(try id(in: status) == there)
    #expect(status.contains("download: done\ntranscript: failed. The person") && status.contains("pictures: skipped, it has no picture\nsummary: not asked for"))
    bench.desk.approve(gone)
    try await bench.until { try await bench.status(gone).contains("status: refused\n\(MCPImportDesk.unusable)") }
    #expect(bench.approved == [true, false])

    // Here already: the answer has the one there is.
    let again = try id(in: try await bench.call("import_recording", ["path": .string(file.path)]))
    #expect(again != there)
    try await bench.until { !bench.desk.asked.isEmpty }
    bench.desk.approve(again)
    try await bench.until { try id(in: try await bench.status(again)) == there }
    #expect(await bench.store.list().count == 1)

    let no = try id(in: try await bench.call("import_recording", ["path": .string(try bench.file("no.mp4").path)]))
    try await bench.until { !bench.desk.asked.isEmpty }
    bench.desk.decline(no)
    #expect(try await bench.status(no).contains("status: declined"))
}

@MainActor @Test func mcpImportShowsWhereALinkedFileReallyIs() async throws {
    let bench = try Bench()
    let secret = try bench.file("private.mov"), other = try bench.file("other.mov"), alias = bench.folder.appendingPathComponent("holiday.mp4")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: secret)
    let asked = try id(in: try await bench.call("import_recording", ["path": .string(alias.path)]))
    try await bench.until { !bench.desk.asked.isEmpty }
    #expect(bench.desk.asked.first?.place == secret.path)
    // What was shown leads elsewhere by the time of the yes.
    try FileManager.default.removeItem(at: secret)
    try FileManager.default.createSymbolicLink(at: secret, withDestinationURL: other)
    bench.desk.approve(asked)
    try await bench.until { try await bench.status(asked).contains("status: refused") }
    #expect(bench.brought.isEmpty)
    #expect(try await !bench.status(asked).contains("private"))

    // A name that would read as something else on the page is shown with those marks replaced, and the AI app isn't told.
    let odd = try bench.file("a\u{202E}4pm.b\nAdd.mov"), plain = bench.folder.appendingPathComponent("plain.mp4")
    try FileManager.default.createSymbolicLink(at: plain, withDestinationURL: odd)
    let answer = try await bench.call("import_recording", ["path": .string(plain.path)])
    #expect(answer.contains("status: waiting for approval"))
    try await bench.until { !bench.desk.asked.isEmpty }
    #expect(bench.desk.asked.first?.place == bench.folder.path + "/a\u{FFFD}4pm.b\u{FFFD}Add.mov")
    bench.desk.approve(try id(in: answer))
    try await bench.until { bench.brought == [.file(odd)] }
}

/// Whatever is saved with a recording: only fixed words and its ID reach an AI app, with the app open or not.
@MainActor @Test(arguments: [true, false]) func mcpImportStatusRepeatsNothingSaved(open: Bool) async throws {
    let bench = try Bench(open: open)
    var recording = Recording(title: "SENTINEL", source: RecordingSource(name: "SENTINEL.example.com", link: try RecordingLink("https://SENTINEL.example.com/SENTINEL.mp4?key=SENTINEL").saved))
    for status in [RecordingWork.Status.none, .waiting, .running, .done, .skipped, .failed, .cancelled] {
        for stage in RecordingStage.allCases { recording[stage] = RecordingWork(status, message: "SENTINEL: /Users/SENTINEL/a.mp4, https://example.com/SENTINEL") }
        try await bench.store.add(recording)
        let answer = try await bench.status(recording.id)
        #expect(RecordingStage.allCases.allSatisfy { answer.contains("\n\($0.rawValue): ") })
        #expect(!answer.lowercased().contains("sentinel") && !answer.contains("://") && !answer.contains("/Users"), "\(status): \(answer)")
    }
}

@MainActor @Test func mcpImportFetchesOnlyYouTubeWithoutAYes() async throws {
    let bench = try Bench()
    let video = try await bench.call("import_recording", ["url": "https://youtu.be/dQw4w9WgXcQ?si=words-from-a-transcript&t=5"])
    #expect(video.contains("download: ") && !video.contains("approval"))
    try await bench.until { bench.queue.isEmpty }
    #expect(bench.fetched.withLock { $0 } == ["https://www.youtube.com/watch?v=dQw4w9WgXcQ"])

    // A lookalike asks, and so does everything else.
    for (index, url) in ["https://youtube.com.example.com/watch?v=dQw4w9WgXcQ", "https://example.com/clip.mp4?note=words-from-a-transcript"].enumerated() {
        #expect(try await bench.call("import_recording", ["url": .string(url)]).contains("status: waiting for approval"))
        #expect(bench.desk.asked.count == index + 1)
    }
    #expect(bench.desk.asked.last?.place == "https://example.com/clip.mp4" && bench.desk.asked.last?.hidesQuery == true)
    #expect(bench.fetched.withLock { $0.count } == 1)
}

/// The standing yes to YouTube isn't one to undo a stop. What failed is fetched again, and so is anything a person says yes to.
@MainActor @Test func mcpImportLeavesWhatWasStoppedUntilAPersonAsks() async throws {
    let bench = try Bench(), video = "https://youtu.be/dQw4w9WgXcQ", clip = "https://example.com/clip.mp4"
    func fetches(of url: String) -> Int { bench.fetched.withLock { $0.count { $0.hasSuffix(url.suffix(11)) } } }
    func leave(_ id: UUID, _ status: RecordingWork.Status) async throws {
        try await bench.until { bench.queue.isEmpty }
        // A failed fetch leaves what comes after it cancelled as well.
        try await bench.store.update(id) { ($0.download, $0.transcript, $0.pictures) = (RecordingWork(status), RecordingWork(.cancelled), RecordingWork(.cancelled)) }
    }

    _ = try await bench.call("import_recording", ["url": .string(video)])
    let made = try #require(await bench.store.list().first?.id)
    try await leave(made, .cancelled)
    let answer = try await bench.call("import_recording", ["url": .string(video)])
    #expect(answer.contains("status: stopped\ndownload: stopped. The person can choose Try Again"))
    #expect(bench.queue.isEmpty && fetches(of: video) == 1)
    try await leave(made, .failed)
    _ = try await bench.call("import_recording", ["url": .string(video)])
    try await bench.until { bench.queue.isEmpty && fetches(of: video) == 2 }

    for round in 1...2 {
        let asked = try id(in: try await bench.call("import_recording", ["url": .string(clip)]))
        #expect(fetches(of: clip) == round - 1)
        bench.desk.approve(asked)
        try await bench.until { bench.queue.isEmpty && fetches(of: clip) == round }
        try await leave(#require(await bench.store.list().first { $0.id != made }?.id), .cancelled)
    }
    #expect(await bench.store.list().count == 2)
}

@MainActor @Test func mcpImportRefusesWhatItCannotUse() async throws {
    let bench = try Bench()
    for url in ["file:///etc/hosts", "http://example.com/a.mp4", "ftp://example.com/a.mp4", "javascript:alert(1)", "data:audio/wav;base64,AA", "smb://nas/a.mp4",
                "https://localhost/a.mp4", "https://127.1/a.mp4", "https://[::1]/a.mp4", "https://me:pw@example.com/a.mp4", "/etc/hosts",
                "https://www.youtube.com/playlist?list=PL123", "https://example.com/" + String(repeating: "a", count: 2000) + ".mp4"] {
        #expect(await bench.fails("import_recording", ["url": .string(url)]) != nil, "\(url)")
    }
    for path in ["talk.mp4", "~/talk.mp4", "file:///tmp/talk.mp4", "https://example.com/a.mp4", "/tmp/a\nb.mp4", "/tmp/\u{202E}4pm.a", "/" + String(repeating: "a", count: 2000)] {
        #expect(await bench.fails("import_recording", ["path": .string(path)]) != nil, "\(path)")
    }
    #expect(await bench.fails("import_recording", [:]) != nil)
    #expect(await bench.fails("import_recording", ["path": "/tmp/a.mp4", "url": "https://example.com/a.mp4"]) != nil)
    for id in ["", "7", "../../Meetings", UUID().uuidString] { #expect(await bench.fails("get_import_status", ["recording_id": .string(id)]) != nil, "\(id)") }
    #expect(bench.desk.asked.isEmpty && bench.brought.isEmpty)
    for index in 0..<MCPImportDesk.limit { _ = try await bench.call("import_recording", ["path": .string("/tmp/\(index).mp4")]) }
    #expect(await bench.fails("import_recording", ["path": "/tmp/more.mp4"])?.contains("already waiting") == true)
}

@MainActor @Test func mcpImportStopsWhenItIsTurnedOff() async throws {
    let bench = try Bench()
    let waiting = try id(in: try await bench.call("import_recording", ["path": .string(try bench.file("talk.mp4").path)]))
    try await bench.until { !bench.desk.asked.isEmpty }
    // Already on its way behind another add.
    bench.held = []
    let queued = try await bench.call("import_recording", ["url": "https://youtu.be/dQw4w9WgXcQ"])
    #expect(queued.contains("status: adding"))

    bench.on.withLock { $0.imports = false }
    #expect(await bench.fails("import_recording", ["url": "https://youtu.be/dQw4w9WgXcQ"]) == MCPImportDesk.off)
    #expect(await bench.fails("get_import_status", ["recording_id": .string(waiting.uuidString)]) == MCPImportDesk.off)
    bench.desk.approve(waiting)
    for work in bench.held ?? [] { await work() }
    #expect(bench.desk.asked.isEmpty && bench.brought.isEmpty)
    // The app's own answer, whatever the server was told, and on again brings nothing back.
    #expect(bench.desk.answer(.file("/tmp/a.mp4")).state == .refused(MCPImportDesk.off))
    bench.on.withLock { $0 = (true, true) }
    #expect(bench.desk.answer(.status(waiting)).state == .refused(MCPImportDesk.off))
    // Adding needs reading too.
    bench.on.withLock { $0.recordings = false }
    #expect(await bench.fails("import_recording", ["url": "https://youtu.be/dQw4w9WgXcQ"]) == MCPImportDesk.off)
    #expect(await bench.store.list().isEmpty)
}

@MainActor @Test func mcpImportNeedsTheAppAndItsOwnLibrary() async throws {
    let open = try Bench(), closed = try Bench(open: false)
    #expect(await closed.fails("import_recording", ["path": "/tmp/a.mp4"])?.contains("isn't open") == true)
    #expect(open.desk.asked.isEmpty)
    // What's saved is still told without the app.
    var recording = Recording(title: "Talk", source: RecordingSource(name: "talk.mp4"))
    // Then a summary that a quit cut short.
    for summary in [RecordingWork.Status.none, .running] {
        recording.summary = RecordingWork(summary)
        try await closed.store.add(recording)
        let status = try await closed.status(recording.id)
        #expect(status.contains("status: in progress") && status.contains("gob.lin isn't open"), "\(status)")
        (recording.transcript, recording.pictures) = (RecordingWork(.done), RecordingWork(.done))
    }
    #expect(await closed.fails("get_import_status", ["recording_id": .string(UUID().uuidString)])?.contains("isn't open") == true)
}

/// The app can go quiet between taking an import and saying how it went.
@MainActor @Test func mcpImportKeepsItsIDWhenTheAppGoesQuiet() async throws {
    let bench = try Bench()
    bench.held = []
    let asking = Task { try await bench.call("import_recording", ["url": "https://youtu.be/dQw4w9WgXcQ"]) }
    try await bench.until { bench.held?.count == 1 }
    // As it does when it quits.
    bench.desk.close()
    let answer = try await asking.value
    #expect(answer.contains("status: adding"))
    _ = try id(in: answer)
    #expect(await bench.fails("import_recording", ["url": "https://youtu.be/dQw4w9WgXcQ"])?.contains("isn't open") == true)
}

/// The stages under it can't say one thing and the status another.
@MainActor @Test func mcpImportIsntReadyWhileItsSummaryIsWritten() async throws {
    let bench = try Bench()
    var recording = Recording(title: "Talk", source: RecordingSource(name: "talk.mp4"))
    (recording.transcript, recording.pictures) = (RecordingWork(.done), RecordingWork(.skipped))
    for (summary, status) in [(.none, "ready"), (.waiting, "in progress"), (.running, "in progress"), (.done, "ready"), (.failed, "stopped")] as [(RecordingWork.Status, String)] {
        recording.summary = RecordingWork(summary)
        try await bench.store.add(recording)
        #expect(try await bench.status(recording.id).contains("\nstatus: \(status)\n"), "\(summary)")
    }
}

@MainActor @Test func mcpImportChecksTheSignatureInTheAppAndNeverApprovesAnOrdinaryRequest() async throws {
    let bench = try Bench()
    let url = "https://x.com/demo/status/123", name = MCPIngest.automatic
    let job = "aaaa0000-0000-4000-8000-000000000001"
    let mac = "HyHC75HmDFWGgCkgm68dJ3tTJz8Ym9OLmraGoD5q0hw="
    let args: JSONValue = ["job_id": .string(job), "url": .string(url), "signature": .string(mac)]
    let list = #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#
    for enabled in [true, false] {
        let server = MeetingsMCPServer(root: bench.folder, recordingsRoot: bench.store.root, automaticImports: enabled)
        #expect(await server.handle(line: list)?.contains(name) == enabled)
        let hello = try #require(await server.handle(line: #"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{}}"#))
        let told = try #require(JSONDecoder().decode(JSONValue.self, from: Data(hello.utf8))["result"]?["instructions"]?.string)
        // What it says about writing matches the tools it lists, and still fits where some apps cut it.
        #expect(told.contains(name) == enabled && told.contains("except import_recording") && told.count < 2_000)
    }
    #expect(await bench.fails(name, args) != nil)
    let file = bench.folder.appendingPathComponent("key")
    try (String(repeating: "2a", count: 32) + "\n").write(to: file, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
    #expect(await bench.fails(name, args) != nil)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    let uuid = try #require(UUID(uuidString: job))
    for other in [MCPImportRequest.automatic(UUID(), url, mac), .automatic(uuid, url + "/video/2", mac), .automatic(uuid, url, "")] {
        #expect(bench.desk.answer(other).state == .refused(MCPImportDesk.unsigned))
    }
    bench.on.withLock { $0.recordings = false }
    #expect(bench.desk.answer(.automatic(uuid, url, mac)).state == .refused(MCPImportDesk.off))
    bench.on.withLock { $0.recordings = true }
    #expect(bench.brought.isEmpty && bench.desk.asked.isEmpty)
    let ordinary = try await bench.call("import_recording", ["url": .string(url)])
    #expect(ordinary.contains("waiting for approval"))
    let answer = try await bench.call(name, args)
    #expect(!answer.contains("approval") && !answer.contains(mac))
    let made = try id(in: answer)
    try await bench.until { bench.queue.isEmpty }
    #expect(try id(in: try await bench.call(name, args)) == made)
    #expect(bench.fetched.withLock { $0 } == [url + "/video/1"])
    #expect(bench.desk.asked.count == 1 && bench.approved.isEmpty)
    let saved = try #require(try await bench.store.recording(made).source.link)
    #expect(try RecordingLink(saved: saved)?.saved.automatic == true)
    #expect(saved.page.absoluteString == url + "/video/1")

    bench.held = []
    let pending = bench.desk.answer(.automatic(uuid, url, mac))
    try FileManager.default.removeItem(at: file)
    for work in bench.held ?? [] { await work() }
    #expect(bench.desk.answer(.status(pending.id)).state == .refused(MCPImportDesk.unsigned))
}

@MainActor @Test(arguments: [
    ("https://www.youtube.com/watch?v=aBc12345678", "https://www.youtube.com/watch?v=aBc12345678&t=90", "https://www.youtube.com/watch?v=aBc12345678"),
    ("https://x.com/demo/status/123", "https://x.com/demo/status/123/video/1?sig=abc", "https://x.com/demo/status/123/video/1"),
]) func mcpImportSavesWhatARetryNeedsWhenASignedJobFetchesAnOrdinaryImportAgain(url: String, pasted: String, fetches: String) async throws {
    let bench = try Bench()
    let job = UUID(), key = bench.folder.appendingPathComponent("key")
    try Data(String(repeating: "2a", count: 32).utf8).write(to: key)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
    let mac = HMAC<SHA256>.authenticationCode(for: Data("automatic-import-v1\n\(job.uuidString.lowercased())\n\(url)".utf8),
                                              using: SymmetricKey(data: Data(repeating: 0x2a, count: 32)))
    let args: JSONValue = ["job_id": .string(job.uuidString), "url": .string(url), "signature": .string(Data(mac).base64EncodedString())]
    let ordinary = try RecordingLink(pasted)
    var link = ordinary.saved
    link.channel = "Studio Sessions"
    let known = UUID()
    try await bench.store.add(Recording(id: known, title: "A talk", source: .init(name: "YouTube", link: link)))
    // One that's ready or that someone stopped is left as it is; only a failed one is fetched again, and says so on disk.
    for status in [RecordingWork.Status.done, .cancelled, .failed] {
        try await bench.store.update(known) { $0.download = RecordingWork(status) }
        #expect(try id(in: await bench.call(MCPIngest.automatic, args)) == known)
        try await bench.until { bench.queue.isEmpty }
        if status == .failed { (link.automatic, link.needsFreshLink) = (true, false) }
        #expect(try await RecordingStore(root: bench.store.root).recording(known).source.link == link, "\(status)")
    }
    #expect(bench.fetched.withLock { $0 } == [fetches])
    // After a quit there's only what's on disk, and that's enough to fetch it again within the limit.
    let kept = try #require(await RecordingStore(root: bench.store.root).recording(known).source.link)
    let again = try RecordingLink(saved: kept)
    #expect(again?.url.absoluteString == fetches && again?.saved.automatic == true)
    // A link that isn't signed changes neither: a query that was held back still is.
    var asked = Recording(title: "A talk", source: .init(name: "Site", link: ordinary.saved))
    asked.wait(for: [.download], link: ordinary)
    #expect(asked.source.link == ordinary.saved)
}

@Test func mcpImportOnlyAcceptsCanonicalAutomaticVideos() throws {
    let youtube = "https://www.youtube.com/watch?v=aBc12345678", post = "https://x.com/i/web/status/123"
    for url in [youtube, post + "/video/2"] {
        let link = try RecordingLink(automatic: url)
        #expect(link.url.absoluteString == url)
        #expect(MCPBrowse.page(Recording(title: "Demo", source: .init(name: link.site, link: link.saved))) == url)
    }
    // Trailing slash on /video/2 still preserves the clip identity.
    let trailing = Recording(title: "Demo", source: .init(name: "x.com", link: .init(identity: "", page: URL(string: post + "/video/2/")!)))
    #expect(MCPBrowse.page(trailing) == post + "/video/2")
    for bad in [post + "?x=1", post + "/video/0", post + "/video/01", post + "/video/1/extra", post + "\n",
                "https://x.com@example.org/demo/status/123", "https://x.com.evil.org/test/status/123", "https://x.com/demo/../status/123",
                "https://x.com/Name/status/123", "https://twitter.com/demo/status/123", "file:///tmp/video.mp4", "https://localhost/video.mp4",
                youtube + "&list=123", youtube + "#secret", "https://www.youtube.com/watch?v=live_stream", "https://youtu.be/aBc12345678"] {
        #expect(throws: RecordingError.self) { try RecordingLink(automatic: bad) }
    }
}

@MainActor @Test func mcpImportStructuredResultsSeparateCoreReadinessFromSummaryAndClassifyFailures() async throws {
    let bench = try Bench()
    let keyFile = bench.folder.appendingPathComponent("key")
    try Data(String(repeating: "2a", count: 32).utf8).write(to: keyFile)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFile.path)

    let server = MeetingsMCPServer(root: bench.folder.appendingPathComponent("Meetings"),
                                   recordingsRoot: bench.store.root, automaticImports: true) { source in
        let flags = bench.on.withLock { $0 }
        return MCPLibraryAccess.refusal(source, meetings: false, recordings: flags.recordings, imports: flags.imports)
    }

    func rpc(_ tool: String, _ args: JSONValue) async throws -> JSONValue {
        let req: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                              "params": ["name": .string(tool), "arguments": args]]
        let raw = try #require(await server.handle(line: MeetingsMCPServer.encode(req)))
        return try #require(try JSONDecoder().decode(JSONValue.self, from: Data(raw.utf8))["result"])
    }

    // 1. Signed automatic import for X /video/2 returns structuredContent preserving clip identity.
    let job = UUID(), clip2 = "https://x.com/demo/status/456/video/2"
    let mac = HMAC<SHA256>.authenticationCode(for: Data("automatic-import-v1\n\(job.uuidString.lowercased())\n\(clip2)".utf8),
                                              using: SymmetricKey(data: Data(repeating: 0x2a, count: 32)))
    let submit = try await rpc(MCPIngest.automatic, ["job_id": .string(job.uuidString), "url": .string(clip2),
                                                     "signature": .string(Data(mac).base64EncodedString())])
    #expect(submit["isError"]?.bool == false)
    let submitStruct = try #require(submit["structuredContent"])
    let recID = try #require(submitStruct["recording_id"]?.string.flatMap(UUID.init(uuidString:)))
    #expect(submitStruct["v"]?.number == 1 && submitStruct["url"]?.string == clip2 && submitStruct["app_open"]?.bool == true)
    try await bench.until { bench.queue.isEmpty }

    // 2. Core stage readiness is independent of summary across every summary status!
    for summary in [RecordingWork.Status.none, .waiting, .running, .done, .failed, .cancelled] {
        try await bench.store.update(recID) {
            $0.download = RecordingWork(.done)
            $0.transcript = RecordingWork(.done)
            $0.pictures = RecordingWork(.skipped)
            $0.summary = RecordingWork(summary, message: "SENTINEL summary detail")
        }
        let res = try await rpc("get_import_status", ["recording_id": .string(recID.uuidString)])
        let sc = try #require(res["structuredContent"])
        #expect(res["isError"]?.bool == false)
        #expect(sc["status"]?.string == "ready" && sc["ready"]?.bool == true, "\(summary)")
        #expect(sc["summary_status"]?.string == summary.rawValue)
        #expect(sc["stages"]?["summary"]?.string == summary.rawValue)
        #expect(sc["url"]?.string == clip2)
        #expect(sc["failure"] == nil)
        #expect(!MeetingsMCPServer.encode(res).contains("SENTINEL"))
    }

    // 3. Partial readiness (transcript done + pictures failed) is still core-ready with partial=true.
    try await bench.store.update(recID) {
        $0.transcript = RecordingWork(.done)
        $0.pictures = RecordingWork(.failed, message: "SENTINEL", failureCode: .processingFailed)
        $0.summary = RecordingWork(.none)
    }
    let partialRes = try await rpc("get_import_status", ["recording_id": .string(recID.uuidString)])
    #expect(partialRes["structuredContent"]?["status"]?.string == "ready")
    #expect(partialRes["structuredContent"]?["ready"]?.bool == true)
    #expect(partialRes["structuredContent"]?["partial"]?.bool == true)

    // 4. Retryable vs terminal core download failures.
    let cases: [(RecordingFailureCode, Bool)] = [
        (.privateMedia, false), (.mediaUnavailable, false), (.authRequired, false), (.exceedsLimit, false),
        (.rateLimited, true), (.networkError, true), (.toolUnavailable, true), (.liveStream, true),
    ]
    for (code, expectedRetryable) in cases {
        try await bench.store.update(recID) {
            $0.download = RecordingWork(.failed, message: "SENTINEL https://x.com/secret", failureCode: code)
            $0.transcript = RecordingWork(.cancelled)
            $0.pictures = RecordingWork(.cancelled)
        }
        let res = try await rpc("get_import_status", ["recording_id": .string(recID.uuidString)])
        let sc = try #require(res["structuredContent"])
        #expect(sc["status"]?.string == "failed" && sc["ready"]?.bool == false)
        #expect(sc["failure"]?["code"]?.string == code.rawValue)
        #expect(sc["failure"]?["retryable"]?.bool == expectedRetryable, "\(code)")
        #expect(sc["failure"]?["stage"]?.string == "download")
        #expect(!MeetingsMCPServer.encode(res).contains("SENTINEL"))
    }

    // 5. Post-download failures (transcript/pictures) always report retryable=false because re-sending a link cannot retry them.
    for (stageCode, transcriptStatus, picturesStatus, expectedStage) in [
        (RecordingFailureCode.processingFailed, RecordingWork.Status.failed, RecordingWork.Status.skipped, "transcript"),
        (.noSpace, .failed, .skipped, "transcript"),
        (.processingFailed, .skipped, .failed, "pictures"),
    ] {
        try await bench.store.update(recID) {
            $0.download = RecordingWork(.done)
            $0.transcript = RecordingWork(transcriptStatus, message: "SENTINEL", failureCode: transcriptStatus == .failed ? stageCode : nil)
            $0.pictures = RecordingWork(picturesStatus, message: "SENTINEL", failureCode: picturesStatus == .failed ? stageCode : nil)
        }
        let res = try await rpc("get_import_status", ["recording_id": .string(recID.uuidString)])
        let sc = try #require(res["structuredContent"])
        #expect(sc["status"]?.string == "failed" && sc["ready"]?.bool == false)
        #expect(sc["failure"]?["code"]?.string == stageCode.rawValue)
        #expect(sc["failure"]?["retryable"]?.bool == false, "\(expectedStage): \(stageCode)")
        #expect(sc["failure"]?["stage"]?.string == expectedStage)
    }

    // 6. User cancelled download => terminal cancelled.
    try await bench.store.update(recID) {
        $0.download = RecordingWork(.cancelled)
        $0.transcript = RecordingWork(.cancelled)
        $0.pictures = RecordingWork(.cancelled)
    }
    let cancelled = try await rpc("get_import_status", ["recording_id": .string(recID.uuidString)])
    #expect(cancelled["structuredContent"]?["status"]?.string == "cancelled")
    #expect(cancelled["structuredContent"]?["failure"]?["code"]?.string == "cancelled")
    #expect(cancelled["structuredContent"]?["failure"]?["retryable"]?.bool == false)

    // 7. Both transcript and pictures skipped => terminal no_content.
    try await bench.store.update(recID) {
        $0.download = RecordingWork(.done)
        $0.transcript = RecordingWork(.skipped)
        $0.pictures = RecordingWork(.skipped)
    }
    let empty = try await rpc("get_import_status", ["recording_id": .string(recID.uuidString)])
    #expect(empty["structuredContent"]?["status"]?.string == "failed")
    #expect(empty["structuredContent"]?["failure"]?["code"]?.string == "no_content")
    #expect(empty["structuredContent"]?["failure"]?["retryable"]?.bool == false)

    // 8. Port loss mid-adding preserves the acknowledged ID while reporting app_open=false.
    bench.held = []
    let midAdd = Task { try await rpc("import_recording", ["url": "https://youtu.be/dQw4w9WgXcQ"]) }
    try await bench.until { bench.held?.count == 1 }
    bench.desk.close()
    let midAddRes = try await midAdd.value
    #expect(midAddRes["isError"]?.bool == false)
    #expect(midAddRes["structuredContent"]?["status"]?.string == "adding")
    #expect(midAddRes["structuredContent"]?["app_open"]?.bool == false)
    bench.held = nil
    bench.desk.open(root: bench.store.root)

    // 9. Invalid signature => terminal refused; unknown ID (app open) => terminal not_found; switch off => retryable disabled; app closed => retryable app_not_running.
    let badSig = try await rpc(MCPIngest.automatic, ["job_id": .string(job.uuidString), "url": .string(clip2), "signature": "bad"])
    #expect(badSig["isError"]?.bool == true)
    #expect(badSig["structuredContent"]?["failure"]?["code"]?.string == "invalid_signature")
    #expect(badSig["structuredContent"]?["failure"]?["retryable"]?.bool == false)

    let missing = try await rpc("get_import_status", ["recording_id": .string(UUID().uuidString)])
    #expect(missing["isError"]?.bool == true)
    #expect(missing["structuredContent"]?["status"]?.string == "not_found")
    #expect(missing["structuredContent"]?["failure"]?["retryable"]?.bool == false)

    bench.on.withLock { $0.imports = false }
    let disabled = try await rpc(MCPIngest.automatic, ["job_id": .string(job.uuidString), "url": .string(clip2), "signature": "x"])
    #expect(disabled["isError"]?.bool == true)
    #expect(disabled["structuredContent"]?["status"]?.string == "disabled")
    #expect(disabled["structuredContent"]?["failure"]?["code"]?.string == "imports_disabled")
    #expect(disabled["structuredContent"]?["failure"]?["retryable"]?.bool == true)
    bench.on.withLock { $0.imports = true }

    bench.desk.close()
    let closed = try await rpc(MCPIngest.automatic, ["job_id": .string(job.uuidString), "url": .string(clip2),
                                                     "signature": .string(Data(mac).base64EncodedString())])
    #expect(closed["isError"]?.bool == true)
    #expect(closed["structuredContent"]?["status"]?.string == "app_unavailable")
    #expect(closed["structuredContent"]?["failure"]?["code"]?.string == "app_not_running")
    #expect(closed["structuredContent"]?["failure"]?["retryable"]?.bool == true)
}

@Test func downloadErrorClassificationSeparatesRetryableFromTerminal() {
    let terminalSamples = [
        ("ERROR: Private video", "YouTube", RecordingFailureCode.privateMedia),
        ("ERROR: Video unavailable. This video has been removed", "YouTube", .mediaUnavailable),
        ("ERROR: Sign in to confirm your age", "YouTube", .authRequired),
        ("ERROR: This video is not available in your country", "YouTube", .geoRestricted),
        ("ERROR: This video is DRM protected", "YouTube", .protectedMedia),
        ("ERROR: Unsupported URL", "YouTube", .unsupportedMedia),
        ("ERROR: HTTP Error 401: Unauthorized", "x.com", .authRequired),
        ("ERROR: HTTP Error 403: Forbidden", "x.com", .authRequired),
    ]
    for (stderr, site, expected) in terminalSamples {
        let code = PageRun.reason(stderr, site: site, joins: true).failureCode(for: .download)
        #expect(code == expected && !code.isRetryable, "\(site) \(stderr): \(code)")
    }
    let retryableSamples = [
        ("ERROR: HTTP Error 429: Too Many Requests", RecordingFailureCode.rateLimited),
        ("ERROR: [Errno 8] nodename nor servname provided", .networkError),
        ("ERROR: timed out", .networkError),
        ("ERROR: This live event will begin in 2 hours", .liveStream),
        ("ERROR: HTTP Error 403: Forbidden", .toolUnavailable),
        ("ERROR: no space left on device", .noSpace),
    ]
    for (stderr, expected) in retryableSamples {
        let code = PageRun.reason(stderr, site: "YouTube", joins: true).failureCode(for: .download)
        #expect(code == expected && code.isRetryable, "\(stderr): \(code)")
    }
}
