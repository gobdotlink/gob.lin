import Foundation

public struct TranscriptProcessingResult: Sendable {
    public private(set) var rawText: String
    public fileprivate(set) var systemPromptDigest: Data?
    fileprivate var tonePass: TonePass?

    public func withFinalTranscript(_ text: String) -> Self {
        var copy = self
        copy.rawText = text
        if var pass = copy.tonePass, pass.said != nil, pass.said != text {
            pass.said = text
            copy.tonePass = pass
            if let followed = pass.followed {
                copy.removedFullStop = pass.formatterRemovedFullStop || (!followed && ToneFormatter.leftOutFullStop(
                    said: text, typed: copy.finalText, tone: tone))
            }
        }
        return copy
    }

    /// Reuse the provider output if the destination changed during Cleanup.
    public func fitting(_ context: DictationContext?) -> Self {
        guard let tonePass else { return self }
        var copy = self
        let output = tonePass.output
        let continues = context.map { $0.continuesSentence || $0.joinsPreviousTake(output) } ?? false
        let followed = context?.continuesAfterCursor == true
        copy.restoresFullStop = context.map { $0.restoresFullStop && !$0.joinsPreviousTake(output) } ?? false
        // The common case at paste time is the same sentence. Avoid a second pass over the dictionary.
        if tonePass.continues == continues, tonePass.followed == followed { return copy }
        copy.applyTonePass(continues: continues, followed: followed)
        return copy
    }

    private mutating func applyTonePass(continues: Bool, followed: Bool) {
        guard let tonePass else { return }
        let formatted = ToneFormatter.formatted(tonePass.output, tone: tone, protectedTerms: tonePass.preferred,
                                                continuesSentence: continues, continuesAfterCursor: followed)
        self.tonePass?.continues = continues
        self.tonePass?.followed = followed
        self.tonePass?.formatterRemovedFullStop = formatted.removedFullStop
        finalText = formatted.text
        removedFullStop = formatted.removedFullStop || (!followed && tonePass.said.map {
            ToneFormatter.leftOutFullStop(said: $0, typed: formatted.text, tone: tone)
        } == true)
    }

    public private(set) var finalText: String
    public let tone: DictationTone
    public let polished: Bool
    public let warning: DiagnosticFailure?
    public fileprivate(set) var timings: DictationTimings
    public let screenContext: HistoryScreenContext?
    /// The take ended a finished sentence whose full stop isn't in `finalText`: the tone removed it here, or cleanup,
    /// told to write that tone, left it out.
    public private(set) var removedFullStop: Bool
    /// `finalText` starts the sentence after gob.lin's previous take, which lost its full stop to the tone and still ends
    /// the field: insertion types that full stop back first. It is never part of `finalText`, so History, the last
    /// transcript and the edit watch keep what was dictated.
    public private(set) var restoresFullStop: Bool

    /// A successful cleanup can remove every hesitation sound without producing
    /// an insertion. Keep this distinct from missing ASR output or a failed rewrite.
    public var intentionallyEmpty: Bool {
        polished && warning == nil && !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public init(rawText: String, finalText: String, tone: DictationTone, polished: Bool,
                warning: DiagnosticFailure? = nil, timings: DictationTimings = DictationTimings(),
                removedFullStop: Bool = false, restoresFullStop: Bool = false, screenContext: HistoryScreenContext? = nil) {
        self.rawText = rawText; self.finalText = finalText; self.tone = tone
        self.polished = polished; self.warning = warning; self.timings = timings
        self.removedFullStop = removedFullStop; self.restoresFullStop = restoresFullStop
        self.screenContext = screenContext
    }
}

fileprivate struct TonePass: Sendable {
    let output: String
    let preferred: [String]
    var said: String?
    var continues: Bool?
    var followed: Bool?
    var formatterRemovedFullStop = false
}

/// How the draft transcript a cleanup started from compares with the final transcript.
public enum DraftTranscriptMatch: Sendable, Equatable {
    case same, sameIgnoringCaseAndPunctuation, different

    public init(draft: String, final: String) {
        let draftWords = draft.split(whereSeparator: \.isWhitespace), finalWords = final.split(whereSeparator: \.isWhitespace)
        if draftWords == finalWords { self = .same; return }
        // Only sentence punctuation at a word's edges, which cleanup sets itself; signs, symbols and standalone
        // literal dots change meaning ("-5", "$50", "50%", "C++", "git add .").
        let plain = { (words: [Substring]) in
            words.compactMap { word -> String? in
                if word == "." { return "." }
                let trimmed = word.lowercased().trimmingCharacters(in: Self.sentencePunctuation)
                return trimmed.isEmpty ? nil : trimmed
            }
        }
        self = plain(draftWords) == plain(finalWords) ? .sameIgnoringCaseAndPunctuation : .different
    }

    private static let sentencePunctuation = CharacterSet(charactersIn: ".,!?;:…\"“”‘’'¡¿")

    /// Whether the draft's processing stands for the final transcript. Processing reads words, so the same words
    /// give the same result. Words differing only in case or edge punctuation qualify once AI cleanup polished
    /// them, because that cleanup sets case and punctuation itself.
    public func keeps(_ result: TranscriptProcessingResult) -> Bool {
        guard result.warning == nil else { return false }
        switch self {
        case .same: return true
        case .sameIgnoringCaseAndPunctuation: return result.polished
        case .different: return false
        }
    }

    /// When the provider itself failed on the draft's words (deadline, connection or HTTP status), the final
    /// transcript's raw-text fallback, as one attempt on it would have produced. A second full deadline would only
    /// delay it. Nil when the final transcript deserves its own attempt.
    public func providerFallback(_ result: TranscriptProcessingResult, final: String) -> TranscriptProcessingResult? {
        guard self != .different, let warning = result.warning, Self.isProviderFailure(warning) else { return nil }
        return TranscriptProcessingResult(rawText: final, finalText: final, tone: result.tone, polished: false, warning: warning,
                                          timings: result.timings, screenContext: result.screenContext)
    }

    private static func isProviderFailure(_ warning: DiagnosticFailure) -> Bool {
        switch warning {
        case .rewriteTimeout, .rewriteTransport, .rewriteHTTPStatus: true
        default: false
        }
    }
}

/// Shared by the app and CLI; credentials are supplied by their platform shells.
public actor TranscriptPostprocessor {
    private let rewriteClient: RewriteClient

    public init(rewriteClient: RewriteClient = RewriteClient()) { self.rewriteClient = rewriteClient }

    /// Opens the cleanup provider's connection ahead of `process`; see `RewriteClient.prewarm`.
    public func prewarm(_ settings: RewriteSettings, probe: RewriteProbe) async { await rewriteClient.prewarm(settings, probe: probe) }

    /// `context` fits the text to where it lands. It leaves the Mac only when the settings allow it for their provider.
    /// `customPrompt` replaces gob.lin's cleanup instructions; `formatsTone: false` then types cleanup's text as written,
    /// without the tone's own pass. `probe` is the dictation's that `prewarm` was called with; nil for any other text.
    public func process(_ rawText: String, dictionaryEntries: [DictionaryEntry], tone: DictationTone,
                        rewriteSettings: RewriteSettings, apiKey: String = "", context: DictationContext? = nil,
                        customPrompt: String? = nil, formatsTone: Bool = true, probe: RewriteProbe? = nil,
                        allowsContext: (@Sendable () -> Bool)? = nil) async -> TranscriptProcessingResult {
        let start = ContinuousClock.now
        var digest: Data?
        var delivery = HistoryScreenContext.Delivery.local
        func result(_ final: String, polished: Bool = false, warning: DiagnosticFailure? = nil,
                    pass: TonePass? = nil, restoresFullStop: Bool = false) -> TranscriptProcessingResult {
            var processed = TranscriptProcessingResult(rawText: rawText, finalText: final, tone: tone, polished: polished, warning: warning,
                restoresFullStop: restoresFullStop,
                screenContext: HistoryScreenContext(context, settings: rewriteSettings, delivery: delivery))
            processed.systemPromptDigest = digest
            processed.tonePass = pass
            processed = processed.fitting(context)
            let elapsed = start.duration(to: .now).components
            processed.timings.rewriteMilliseconds = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
            return processed
        }
        let entries: [DictionaryEntry]
        do { entries = try DictionaryRepository.validated(dictionaryEntries) }
        catch { return result(rawText, warning: .dictionaryUnavailable) }
        let corrected = DictionaryCorrector.correct(rawText, entries: entries, allowFuzzy: false).text
        let preferred = entries.map(\.spelling)
        func restores(_ text: String) -> Bool { context.map { $0.restoresFullStop && !$0.joinsPreviousTake(text) } ?? false }
        if rewriteSettings.enabled && rewriteSettings.cleanup != .none {
            // Callers pass the active terms most important first; the prompt gets the same limit as recognition.
            let rewritten = await rewriteClient.rewrite(corrected, settings: rewriteSettings, apiKey: apiKey, tone: tone,
                                                        preferredSpellings: Array(preferred.prefix(DictionaryScope.activeLimit)), context: context,
                                                        customPrompt: customPrompt, probe: probe, allowsContext: allowsContext)
            digest = rewritten.systemPromptDigest
            delivery = rewritten.contextDelivery
            if let failure = rewritten.failure {
                // A failed rewrite must recover the original ASR output, before dictionary or tone edits.
                return result(rawText, warning: .rewrite(failure))
            }
            // Cleanup may lower a first word to fit the previous take. The tone pass gives a new sentence its capital back.
            let output = rewritten.outputText
            guard formatsTone else {
                return result(output, polished: rewritten.wasRewritten, restoresFullStop: restores(output))
            }
            return result(output, polished: rewritten.wasRewritten, pass: TonePass(output: output, preferred: preferred, said: corrected))
        }
        return result(corrected, pass: TonePass(output: corrected, preferred: preferred, said: nil))
    }
}
