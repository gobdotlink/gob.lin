import Foundation
import GoblinCore
import Testing
@testable import GoblinMeetings

/// Answers each request with the next reply in line and keeps what was sent.
private final class ProviderStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var replies: [(Int, String)] = []
    nonisolated(unsafe) static var requests: [URLRequest] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var captured = request
        if let stream = request.httpBodyStream {
            stream.open()
            var body = Data(), buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; body.append(contentsOf: buffer.prefix(count)) }
            stream.close()
            captured.httpBody = body
        }
        Self.requests.append(captured)
        let (status, body) = Self.replies.isEmpty ? (500, "{}") : Self.replies.removeFirst()
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    static func session(_ replies: [(Int, String)]) -> URLSession {
        self.replies = replies
        requests = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderStub.self]
        return URLSession(configuration: configuration)
    }

    static var bodies: [[String: Any]] { requests.map { (try? JSONSerialization.jsonObject(with: $0.httpBody ?? Data())) as? [String: Any] ?? [:] } }
}

private func json(_ value: Any) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self) }

@Suite(.serialized)
struct MeetingNotesAPITests {
    private let answer = String(decoding: planningAnswer(), as: UTF8.self)
    private let schema = MeetingNotesPrompt.schema as NSDictionary

    private func cleanup(_ provider: RewriteProvider) -> RewriteSettings {
        var settings = RewriteSettings(enabled: true, cleanup: .light, provider: provider)
        settings.configuration = provider.configuration
        return settings
    }

    // Each provider gets the notes request in its own API's shape, with the key where that API reads it, and the
    // answer it sends back becomes the meeting's notes, which say who wrote them.
    @Test func notesGoOverEachProvidersOwnAPI() async throws {
        let root = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, id, _) = try await planningMeeting(in: root)
        let suite = "notes-api-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // OpenAI's Responses API. Cleanup's fast model, sampling and paid speed stay with Cleanup.
        var openAI = cleanup(.openAI)
        openAI.serviceTier = .fast
        MeetingNotesAPI.setModel("gpt-6.2-sol", for: openAI, defaults: defaults)
        let responses = json(["status": "completed", "output": [["type": "reasoning", "summary": []],
                                                                 ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": answer]]]]])
        var notes = try await store.writeNotes(id, settings: MeetingNotesAPI.settings(openAI, defaults: defaults), vocabulary: [],
                                               runner: MeetingNotesAPI.runner(openAI, apiKey: "fixture-key", session: ProviderStub.session([(200, responses)])))
        var request = try #require(ProviderStub.requests.first), body = try #require(ProviderStub.bodies.first)
        #expect(ProviderStub.requests.count == 1 && request.url?.absoluteString == "https://api.openai.com/v1/responses")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key")
        #expect(body["model"] as? String == "gpt-6.2-sol" && body["store"] as? Bool == false && body["stream"] as? Bool == false)
        #expect(body["temperature"] == nil && body["service_tier"] == nil && body["reasoning"] == nil && body["messages"] == nil)
        #expect((body["instructions"] as? String)?.hasPrefix("You write notes for a meeting") == true)
        let input = try #require(body["input"] as? [[String: String]])
        #expect(input.count == 1 && input[0]["role"] == "user" && input[0]["content"]?.contains("<transcript>") == true)
        let format = try #require((body["text"] as? [String: Any])?["format"] as? [String: Any])
        #expect(format["type"] as? String == "json_schema" && format["name"] as? String == "meeting_notes" && format["strict"] as? Bool == true)
        #expect(format["schema"] as? NSDictionary == schema)
        #expect(notes.title == "Kestral Friday release plan" && notes.decisions.count == 2 && notes.actionItems.first?.owner == "S3")
        #expect(notes.written.tool == nil && notes.written.api == "openAI" && notes.written.model == "gpt-6.2-sol")
        #expect(try await store.notes(id)?.written.source == "the OpenAI API")
        #expect(try await store.notesMarkdown(id)?.contains("_Notes by the OpenAI API · gpt-6.2-sol, Auto template._") == true)

        // Anthropic's Messages API, at a thinking level chosen for notes. No notes model: Cleanup's own.
        let anthropic = cleanup(.anthropic)
        let messages = json(["content": [["type": "thinking", "thinking": "", "signature": "s"], ["type": "text", "text": answer]], "stop_reason": "end_turn"])
        notes = try await store.writeNotes(id, settings: MeetingNotesAPI.settings(anthropic, effort: "low", defaults: defaults), vocabulary: [],
                                           runner: MeetingNotesAPI.runner(anthropic, apiKey: "fixture-key", session: ProviderStub.session([(200, messages)])))
        request = try #require(ProviderStub.requests.first)
        body = try #require(ProviderStub.bodies.first)
        #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "fixture-key" && request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(body["model"] as? String == "claude-haiku-5-5" && body["max_tokens"] as? Int == 16_000)
        #expect(body["temperature"] == nil && body["thinking"] == nil)
        #expect((body["system"] as? String)?.hasPrefix("You write notes for a meeting") == true)
        #expect((body["messages"] as? [[String: String]])?.map { $0["role"] } == ["user"])
        let output = try #require(body["output_config"] as? [String: Any])
        #expect(output["effort"] as? String == "low")
        #expect((output["format"] as? [String: Any])?["type"] as? String == "json_schema" && (output["format"] as? [String: Any])?["schema"] as? NSDictionary == schema)
        #expect(notes.written.api == "anthropic" && notes.written.model == "claude-haiku-5-5" && notes.written.effort == "low" && notes.decisions.count == 2)

        // Chat Completions. A model that refuses the schema is asked again without it, and still knows the shape from
        // the instructions; its thinking and code fence around the answer are read past.
        let groq = cleanup(.groq)
        let refusal = json(["error": ["message": "This model does not support response format `json_schema`.", "type": "invalid_request_error"]])
        let chat = json(["choices": [["message": ["role": "assistant", "content": "<think>{\"title\": 1}</think>\n```json\n\(answer)\n```"], "finish_reason": "stop"]]])
        notes = try await store.writeNotes(id, settings: MeetingNotesAPI.settings(groq, defaults: defaults), vocabulary: [],
                                           runner: MeetingNotesAPI.runner(groq, apiKey: "fixture-key", session: ProviderStub.session([(400, refusal), (200, chat)])))
        let bodies = ProviderStub.bodies
        #expect(bodies.count == 2 && ProviderStub.requests.allSatisfy { $0.url?.absoluteString == "https://api.groq.com/openai/v1/chat/completions" })
        #expect(ProviderStub.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key" })
        let wanted = try #require(bodies[0]["response_format"] as? [String: Any])
        #expect(wanted["type"] as? String == "json_schema" && (wanted["json_schema"] as? [String: Any])?["schema"] as? NSDictionary == schema)
        #expect((wanted["json_schema"] as? [String: Any])?["strict"] as? Bool == true && bodies[1]["response_format"] == nil)
        for body in bodies {
            let sent = try #require(body["messages"] as? [[String: String]])
            #expect(sent.map { $0["role"] } == ["system", "user"] && sent[0]["content"]?.contains("It must match this JSON Schema:") == true)
            #expect(body["model"] as? String == "openai/gpt-oss-20b" && body["include_reasoning"] as? Bool == false && body["stream"] as? Bool == false)
        }
        #expect(notes.written.api == "groq" && notes.title == "Kestral Friday release plan")
    }

    @Test func onlyAnExplicitSchemaRefusalAndSuccessfulRetryAvoidResendingTheTranscript() async throws {
        let refusal = json(["error": ["message": "This model does not support json_schema."]])
        let chat = json(["choices": [["message": ["content": answer], "finish_reason": "stop"]]])
        func send(_ replies: [(Int, String)], key: String = "test-key", model: String = "fixture-model") async throws {
            var settings = cleanup(.groq)
            settings.model = model
            _ = try await RewriteCompletion.send(system: "Write notes", user: "A synthetic meeting", schema: MeetingNotesPrompt.schemaData,
                                                 settings: settings, apiKey: key, timeout: 5, session: ProviderStub.session(replies))
        }
        await #expect(throws: RewriteFailure.self) { try await send([(400, refusal), (500, "{}")]) }
        try await send([(422, refusal), (200, chat)])
        #expect(ProviderStub.bodies.count == 2 && ProviderStub.bodies[0]["response_format"] != nil)
        try await send([(200, chat)])
        let body = try #require(ProviderStub.bodies.first)
        #expect(body["response_format"] == nil)
        #expect((body["messages"] as? [[String: String]])?.first?["content"]?.contains("JSON Schema") == true)
        try await send([(200, chat)], key: "another-key")
        #expect(ProviderStub.bodies.first?["response_format"] != nil)
        try await send([(200, chat)], model: "another-model")
        #expect(ProviderStub.bodies.first?["response_format"] != nil)
    }

    // What can't work says so before anything is sent, and what a provider refuses is said in plain words.
    @Test func failuresSayWhatHappenedAndNothingIsSentWithoutCause() async throws {
        let request = NotesModelRequest(instructions: "Write notes.", input: "A made-up meeting.")
        func failure(_ settings: RewriteSettings, key: String = "fixture-key", replies: [(Int, String)] = [],
                     _ change: (inout NotesModelRequest) -> Void = { _ in }) async -> Error? {
            var request = request
            change(&request)
            do { _ = try await MeetingNotesAPI.runner(settings, apiKey: key, session: ProviderStub.session(replies))(request) } catch { return error }
            return nil
        }
        let openAI = cleanup(.openAI)
        // On the device, local, without a key, or no longer wanted: no request at all.
        for settings in [cleanup(.appleIntelligence), cleanup(.local)] {
            let error = await failure(settings) as? NotesAPIError
            #expect(error?.localizedDescription.contains("Choose a cloud provider in Cleanup") == true && ProviderStub.requests.isEmpty)
        }
        #expect(await failure(openAI, key: "") as? NotesAPIError == .unavailable("Add your OpenAI key in Cleanup, and I'll write notes with it."))
        #expect(MeetingNotesAPI.problem(openAI, hasKey: true) == nil && MeetingNotesAPI.problem(cleanup(.appleIntelligence), hasKey: true) != nil)
        #expect(await failure(openAI) { $0.proceed = { false } } is CancellationError && ProviderStub.requests.isEmpty)

        let tooLong = json(["error": ["message": "Your input exceeds the context window of this model.", "code": "context_length_exceeded"]])
        #expect(await failure(openAI, replies: [(400, tooLong)]) as? NotesAPIError == .tooLong(model: "gpt-6-luna"))
        #expect(await failure(openAI, replies: [(401, "{}")])?.localizedDescription == "OpenAI didn't take your key. Check it in Cleanup, then try again.")
        let noAccess = json(["error": ["message": "Project does not have access to model gpt-6-luna."]])
        #expect(await failure(openAI, replies: [(403, noAccess)]) as? NotesAPIError == .keyRefused("OpenAI", "Project does not have access to model gpt-6-luna."))
        let quota = json(["error": ["message": "You exceeded your current quota."]])
        #expect(await failure(openAI, replies: [(429, quota)])?.localizedDescription == "OpenAI is limiting your key. It said: You exceeded your current quota.")
        #expect(await failure(openAI, replies: [(503, "busy")])?.localizedDescription == "OpenAI answered with error 503.")
        let cut = json(["status": "incomplete", "incomplete_details": ["reason": "max_output_tokens"],
                        "output": [["type": "message", "content": [["type": "output_text", "text": "{\"title\": \"Half"]]]]])
        #expect(await failure(openAI, replies: [(200, cut)]) as? NotesAPIError == .cutOff(model: "gpt-6-luna"))
        #expect(await failure(openAI, replies: [(200, json(["status": "completed", "output": []]))]) as? MeetingNotesError == .unreadableAnswer)
    }
}
