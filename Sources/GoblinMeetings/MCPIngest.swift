import Foundation

/// The MCP server's import tools. Only the app has the queue, and the server is a process of its own, so these ask
/// the app and add nothing themselves.
enum MCPIngest {
    static let automatic = "import_automatic_recording"
    static let tools: [JSONValue] = [
        ["name": .string(automatic), "title": "Add a signed video",
         "description": "Adds one YouTube video or X clip from a job already signed on this Mac, without asking the person again. Only for a program that holds the signing key; use import_recording for anything else. Follow it with get_import_status. Sending the same job again can retry a download that failed.",
         "inputSchema": ["type": "object", "additionalProperties": false, "required": ["job_id", "url", "signature"],
                         "properties": ["job_id": ["type": "string"], "url": ["type": "string"], "signature": ["type": "string"]]],
         "annotations": ["readOnlyHint": false, "destructiveHint": false, "idempotentHint": false, "openWorldHint": true]],
        ["name": "import_recording",
         "title": "Add a recording",
         "description": "Asks gob.lin to add an audio or video file on this Mac, or one from a link, and transcribe it here. Returns a recording_id at once; the work goes on in gob.lin, so follow it with get_import_status. A file, and a link from anywhere but YouTube, first waits for the person's approval in gob.lin. Something already there isn't added twice. Only add what the person asked for.",
         "inputSchema": ["type": "object", "additionalProperties": false, "properties": [
            "path": ["type": "string", "description": "A file's full path, such as /Users/sam/Movies/talk.mp4. Give this or url, not both."],
            "url": ["type": "string", "description": "An https link: a YouTube video, another video page, or an audio or video file."],
         ]],
         "annotations": ["readOnlyHint": false, "destructiveHint": false, "idempotentHint": true, "openWorldHint": true]],
        ["name": "get_import_status",
         "title": "Check an import",
         "description": "How far a recording added with import_recording has got: whether it was approved, then where its download, transcript, pictures and summary stand. get_recording has its title and the rest.",
         "inputSchema": ["type": "object", "additionalProperties": false, "required": ["recording_id"], "properties": [
            "recording_id": ["type": "string", "description": "From import_recording."],
         ]],
         "annotations": MeetingsMCPServer.readOnly],
    ]

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    static func call(_ name: String, _ args: JSONValue, context: MCPLibraryContext) async throws -> [JSONValue] {
        // The app asks again itself: it's the one that reads files and fetches.
        guard context.recordingsEnabled(), context.importsEnabled() else { throw Failure(MCPImportDesk.off) }
        let library = context.recordings
        switch name {
        case "import_recording", automatic:
            let submission: MCPImportRequest
            if name == automatic {
                guard let job = args["job_id"]?.string.flatMap(UUID.init(uuidString:)),
                      let url = args["url"]?.string, let signature = args["signature"]?.string else { throw Failure("\(automatic) needs a job_id, a url and a signature.") }
                submission = .automatic(job, url, signature)
            } else { submission = try request(args) }
            var reply = try MCPImportPort.send(submission, to: library.root)
            // Usually over in a moment, and then the ID is the one it really has. A person's yes isn't waited for.
            for _ in 0..<15 where reply.state == .adding {
                try await Task.sleep(for: .milliseconds(100))
                // It's in already, so an answer that doesn't come doesn't take its ID away.
                guard let next = try? MCPImportPort.send(.status(reply.id), to: library.root) else { break }
                reply = next
            }
            if case .refused(let why) = reply.state { throw Failure(why) }
            return try await answer(reply, library)
        case "get_import_status":
            guard let id = args["recording_id"]?.string.flatMap(UUID.init(uuidString:)) else {
                throw Failure("recording_id must be the ID import_recording gave.")
            }
            // Without the app, what's saved still says how far it got.
            var reply = MCPImportReply(id: id, state: .unknown), silent: (any Error)?
            do { reply = try MCPImportPort.send(.status(id), to: library.root) } catch { silent = error }
            return try await answer(reply, library, silent: silent)
        default:
            throw Failure("There's no tool called \(name).")
        }
    }

    static func request(_ args: JSONValue) throws -> MCPImportRequest {
        func text(_ key: String) -> String? { args[key]?.string.flatMap { $0.allSatisfy(\.isWhitespace) ? nil : $0 } }
        switch (text("path"), text("url")) {
        case (let path?, nil):
            guard path.hasPrefix("/") else { throw Failure("path must be the file's full path, starting with /.") }
            return .file(path)
        case (nil, let url?): return .link(url)
        default: throw Failure("import_recording needs a path or a url, and only one of them.")
        }
    }

    /// In words of my own: what's saved with a stage can quote an address, a path or whatever a tool said back.
    private static func line(_ stage: RecordingStage, _ status: RecordingWork.Status) -> String {
        switch status {
        case .none: "not asked for"
        case .waiting, .running, .done: status.rawValue
        case .skipped: stage == .pictures ? "skipped, it has no picture" : "skipped, there's nothing said in it"
        case .failed: "failed. The person can see why on gob.lin's Recordings page, and choose Try Again there."
        case .cancelled: "stopped. The person can choose Try Again on gob.lin's Recordings page."
        }
    }

    /// `silent` is why the app said nothing: closed, or too busy.
    private static func answer(_ reply: MCPImportReply, _ library: RecordingStore, silent: (any Error)? = nil) async throws -> [JSONValue] {
        func block(_ lines: [String]) -> [JSONValue] { [["type": "text", "text": .string(lines.joined(separator: "\n"))]] }
        func waiting(_ status: String, _ next: String) -> [JSONValue] { block(["recording_id: \(reply.id.uuidString)", "status: \(status)", next]) }
        var id = reply.id, lines: [String] = []
        switch reply.state {
        case .asking: return waiting("waiting for approval", "The person has to approve this in gob.lin, on the Recordings page. Tell them, then check with get_import_status.")
        case .adding: return waiting("adding", "Check with get_import_status.")
        case .declined: return waiting("declined", "The person chose not to add it. Don't ask again unless they say so.")
        case .refused(let reason): return waiting("refused", reason)
        case .added(let made): id = made
        case .existing(let known): (id, lines) = (known, ["It was already in gob.lin, so nothing was added twice."])
        case .unknown: break
        }
        guard let recording = try? await library.recording(id) else {
            throw silent ?? Failure("I don't know that import. It may have been deleted, or gob.lin was reopened before it was approved.")
        }
        // No title: a direct link's is the end of its address until someone renames it.
        let stages = RecordingStage.allCases.map { ($0, recording[$0]) }
        let status = stages.contains { [.waiting, .running].contains($0.1.status) } ? "in progress" : stages.contains { $0.1.canRetry } ? "stopped" : "ready"
        lines = ["recording_id: \(id.uuidString)", "status: \(status)"] + stages.map { "\($0.rawValue): \(line($0, $1.status))" } + lines
        if status == "in progress", silent != nil { lines.append("gob.lin isn't open, or is too busy to answer. Nothing goes on while it's closed.") }
        return block(lines)
    }
}
