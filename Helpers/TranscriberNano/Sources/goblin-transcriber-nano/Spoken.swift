import Foundation

/// A word with the space before it, and from which second to which it is said.
struct Spoken: Encodable, Equatable {
    var text: String
    var start, end: Double
}

extension Spoken {
    /// All of `text` as timed words. The engine leaves out of `timed` what it can't time: punctuation that stands alone, all
    /// of it in Chinese and Japanese, and now and then a word. Punctuation goes with the word before it. A word gets the time
    /// between its neighbours, and `guessed` counts those. Joined together the words are `text` again.
    static func words(of text: String, timed: [Spoken], in range: ClosedRange<Double>) -> (words: [Spoken], guessed: Int) {
        var out: [Spoken] = [], waiting: [String] = [], opening = "", guessed = 0
        /// Gives the waiting words what lies between the last one and `end`.
        func place(before end: Double) {
            let start = out.last?.end ?? range.lowerBound, step = max(0, end - start) / Double(max(1, waiting.count))
            for (i, word) in waiting.enumerated() { out.append(Spoken(text: word, start: start + Double(i) * step, end: start + Double(i + 1) * step)) }
            guessed += waiting.count
            waiting = []
        }
        for piece in pieces(of: text, timed) {
            if let time = piece.time {
                place(before: time.start)
                out.append(Spoken(text: opening + piece.text, start: time.start, end: max(time.start, time.end)))
                opening = ""
            } else if piece.text.contains(where: { $0.isLetter || $0.isNumber }) {
                waiting += untimedWords(in: opening + piece.text)
                opening = ""
            } else if !opening.isEmpty || piece.opens || (waiting.isEmpty && out.isEmpty) {
                opening += piece.text
            } else if waiting.isEmpty {
                out[out.count - 1].text += piece.text
            } else {
                waiting[waiting.count - 1] += piece.text
            }
        }
        place(before: range.upperBound)
        if !opening.isEmpty, !out.isEmpty { out[out.count - 1].text += opening }
        return (out, guessed)
    }

    /// An untimed stretch can have many words without spaces. Cut at word starts so nothing between them disappears.
    private static func untimedWords(in text: String) -> [String] {
        var words: [String] = [], start = text.startIndex, first = true
        text.enumerateSubstrings(in: start..<text.endIndex, options: [.byWords, .substringNotRequired]) { _, range, _, _ in
            if first { first = false; return }
            words.append(String(text[start..<range.lowerBound]))
            start = range.lowerBound
        }
        words.append(String(text[start...]))
        return words
    }

    private struct Piece {
        var text: String
        var time: Spoken?
        /// It belongs to what follows, such as a bracket.
        var opens: Bool { text.last.map { "([{«“‘「『（【《〈¿¡".contains($0) || $0.isWhitespace } ?? false }
    }

    /// `text` in order, cut into the timed words and what lies between them.
    private static func pieces(of text: String, _ timed: [Spoken]) -> [Piece] {
        // With spaces, the engine times what stands between two of them, after making its characters plain.
        var plain: [Piece] = [], next = 0
        for word in split(text) {
            let fits = next < timed.count && word.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCompatibilityMapping == timed[next].text
            plain.append(Piece(text: word, time: fits ? timed[next] : nil))
            if fits { next += 1 }
        }
        if next == timed.count { return plain }
        // Without, one or a few characters at a time.
        var all: [Piece] = [], rest = text[...]
        for word in timed {
            guard let found = rest.range(of: word.text, options: .literal) else { continue }
            var between = rest[..<found.lowerBound], before = ""
            while let last = between.last, last.isWhitespace { before = String(last) + before; between.removeLast() }
            all += split(String(between)).map { Piece(text: $0) }
            all.append(Piece(text: before + word.text, time: word))
            rest = rest[found.upperBound...]
        }
        return all + split(String(rest)).map { Piece(text: $0) }
    }

    /// The words of `text`, each with the space before it.
    private static func split(_ text: String) -> [String] {
        var all: [String] = [], last: Character = " "
        for character in text {
            if all.isEmpty || (character.isWhitespace && !last.isWhitespace) { all.append("") }
            all[all.count - 1].append(character)
            last = character
        }
        return all
    }
}
