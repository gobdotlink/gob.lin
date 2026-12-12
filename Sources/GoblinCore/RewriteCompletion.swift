import CryptoKit
import Foundation
import Synchronization
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension RewriteProvider {
    /// Puts a system and a user message where this provider's API takes them: `system` and `messages` for Anthropic,
    /// `instructions` and `input` for OpenAI's Responses API, `messages` for everyone else.
    func place(_ messages: [[String: String]], in body: inout [String: Any]) {
        guard self == .anthropic || offersServiceTiers else {
            body["messages"] = messages
            return
        }
        body[self == .anthropic ? "system" : "instructions"] = messages.filter { $0["role"] == "system" }.compactMap { $0["content"] }.joined(separator: "\n\n")
        body[self == .anthropic ? "messages" : "input"] = messages.filter { $0["role"] != "system" }
    }
}

/// A provider's answer to one request, read from whichever of the three reply shapes its API uses.
public struct RewriteReply: Equatable, Sendable {
    public enum Ending: Equatable, Sendable {
        /// The model finished by itself.
        case finished
        /// Chat Completions without a finish reason, as some servers answer.
        case unstated
        /// Stopped at an output limit, or at the end of the model's window.
        case cutOff
        /// The model or a content filter declined.
        case refused
        case other
    }

    public var text: String
    public var ending: Ending

    init(_ data: Data, provider: RewriteProvider) throws {
        if provider == .anthropic {
            let reply = try JSONDecoder().decode(MessagesResponse.self, from: data)
            text = reply.content.filter { $0.type == "text" }.compactMap(\.text).joined()
            switch reply.stop_reason {
            case "end_turn", "stop_sequence": ending = .finished
            case "max_tokens", "model_context_window_exceeded": ending = .cutOff
            case "refusal": ending = .refused
            default: ending = .other
            }
        } else if provider.offersServiceTiers {
            let reply = try JSONDecoder().decode(ResponsesReply.self, from: data)
            let parts = reply.output.filter { $0.type == "message" }.flatMap { $0.content ?? [] }
            text = parts.filter { $0.type == "output_text" }.compactMap(\.text).joined()
            if parts.contains(where: { $0.type == "refusal" }) || reply.incomplete_details?.reason == "content_filter" {
                ending = .refused
            } else {
                // Incomplete otherwise means the output limit.
                ending = reply.status == "completed" ? .finished : reply.status == "incomplete" ? .cutOff : .other
            }
        } else {
            guard let choice = try JSONDecoder().decode(ChatResponse.self, from: data).choices.first else {
                (text, ending) = ("", .other)
                return
            }
            text = choice.message.content ?? ""
            if choice.message.refusal?.isEmpty == false { ending = .refused } else {
                switch choice.finish_reason {
                case nil: ending = .unstated
                case "stop": ending = .finished
                case "length": ending = .cutOff
                case "content_filter": ending = .refused
                default: ending = .other
                }
            }
        }
    }

    private struct ChatResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { var content: String?; var refusal: String? }
            var message: Message
            var finish_reason: String?
        }
        var choices: [Choice]
    }

    /// Text arrives in `output_text` parts of `message` items, after any `reasoning` items.
    private struct ResponsesReply: Decodable {
        struct Item: Decodable {
            struct Part: Decodable { var type: String; var text: String? }
            var type: String
            var content: [Part]?
        }
        struct Incomplete: Decodable { var reason: String? }
        var status: String?
        var incomplete_details: Incomplete?
        var output: [Item]
    }

    private struct MessagesResponse: Decodable {
        struct Block: Decodable { var type: String; var text: String? }
        var content: [Block]
        var stop_reason: String?
    }
}

/// One request to the Cleanup provider that isn't a cleanup: longer, with the caller's own deadline, and optionally
/// held to a JSON schema. It goes to the same address with the same key, in the provider's own API shape.
public enum RewriteCompletion {
    // Some Chat Completions models reject structured output. Remember just the most recent
    // successful fallback for an hour. The fingerprint covers the account, model, options and
    // schema, before the prompt or transcript is added.
    private static let fallback = Mutex<(scope: SHA256.Digest, until: ContinuousClock.Instant)?>(nil)

    /// Output tokens Anthropic's Messages API is asked for, which requires a number: room for a long answer, and short
    /// enough to arrive in one unstreamed reply.
    static let anthropicMaxTokens = 16_000

    /// `settings` gives the provider, address, model and request options; `effort` is the thinking level sent when
    /// `settings.reasoning` is Automatic. `schema` is a JSON Schema the answer must match, asked for the way the
    /// provider supports. Throws `RewriteFailure`, or `CancellationError` when the task was cancelled. The reply's
    /// `ending` says whether the answer is whole: a cut-off or refused one is returned, not thrown.
    public static func send(system: String, user: String, schema: Data? = nil, schemaName: String = "answer", settings: RewriteSettings,
                            apiKey: String, effort: String? = nil, useCleanupEffort: Bool = false,
                            timeout: TimeInterval, session: URLSession? = nil) async throws -> RewriteReply {
        let provider = settings.provider
        let endpoint = try settings.endpoint()
        func prepare(effort: String?, omitSchema: Bool) throws -> ([String: Any], SHA256.Digest?) {
            var body = try settings.requestParameters(automaticEffort: effort)
            var instructions = system
            var scope: SHA256.Digest?
            if provider == .anthropic, try settings.extraRequestParameters()["max_tokens"] == nil { body["max_tokens"] = anthropicMaxTokens }
            if let schema, let object = try? JSONSerialization.jsonObject(with: schema) {
                if provider == .anthropic {
                    var output = body["output_config"] as? [String: Any] ?? [:]
                    output["format"] = ["type": "json_schema", "schema": object]
                    body["output_config"] = output
                } else if provider.offersServiceTiers {
                    var text = body["text"] as? [String: Any] ?? [:]
                    text["format"] = ["type": "json_schema", "name": schemaName, "strict": true, "schema": object]
                    body["text"] = text
                } else {
                    body["response_format"] = ["type": "json_schema", "json_schema": ["name": schemaName, "strict": true, "schema": object]]
                    let parameters: [Any] = [provider.rawValue, endpoint.absoluteString, apiKey, body]
                    let fingerprint = SHA256.hash(data: try JSONSerialization.data(withJSONObject: parameters, options: .sortedKeys))
                    scope = fingerprint
                    if omitSchema || (fallback.withLock({ $0 }).map { $0.scope == fingerprint && $0.until > .now } ?? false) {
                        body.removeValue(forKey: "response_format")
                    }
                    // Chat Completions servers differ in how much of a schema they hold the model to, and some ignore
                    // it, so the instructions spell the shape out as well.
                    instructions += "\n\nAnswer with one JSON object and nothing else. It must match this JSON Schema:\n" + String(decoding: schema, as: UTF8.self)
                }
            }
            provider.place([["role": "system", "content": instructions], ["role": "user", "content": user]], in: &body)
            return (body, scope)
        }
        var automatic = RewriteEffort(settings)
        var (body, scope) = try prepare(effort: useCleanupEffort ? automatic.value : effort, omitSchema: false)
        let ownSession = session == nil ? RewriteClient.session(timeout: timeout) : nil
        defer { ownSession?.finishTasksAndInvalidate() }
        // ponytail: one unstreamed reply, which a server that closes quiet connections would drop on a long answer;
        // stream it if a provider does that.
        var schemaUnsupported = false
        var cacheSchemaFallback = false
        while true {
            try Task.checkCancellation()
            let request = try RewriteClient.post(body, to: endpoint, provider: provider, apiKey: apiKey, timeout: timeout)
            let data: Data, response: URLResponse
            do { (data, response) = try await (session ?? ownSession!).data(for: request) } catch let error as URLError {
                if error.code == .cancelled || Task.isCancelled { throw CancellationError() }
                throw error.code == .timedOut ? RewriteFailure.timeout : .transport
            }
            guard let response = response as? HTTPURLResponse else { throw RewriteFailure.invalidResponse }
            if (200..<300).contains(response.statusCode) {
                guard let reply = try? RewriteReply(data, provider: provider) else { throw RewriteFailure.invalidResponse }
                if cacheSchemaFallback, let scope, [.finished, .unstated].contains(reply.ending), !reply.text.isEmpty {
                    fallback.withLock { $0 = (scope, .now.advanced(by: .seconds(3600))) }
                }
                return reply
            }
            if useCleanupEffort, automatic.retry(status: response.statusCode, data: data) {
                (body, scope) = try prepare(effort: automatic.value, omitSchema: schemaUnsupported)
                cacheSchemaFallback = schemaUnsupported
                continue
            }
            // A server or model that doesn't take a schema says so at once: ask again with the shape in the
            // instructions alone.
            if [400, 422].contains(response.statusCode), body["response_format"] != nil, let error = RewriteClient.providerError(data),
               error.param == "response_format" || ["response_format", "response format", "json_schema", "json schema", "structured output"]
                .contains(where: error.message.localizedCaseInsensitiveContains) {
                let modelWide = ["does not support", "not supported", "unsupported", "not available"]
                    .contains(where: error.message.localizedCaseInsensitiveContains)
                if modelWide { schemaUnsupported = true }
                cacheSchemaFallback = modelWide
                body.removeValue(forKey: "response_format")
                continue
            }
            throw RewriteClient.failure(status: response.statusCode, data)
        }
    }
}
