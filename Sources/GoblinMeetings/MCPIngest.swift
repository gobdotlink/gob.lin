import Foundation

/// One tool result returned over MCP, with optional `structuredContent` beside human-readable `content`.
struct MCPToolResult: Sendable {
    var content: [JSONValue]
    var structuredContent: JSONValue? = nil
    var isError = false

    func jsonValue() -> JSONValue {
        var object: [String: JSONValue] = ["content": .array(content), "isError": .bool(isError)]
        if let structuredContent { object["structuredContent"] = structuredContent }
        return .object(object)
    }
}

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
        let status: String
        let code: RecordingFailureCode
        let appOpen: Bool
        let recordingID: UUID?

        init(_ text: String, status: String = "refused", code: RecordingFailureCode = .invalidRequest,
             appOpen: Bool = true, recordingID: UUID? = nil) {
            errorDescription = text
            self.status = status
            self.code = code
            self.appOpen = appOpen
            self.recordingID = recordingID
        }
    }

    static func isIngestTool(_ name: String) -> Bool {
        name == "import_recording" || name == automatic || name == "get_import_status"
    }

    static func disabledStructured(recordingID: UUID? = nil) -> JSONValue {
        errorStructured(status: "disabled", code: .importsDisabled, stage: "import", appOpen: false, recordingID: recordingID)
    }

    static func invalidRequestStructured(recordingID: UUID? = nil) -> JSONValue {
        errorStructured(status: "refused", code: .invalidRequest, stage: "import", appOpen: true, recordingID: recordingID)
    }

    static func call(_ name: String, _ args: JSONValue, context: MCPLibraryContext) async throws -> [JSONValue] {
        let output = await callStructured(name, args, context: context)
        if output.isError {
            throw Failure(output.content.compactMap { $0["text"]?.string }.joined(separator: "\n"))
        }
        return output.content
    }

    static func callStructured(_ name: String, _ args: JSONValue, context: MCPLibraryContext) async -> MCPToolResult {
        let requestedID = args["recording_id"]?.string.flatMap(UUID.init(uuidString:))
        // The app asks again itself: it's the one that reads files and fetches.
        guard context.recordingsEnabled(), context.importsEnabled() else {
            return MCPToolResult(content: [textBlock(MCPImportDesk.off)],
                                 structuredContent: disabledStructured(recordingID: requestedID),
                                 isError: true)
        }
        let library = context.recordings
        switch name {
        case "import_recording", automatic:
            let submission: MCPImportRequest
            do {
                if name == automatic {
                    guard let job = args["job_id"]?.string.flatMap(UUID.init(uuidString:)),
                          let url = args["url"]?.string, let signature = args["signature"]?.string else {
                        throw Failure("\(automatic) needs a job_id, a url and a signature.")
                    }
                    submission = .automatic(job, url, signature)
                } else {
                    submission = try request(args)
                }
            } catch let failure as Failure {
                return failureResult(failure)
            } catch {
                return failureResult(Failure(MeetingsMCPServer.words(for: error)))
            }
            var reply: MCPImportReply
            do {
                reply = try MCPImportPort.send(submission, to: library.root)
            } catch let failure as Failure {
                return failureResult(failure)
            } catch {
                return failureResult(Failure(MeetingsMCPServer.words(for: error), status: "app_unavailable", code: .appTimeout, appOpen: false))
            }
            // Usually over in a moment, and then the ID is the one it really has. A person's yes isn't waited for.
            var pollError: (any Error)?
            for _ in 0..<15 where reply.state == .adding {
                try? await Task.sleep(for: .milliseconds(100))
                // It's in already, so an answer that doesn't come doesn't take its ID away, but we record that the app went away.
                do {
                    reply = try MCPImportPort.send(.status(reply.id), to: library.root)
                } catch {
                    pollError = error
                    break
                }
            }
            if case .refused(let why) = reply.state {
                let classified = MCPImportDesk.refusalClassification(for: why)
                return failureResult(Failure(why, status: classified.status, code: classified.code, appOpen: true))
            }
            return await answer(reply, library, silent: pollError)
        case "get_import_status":
            guard let id = requestedID else {
                return failureResult(Failure("recording_id must be the ID import_recording gave."))
            }
            // Without the app, what's saved still says how far it got.
            var reply = MCPImportReply(id: id, state: .unknown), silent: (any Error)?
            do { reply = try MCPImportPort.send(.status(id), to: library.root) } catch { silent = error }
            return await answer(reply, library, silent: silent)
        default:
            return failureResult(Failure("There's no tool called \(name)."))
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
    private static func answer(_ reply: MCPImportReply, _ library: RecordingStore, silent: (any Error)? = nil) async -> MCPToolResult {
        let appOpen = silent == nil
        func waiting(_ proseStatus: String, _ next: String, structuredStatus: String,
                     failure: (code: RecordingFailureCode, stage: String)? = nil) -> MCPToolResult {
            var payload: [String: JSONValue] = [
                "v": 1,
                "recording_id": .string(reply.id.uuidString),
                "status": .string(structuredStatus),
                "ready": false,
                "existing": false,
                "app_open": .bool(appOpen),
            ]
            if let failure { payload["failure"] = failureObject(failure.code, stage: failure.stage) }
            return MCPToolResult(content: [textBlock(["recording_id: \(reply.id.uuidString)", "status: \(proseStatus)", next].joined(separator: "\n"))],
                                 structuredContent: .object(payload),
                                 isError: false)
        }
        var id = reply.id, lines: [String] = [], existing = false
        switch reply.state {
        case .asking:
            return waiting("waiting for approval", "The person has to approve this in gob.lin, on the Recordings page. Tell them, then check with get_import_status.",
                           structuredStatus: "waiting_for_approval")
        case .adding:
            return waiting("adding", "Check with get_import_status.", structuredStatus: "adding")
        case .declined:
            return waiting("declined", "The person chose not to add it. Don't ask again unless they say so.",
                           structuredStatus: "declined", failure: (.declined, "import"))
        case .refused(let reason):
            let classified = MCPImportDesk.refusalClassification(for: reason)
            return waiting("refused", reason, structuredStatus: classified.status, failure: (classified.code, "import"))
        case .added(let made):
            id = made
        case .existing(let known):
            (id, lines, existing) = (known, ["It was already in gob.lin, so nothing was added twice."], true)
        case .unknown:
            break
        }
        guard let recording = try? await library.recording(id) else {
            if let failure = silent as? Failure {
                return failureResult(Failure(failure.localizedDescription, status: failure.status, code: failure.code, appOpen: false, recordingID: id))
            }
            if let silent {
                return failureResult(Failure(MeetingsMCPServer.words(for: silent), status: "app_unavailable", code: .appNotRunning, appOpen: false, recordingID: id))
            }
            return failureResult(Failure("I don't know that import. It may have been deleted, or gob.lin was reopened before it was approved.",
                                         status: "not_found", code: .notFound, appOpen: true, recordingID: id))
        }
        // No title: a direct link's is the end of its address until someone renames it.
        let stages = RecordingStage.allCases.map { ($0, recording[$0]) }
        let proseStatus = stages.contains { [.waiting, .running].contains($0.1.status) } ? "in progress" : stages.contains { $0.1.canRetry } ? "stopped" : "ready"
        lines = ["recording_id: \(id.uuidString)", "status: \(proseStatus)"] + stages.map { "\($0.rawValue): \(line($0, $1.status))" } + lines
        if proseStatus == "in progress", silent != nil { lines.append("gob.lin isn't open, or is too busy to answer. Nothing goes on while it's closed.") }

        let structured = recordingStructured(recording, existing: existing, appOpen: appOpen)
        return MCPToolResult(content: [textBlock(lines.joined(separator: "\n"))], structuredContent: structured, isError: false)
    }

    /// Machine-readable status computed strictly from core stages (download/transcript/pictures), independent of summary.
    private static func recordingStructured(_ recording: Recording, existing: Bool, appOpen: Bool) -> JSONValue {
        let stages: JSONValue = [
            "download": .string(recording.download.status.rawValue),
            "transcript": .string(recording.transcript.status.rawValue),
            "pictures": .string(recording.pictures.status.rawValue),
            "summary": .string(recording.summary.status.rawValue),
        ]
        let coreStatus: String
        let ready: Bool
        let partial: Bool
        let failure: (code: RecordingFailureCode, stage: String)?
        if recording.isUnfinished {
            (coreStatus, ready, partial, failure) = ("in_progress", false, false, nil)
        } else if recording.transcript.status == .done || recording.pictures.status == .done {
            (coreStatus, ready, partial, failure) = ("ready", true, recording.transcript.canRetry || recording.pictures.canRetry, nil)
        } else if recording.download.status == .failed {
            (coreStatus, ready, partial, failure) = ("failed", false, false, (recording.download.failureCode ?? .downloadFailed, "download"))
        } else if recording.download.status == .cancelled {
            (coreStatus, ready, partial, failure) = ("cancelled", false, false, (.cancelled, "download"))
        } else if recording.transcript.status == .failed {
            (coreStatus, ready, partial, failure) = ("failed", false, false, (recording.transcript.failureCode ?? .processingFailed, "transcript"))
        } else if recording.pictures.status == .failed {
            (coreStatus, ready, partial, failure) = ("failed", false, false, (recording.pictures.failureCode ?? .processingFailed, "pictures"))
        } else if recording.transcript.status == .cancelled || recording.pictures.status == .cancelled {
            let stage = recording.transcript.status == .cancelled ? "transcript" : "pictures"
            (coreStatus, ready, partial, failure) = ("cancelled", false, false, (.cancelled, stage))
        } else {
            (coreStatus, ready, partial, failure) = ("failed", false, false, (.noContent, "transcript"))
        }

        var object: [String: JSONValue] = [
            "v": 1,
            "recording_id": .string(recording.id.uuidString),
            "status": .string(coreStatus),
            "ready": .bool(ready),
            "existing": .bool(existing),
            "app_open": .bool(appOpen),
            "stages": stages,
            "summary_status": .string(recording.summary.status.rawValue),
            "partial": .bool(partial),
        ]
        if let url = MCPBrowse.page(recording) { object["url"] = .string(url) }
        if let failure { object["failure"] = failureObject(failure.code, stage: failure.stage) }
        return .object(object)
    }

    private static func failureResult(_ failure: Failure) -> MCPToolResult {
        MCPToolResult(content: [textBlock(failure.localizedDescription)],
                      structuredContent: errorStructured(status: failure.status, code: failure.code, stage: "import",
                                                         appOpen: failure.appOpen, recordingID: failure.recordingID),
                      isError: true)
    }

    private static func errorStructured(status: String, code: RecordingFailureCode, stage: String,
                                        appOpen: Bool, recordingID: UUID?) -> JSONValue {
        var object: [String: JSONValue] = [
            "v": 1,
            "status": .string(status),
            "ready": false,
            "existing": false,
            "app_open": .bool(appOpen),
            "failure": failureObject(code, stage: stage),
        ]
        if let recordingID { object["recording_id"] = .string(recordingID.uuidString) }
        return .object(object)
    }

    private static func failureObject(_ code: RecordingFailureCode, stage: String) -> JSONValue {
        // Re-sending a link over MCP can only retry import handoff or a failed download, never post-download stages.
        let retryable = (stage == "import" || stage == "download") && code.isRetryable
        return ["code": .string(code.rawValue), "retryable": .bool(retryable), "stage": .string(stage)]
    }

    private static func textBlock(_ text: String) -> JSONValue {
        ["type": "text", "text": .string(text)]
    }
}
