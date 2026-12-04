import Foundation
import GoblinCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Notes written over the Cleanup provider's HTTPS API, with the key the person already saved for Cleanup: how a
/// device without command-line tools writes them. One request per meeting, the whole transcript in it, sent to the
/// address Cleanup uses and nowhere else.
public enum MeetingNotesAPI {
    /// Preference holding the notes model chosen for each provider.
    public static let modelsKey = "meetings.notes.apiModels"

    /// The model the person chose for notes with this Cleanup provider; nil while notes use Cleanup's own model, which
    /// is picked for speed. Kept per provider (per address for Custom), as keys are, so one provider's model is never
    /// sent to another.
    public static func model(for cleanup: RewriteSettings, defaults: UserDefaults = .standard) -> String? {
        guard let account = try? RewriteKeyStore.account(cleanup) else { return nil }
        return (defaults.dictionary(forKey: modelsKey) as? [String: String])?[account]
    }

    /// Nil or empty goes back to Cleanup's model.
    public static func setModel(_ model: String?, for cleanup: RewriteSettings, defaults: UserDefaults = .standard) {
        guard let account = try? RewriteKeyStore.account(cleanup) else { return }
        var models = defaults.dictionary(forKey: modelsKey) as? [String: String] ?? [:]
        let model = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        models[account] = model.isEmpty ? nil : model
        defaults.set(models, forKey: modelsKey)
    }

    /// Why these Cleanup settings can't write notes, in words that say what to do; nil when they can. Cleanup itself
    /// needn't be turned on: a cloud provider with a model and a key is enough.
    public static func problem(_ cleanup: RewriteSettings, hasKey: Bool, defaults: UserDefaults = .standard) -> String? {
        var settings = cleanup
        if let model = model(for: cleanup, defaults: defaults) { settings.model = model }
        return blocker(settings, hasKey: hasKey)
    }

    /// What to write a meeting's notes with over the API: the notes model chosen for this provider, else Cleanup's.
    /// `effort` nil is the model's own thinking level.
    public static func settings(_ cleanup: RewriteSettings, effort: String? = nil, template: NotesTemplate = .auto, style: NotesStyle = .concise,
                                ask: String? = nil, defaults: UserDefaults = .standard) -> NotesSettings {
        // `tool` has to hold one; nothing reads it once `api` is set.
        var settings = NotesSettings(tool: .codex, model: model(for: cleanup, defaults: defaults) ?? cleanup.model, effort: effort,
                                     template: template, style: style, ask: ask)
        settings.api = cleanup.provider
        return settings
    }

    /// The runner for a provider and its key. The request's own model, thinking level and timeout are used; the
    /// provider, address and extra request options are Cleanup's. Throws `NotesAPIError`, `MeetingNotesError
    /// .unreadableAnswer`, or `CancellationError`.
    public static func runner(_ cleanup: RewriteSettings, apiKey: String, session: URLSession? = nil) -> NotesModelRunner {
        { request in
            var settings = cleanup
            if let model = request.model { settings.model = model }
            if let problem = blocker(settings, hasKey: !apiKey.isEmpty) { throw NotesAPIError.unavailable(problem) }
            // Cleanup's sampling, thinking and paid speed are chosen for a four-second rewrite. Notes take the model's
            // own sampling at standard speed, and their thinking level from the notes settings.
            settings.temperature = nil
            settings.serviceTier = nil
            settings.reasoning = request.effort == nil ? .providerDefault : .automatic
            let provider = name(settings)
            guard await request.proceed() else { throw CancellationError() }
            // ponytail: no images, since an iPhone's recordings have no shared screens; send `request.images` as image
            // parts after the input once a device that records screens writes notes this way.
            let reply: RewriteReply
            do {
                reply = try await RewriteCompletion.send(system: request.instructions, user: request.input, schema: request.schema,
                                                         schemaName: "meeting_notes", settings: settings, apiKey: apiKey,
                                                         effort: request.effort, timeout: request.timeout, session: session)
            } catch let failure as RewriteFailure {
                throw error(for: failure, provider: provider, model: settings.model)
            }
            switch reply.ending {
            case .cutOff: throw NotesAPIError.cutOff(model: settings.model)
            case .refused: throw NotesAPIError.declined(provider)
            case .finished, .unstated, .other: break
            }
            // Thinking some open models write ahead of their answer, which can hold braces of its own.
            let answer = reply.text.replacingOccurrences(of: "(?s)^\\s*<think>.*?</think>", with: "", options: .regularExpression)
            guard let data = MeetingNotesJSON.object(in: answer) else { throw MeetingNotesError.unreadableAnswer }
            return data
        }
    }

    /// `settings` with the model notes would be written with.
    static func blocker(_ settings: RewriteSettings, hasKey: Bool) -> String? {
        let elsewhere = " Choose a cloud provider in Cleanup and add its key, and I'll write notes with it."
        if settings.provider.runsOnDevice { return "Apple Intelligence can't read a whole meeting at once." + elsewhere }
        if settings.provider == .local { return "I can't write notes with a local model yet." + elsewhere }
        let endpoint: URL
        do { endpoint = try settings.endpoint() } catch { return error.localizedDescription }
        if settings.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Choose a model in Cleanup, and I'll write notes with it." }
        if !hasKey, !isLocalHost(endpoint.host) { return "Add your \(name(settings)) key in Cleanup, and I'll write notes with it." }
        return nil
    }

    /// Who the transcript goes to: the provider, or for Custom the server's host.
    static func name(_ settings: RewriteSettings) -> String {
        settings.provider == .custom ? (try? settings.endpoint().host) ?? "your server" : settings.provider.title
    }

    static func error(for failure: RewriteFailure, provider: String, model: String) -> Error {
        let status: Int, said: String?
        switch failure {
        case .configuration(let message): return NotesAPIError.unavailable(message)
        case .timeout: return NotesAPIError.timedOut(provider)
        case .transport: return NotesAPIError.unreachable(provider)
        case .invalidResponse: return MeetingNotesError.unreadableAnswer
        case .httpStatus(let code): (status, said) = (code, nil)
        // The provider's own reason, which names a limit or a refused option and never quotes the transcript back.
        case .rejected(let code, let message): (status, said) = (code, String(message.prefix(240)))
        }
        let tooLong = ["context length", "context window", "context_length", "too long", "too many tokens", "token limit", "exceeds the maximum"]
        if status == 413 || status == 400 && tooLong.contains(where: { said?.localizedCaseInsensitiveContains($0) == true }) {
            return NotesAPIError.tooLong(model: model)
        }
        switch status {
        case 401, 403: return NotesAPIError.keyRefused(provider, said)
        case 429: return NotesAPIError.limited(provider, said)
        default: return NotesAPIError.answered(provider, status, said)
        }
    }
}

/// Why a provider's API didn't write the notes, in the words Cleanup uses on the iPhone. Never holds the transcript
/// or the key.
public enum NotesAPIError: Error, LocalizedError, Equatable {
    /// These Cleanup settings can't write notes; the message says what to do. See `MeetingNotesAPI.problem`.
    case unavailable(String)
    case unreachable(String)
    /// 401 or 403, with the provider's own reason when it gave one: it can be the model or the region, not the key.
    case keyRefused(String, String?)
    /// Rate or spending limits, with the provider's own reason when it gave one.
    case limited(String, String?)
    /// Any other HTTP error, with the provider's own reason when it gave one.
    case answered(String, Int, String?)
    case timedOut(String)
    /// The meeting is more than the model reads in one request.
    case tooLong(model: String)
    /// The answer ran into the model's output limit.
    case cutOff(model: String)
    case declined(String)

    public var errorDescription: String? {
        func with(_ said: String?) -> String { said.map { " It said: \($0)" } ?? "" }
        switch self {
        case .unavailable(let message): return message
        case .unreachable(let provider): return "I couldn't reach \(provider). Check your connection and try again."
        case .keyRefused(let provider, let said): return "\(provider) didn't take your key. Check it in Cleanup, then try again." + with(said)
        case .limited(let provider, let said): return "\(provider) is limiting your key." + with(said)
        case .answered(let provider, let status, let said): return "\(provider) answered with error \(status)." + with(said)
        case .timedOut(let provider): return "\(provider) took too long to answer."
        case .tooLong(let model): return "This meeting is too long for \(model) to read in one go. Choose a notes model that reads more."
        case .cutOff(let model): return "The notes came back cut off: they ran past what \(model) writes in one answer. Try again, or choose another notes model."
        case .declined(let provider): return "\(provider) declined to write notes for this meeting."
        }
    }
}

extension RewriteProvider {
    /// "the OpenAI API": who wrote notes that went over a provider's API.
    var notesSource: String { self == .custom ? "a custom provider" : "the \(title) API" }
}

extension MeetingNotes.Provenance {
    /// Who wrote the notes, for a byline: "Codex", or "the OpenAI API".
    public var source: String {
        if let api { return RewriteProvider(rawValue: api)?.notesSource ?? "a provider's API" }
        return tool?.title ?? "another tool"
    }
}
