import Foundation
import GoblinCore

struct CLIProcessingOptions {
    var enabled = false
    var allowRewrite = false
    var tone: DictationTone?
    var dictionaryURL: URL?
    /// Bundle identifier whose app-scoped terms apply; terms for every app always apply.
    var application: String?
    /// Project name whose project-scoped terms apply.
    var project: String?

    mutating func consume(_ arguments: [String], index: inout Int) throws -> Bool {
        switch arguments[index] {
        case "--process": enabled = true; index += 1
        case "--rewrite": enabled = true; allowRewrite = true; index += 1
        case "--tone":
            guard index + 1 < arguments.count, let value = DictationTone(rawValue: arguments[index + 1]) else {
                throw CommandError.usage("--tone requires formal, casual, or veryCasual")
            }
            enabled = true; tone = value; index += 2
        case "--dictionary":
            guard index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") else {
                throw CommandError.usage("--dictionary requires a JSON dictionary path")
            }
            guard FileManager.default.fileExists(atPath: arguments[index + 1]) else {
                throw CommandError.usage("--dictionary file not found: \(arguments[index + 1])")
            }
            enabled = true; dictionaryURL = URL(fileURLWithPath: arguments[index + 1]); index += 2
        case "--app":
            guard index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--"), application == nil else {
                throw CommandError.usage("--app requires one application bundle identifier")
            }
            enabled = true; application = arguments[index + 1]; index += 2
        case "--project":
            guard index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--"), project == nil else {
                throw CommandError.usage("--project requires one project name")
            }
            enabled = true; project = arguments[index + 1]; index += 2
        default: return false
        }
        return true
    }
}

struct CLIProcessingConfiguration: Sendable {
    var entries: [DictionaryEntry]
    var tone: DictationTone
    var rewrite: RewriteSettings
    var apiKey: String
    /// The Everywhere profile's, when it has one: the command line dictates into no app.
    var customPrompt: String?
    var formatsTone = true

    private static func preferences() -> UserDefaults {
        UserDefaults(suiteName: GoblinMetadata.bundleIdentifier) ?? .standard
    }

    init(options: CLIProcessingOptions) throws {
        let defaults = Self.preferences()
        entries = try (options.dictionaryURL.map(DictionaryRepository.init(url:)) ?? .applicationDefault).load()
            .active(in: DictionaryScope(application: options.application, project: options.project))
        let everywhere = CleanupProfileStore.load(defaults: defaults).everywhere
        tone = options.tone ?? everywhere.tone
        rewrite = everywhere.applied(to: RewriteSettingsStore.load(defaults: defaults))
        customPrompt = everywhere.prompt
        // A tone asked for on the command line is always applied.
        formatsTone = options.tone != nil || everywhere.formatsTone
        apiKey = ""
        if options.allowRewrite {
            guard rewrite.enabled, rewrite.cleanup != .none else {
                throw RewriteFailure.configuration("Enable and configure AI cleanup in gob.lin Settings before using --rewrite.")
            }
            apiKey = try Self.loadKey(for: rewrite, defaults: defaults)
        } else { rewrite.enabled = false }
    }

    func process(_ raw: String, using processor: TranscriptPostprocessor, context: DictationContext? = nil,
                 saved: Bool = false) async throws -> TranscriptProcessingResult {
        @Sendable func allowed() -> Bool {
            guard rewrite.enabled, context != nil else { return true }
            let defaults = Self.preferences()
            let current = CleanupProfileStore.load(defaults: defaults).everywhere.applied(to: RewriteSettingsStore.load(defaults: defaults))
            return current.cleanup != .none && current.authorizesContext(for: rewrite, saved: saved)
        }
        let revoked = CommandError.usage("Screen context permission changed. Stopping this batch.")
        guard allowed() else { throw revoked }
        let result = await processor.process(raw, dictionaryEntries: entries, tone: tone, rewriteSettings: rewrite, apiKey: apiKey,
                                             context: context, customPrompt: customPrompt, formatsTone: formatsTone, allowsContext: allowed)
        if result.warning != nil, !allowed() { throw revoked }
        return result
    }

    /// Keep screen text in a separate input file. Neither replay nor rewrite-eval copies it into its output.
    func contexts(at path: String?) throws -> [String: DictationContext] {
        guard let path else { return [:] }
        guard !rewrite.enabled || rewrite.usesScreenContext else {
            throw CommandError.usage("Turn on “Send text near the cursor” for this provider before using --context with AI cleanup.")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        guard let clips = try? JSONDecoder().decode([String: [String: String]].self, from: data), !clips.isEmpty else {
            throw CommandError.usage("--context requires a JSON object mapping clip IDs to screen context objects.")
        }
        return try clips.mapValues { fields in
            guard let context = DictationContext(promptFields: fields) else {
                throw CommandError.usage("Invalid screen context. Use app, window_title, text_before_cursor, selected_text, text_after_cursor or nearby_text.")
            }
            return context
        }
    }

    private static func loadKey(for settings: RewriteSettings, defaults: UserDefaults) throws -> String {
        guard !settings.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RewriteFailure.configuration("Enter a provider model before enabling AI cleanup.")
        }
        return try RewriteKeyStore.load(for: settings, defaults: defaults)
    }
}
