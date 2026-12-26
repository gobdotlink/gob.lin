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
        // Changing case below doesn't change which terms can be in the text, so both passes share these.
        let matchers = termMatchers(for: protectedTerms, in: text)
        var protected = protectedRanges(in: text, terms: matchers)
        // A sentence starts the text, follows its end, or starts a line, after any list marker. A lone line starting
        // with "-" is a dash, not a list.
        let regex = text.contains(where: \.isNewline) ? sentenceStartInLines : sentenceStart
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
        protected = protectedRanges(in: text, terms: matchers)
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
        let endingProtection = needsFullStop ? ranges(of: technical, in: text) : protected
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

    // Compiled once: this runs on every dictation, between the transcript and the paste.
    private static let sentenceStart = sentenceStartPattern(opening: #"^\s*"#)
    private static let sentenceStartInLines = sentenceStartPattern(opening: #"^\s*(?:[-*•][ \t]+)?"#)

    private static func sentenceStartPattern(opening: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: #"(?:"# + opening + #"|[.!?]\s+|[\n\r\x{2028}\x{2029}][ \t]*(?:(?:[-*•]|\d+[.)])[ \t]+)?)["'“‘(\[{]?([\p{L}\p{M}][\p{L}\p{M}\p{N}'’]*)"#)
    }

    // Keep fenced/inline code, URLs, emails, acronyms, camelCase, and supplied names verbatim. An email is tried only
    // where its first part can start, or right after another match: trying it at every letter takes seconds on long
    // text without spaces, such as Thai or Chinese.
    private static let technicalPattern = #"```[\s\S]*?(?:```|$)|`[^`\n]*(?:`|$)|(?i:https?://|www\.)[^\s]+|(?:(?<![\w.+-])|\G)[\w.+-]+@[\w.-]+\.[\p{L}]{2,}"#
    private static let technical = try! NSRegularExpression(pattern: technicalPattern)
    private static let technicalOrName = try! NSRegularExpression(pattern: technicalPattern
        + #"|\b[\p{Lu}]{2,}[\p{L}\p{N}]*\b|\b[\p{Ll}]+[\p{Lu}][\p{L}\p{N}]*\b|\b(?:(?:\p{Lu}\p{Ll}|\p{L})\.){2,}"#)

    private static func protectedRanges(in text: String, terms: [NSRegularExpression]) -> [NSRange] {
        ranges(of: technicalOrName, in: text) + terms.flatMap { ranges(of: $0, in: text) }
    }

    private static func ranges(of regex: NSRegularExpression, in text: String) -> [NSRange] {
        regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range)
    }

    /// Patterns for the terms `text` may contain. Compiling one costs far more than ruling its term out.
    private static func termMatchers(for terms: [String], in text: String) -> [NSRegularExpression] {
        guard !terms.isEmpty else { return [] }
        let folded = caseFolded(text)
        return terms.filter { !$0.isEmpty && contains(folded, caseFolded($0)) }.map {
            try! NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: $0) + "(?![\\p{L}\\p{N}])", options: .caseInsensitive)
        }
    }

    /// Equal for any two texts a case-insensitive pattern treats as equal, so a term whose folded bytes aren't in the
    /// folded text can't match: "ẞ", "ß" and "ss" all give "SS". Scalar by scalar, unlike comparing strings, so accents
    /// written as one character or two stay different, as they do to the pattern.
    static func caseFolded(_ text: String) -> [UInt8] { Array(text.lowercased().uppercased().utf8) }

    private static func contains(_ text: [UInt8], _ term: [UInt8]) -> Bool {
        guard term.count <= text.count else { return false }
        return text.withUnsafeBufferPointer { text in
            term.withUnsafeBufferPointer { term in
                (0...(text.count - term.count)).contains { start in
                    text[start] == term[0] && (1..<term.count).allSatisfy { text[start + $0] == term[$0] }
                }
            }
        }
    }

    private static let sentenceWords = Set("""
    a an and are as at be because before but by can could do does for from go have hello hey hi how i if in is it just let lets let's look maybe my no now of oh on once one or our please so some sorry thank thanks that the their then there these they this those to today tomorrow try we well what when where which while who why will with would yes you your
    about after again all also always any anyone anything back both call check come did don't each even every everyone everything feel first get give good great happy here hope i'll i'm i've it's keep know last make more most much must need never new next not okay only other put read really right said same say see send should start still stop sure take tell think too use wait want was were work write
    """.split(whereSeparator: \.isWhitespace).map(String.init))
}
