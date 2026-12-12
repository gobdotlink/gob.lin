import Foundation

public enum DictationTone: String, CaseIterable, Codable, Sendable, Identifiable {
    case formal, casual, veryCasual

    public static let preferenceKey = "dictationTone"

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .formal: "Formal"
        case .casual: "Casual"
        case .veryCasual: "Very casual"
        }
    }

    public var promptInstruction: String {
        switch self {
        case .formal: "Use sentence capitalization and complete sentence punctuation. Preserve names, acronyms, code, URLs, and preferred spellings."
        case .casual: "Use natural sentence capitalization and lighter punctuation. Omit the final period, but retain meaningful question marks and exclamation marks. Preserve names, acronyms, code, URLs, and preferred spellings."
        case .veryCasual: "Lowercase ordinary sentence starts and omit the final period. Preserve names, acronyms, code, URLs, and preferred spellings; retain question marks and exclamation marks."
        }
    }

    public var preview: String {
        ToneFormatter.format("Please send the update to Maya after we check Postgres.", tone: self, protectedTerms: ["Maya", "Postgres"])
    }
}

public enum ToneFormatter {
    /// `continuesSentence`: the text lands mid-sentence, so an ordinary first word is lowered whatever the tone.
    public static func format(_ input: String, tone: DictationTone, protectedTerms: [String] = [], continuesSentence: Bool = false) -> String {
        formatted(input, tone: tone, protectedTerms: protectedTerms, continuesSentence: continuesSentence).text
    }

    /// The text and whether the tone removed a finished sentence's full stop. A take that leads into existing
    /// text is still mid-sentence, so its full stop must never be restored by the next take.
    public static func formatted(_ input: String, tone: DictationTone, protectedTerms: [String] = [],
                                 continuesSentence: Bool = false, continuesAfterCursor: Bool = false) -> (text: String, removedFullStop: Bool) {
        guard !input.isEmpty else { return (input, false) }
        var text = input
        var protected = protectedRanges(in: text, terms: protectedTerms)
        // A sentence starts the text, follows its end, or starts a line, after any list marker. A lone line starting
        // with "-" is a dash, not a list.
        let opening = text.contains(where: \.isNewline) ? #"^\s*(?:[-*•][ \t]+)?"# : #"^\s*"#
        let regex = try! NSRegularExpression(pattern: #"(?:"# + opening + #"|[.!?]\s+|[\n\r\x{2028}\x{2029}][ \t]*(?:(?:[-*•]|\d+[.)])[ \t]+)?)["'“‘(\[{]?([\p{L}\p{M}][\p{L}\p{M}\p{N}'’]*)"#)
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        let startsWithListItem = text.range(of: #"^\s*(?:[-*•]|\d+[.)])[ \t]"#, options: .regularExpression) != nil
        for match in matches.reversed() {
            let nsrange = match.range(at: 1)
            guard !protected.contains(where: { NSIntersectionRange($0, nsrange).length > 0 }),
                  let range = Range(nsrange, in: text) else { continue }
            let word = String(text[range])
            let lower = word.lowercased()
            let replacement: String
            switch tone {
            case _ where continuesSentence && match.range.location == 0 && !startsWithListItem:
                // "I" and unknown words, which may be names, keep their capital.
                replacement = sentenceWords.contains(lower) && lower != "i" && !lower.hasPrefix("i'") && !lower.hasPrefix("i’") ? lower : word
            case .formal, .casual:
                replacement = capitalizingFirst(word)
            case .veryCasual:
                // Unknown capitalized words may be names; lower only ordinary sentence starts.
                replacement = sentenceWords.contains(lower) ? lower : word
            }
            text.replaceSubrange(range, with: replacement)
        }
        protected = protectedRanges(in: text, terms: protectedTerms)
        if tone != .formal {
            // Semicolons carry a formal cadence; code and URLs remain untouched.
            for index in text.indices.reversed() where text[index] == ";" {
                let range = NSRange(index...index, in: text)
                if !protected.contains(where: { NSIntersectionRange($0, range).length > 0 }) { text.replaceSubrange(index...index, with: ",") }
            }
        }
        guard let last = text.lastIndex(where: { !$0.isWhitespace }) else { return (text, false) }
        var ending = last
        while ending > text.startIndex, #")"'”’]}"#.contains(text[ending]) { ending = text.index(before: ending) }
        let endingRange = NSRange(ending...ending, in: text)
        let lineBreak = text[text.index(after: last)...].contains(where: \.isNewline)
        let needsFullStop = tone == .formal && (!continuesAfterCursor || lineBreak)
        let endingProtection = needsFullStop ? protectedRanges(in: text, terms: [], technicalOnly: true) : protected
        let protectedEnd = endingProtection.contains { NSIntersectionRange($0, endingRange).length > 0 }
        if needsFullStop {
            // List items carry no full stop, so the last one gets none either.
            if !protectedEnd, !endsInListItem(text), !".!?:;".contains(text[ending]), text[ending].isLetter || text[ending].isNumber {
                text.insert(".", at: text.index(after: last))
            }
        } else if text[ending] == ".", !protectedEnd {
            let before = ending > text.startIndex ? text[text.index(before: ending)] : nil
            if let before, !before.isWhitespace, before != "." {
                text.remove(at: ending)
                return (text, !continuesAfterCursor)
            }
        }
        return (text, false)
    }

    /// Whether `text` has more than one line and its last is a list item: "- ", "• ", "* ", "1. " or "1) ".
    static func endsInListItem(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lineBreak = trimmed.lastIndex(where: \.isNewline) else { return false }
        return trimmed[trimmed.index(after: lineBreak)...].range(of: #"^[ \t]*(?:[-*•]|\d+[.)])[ \t]+\S"#, options: .regularExpression) != nil
    }

    /// The last character of `text` that isn't a space or a closing quote or bracket.
    private static func lastSpoken(_ text: String) -> (character: Character, before: Character?)? {
        guard var ending = text.lastIndex(where: { !$0.isWhitespace }) else { return nil }
        while ending > text.startIndex, #")"'”’]}"#.contains(text[ending]) { ending = text.index(before: ending) }
        return (text[ending], ending > text.startIndex ? text[text.index(before: ending)] : nil)
    }

    /// Whether `said` ended a sentence with a full stop that `typed` doesn't have: a casual tone's finished take, whether
    /// `formatted` removed the full stop or cleanup, told to write that tone, had left it out already. The recognizer
    /// ends a finished sentence with one and a take that trails off without, so what was said decides, not who typed it.
    public static func leftOutFullStop(said: String, typed: String, tone: DictationTone) -> Bool {
        guard tone != .formal, let spoken = lastSpoken(said), spoken.character == ".",
              let before = spoken.before, !before.isWhitespace, before != ".",
              let shown = lastSpoken(typed) else { return false }
        return shown.character.isLetter || shown.character.isNumber
    }

    private static func capitalizingFirst(_ text: String) -> String {
        guard let first = text.first else { return text }
        return String(first).uppercased() + text.dropFirst()
    }

    private static func protectedRanges(in text: String, terms: [String], technicalOnly: Bool = false) -> [NSRange] {
        // Keep fenced/inline code, URLs, emails, acronyms, camelCase, and supplied names verbatim.
        var pattern = #"```[\s\S]*?(?:```|$)|`[^`\n]*(?:`|$)|(?i:https?://|www\.)[^\s]+|[\w.+-]+@[\w.-]+\.[\p{L}]{2,}"#
        if !technicalOnly { pattern += #"|\b[\p{Lu}]{2,}[\p{L}\p{N}]*\b|\b[\p{Ll}]+[\p{Lu}][\p{L}\p{N}]*\b|\b(?:(?:\p{Lu}\p{Ll}|\p{L})\.){2,}"# }
        let regex = try! NSRegularExpression(pattern: pattern)
        var ranges = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range)
        for term in terms where !technicalOnly && !term.isEmpty {
            let escaped = NSRegularExpression.escapedPattern(for: term)
            let matcher = try! NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}])" + escaped + "(?![\\p{L}\\p{N}])", options: .caseInsensitive)
            ranges += matcher.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range)
        }
        return ranges
    }

    private static let sentenceWords = Set("""
    a an and are as at be because before but by can could do does for from go have hello hey hi how i if in is it just let lets let's look maybe my no now of oh on once one or our please so some sorry thank thanks that the their then there these they this those to today tomorrow try we well what when where which while who why will with would yes you your
    about after again all also always any anyone anything back both call check come did don't each even every everyone everything feel first get give good great happy here hope i'll i'm i've it's keep know last make more most much must need never new next not okay only other put read really right said same say see send should start still stop sure take tell think too use wait want was were work write
    """.split(whereSeparator: \.isWhitespace).map(String.init))
}
