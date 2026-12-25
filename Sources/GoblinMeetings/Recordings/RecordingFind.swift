import Foundation

/// Finds words in one recording, both said and shown: the transcript's paragraphs and the text read off its pictures.
public enum RecordingFind {
    public struct Match: Sendable, Equatable, Identifiable {
        public enum Place: Sendable, Equatable {
            case said(turn: UUID)
            /// On a picture, during one of its visits; `of` is how many it had.
            case shown(moment: Int, visit: Int, of: Int)
        }

        /// Its place among the matches, 0, 1, 2…
        public var id: Int
        public var place: Place
        /// When it was said or came on screen. A paragraph's start when the engine gave no word times.
        public var at: Double
        /// The words around it, cut at word boundaries: before, the match as written, after.
        public var before: String
        public var hit: String
        public var after: String
    }

    /// Every match in time order. Case, accents and line breaks don't matter.
    public static func matches(_ query: String, turns: [TranscriptTurn], moments: [RecordingMoment]) -> [Match] {
        let query = flat(query)
        guard !query.isEmpty else { return [] }
        var found: [Match] = []
        func add(_ place: Match.Place, _ at: Double, _ text: String, _ range: Range<String.Index>) {
            let (before, after) = context(text, range)
            found.append(Match(id: 0, place: place, at: at, before: before, hit: String(text[range]), after: after))
        }
        for turn in turns {
            let text = flat(turn.text)
            lazy var words = text.split(separator: " ")
            var rest = text.startIndex..<text.endIndex
            while let range = text.range(of: query, options: options, range: rest) {
                add(.said(turn: turn.id), time(of: range.lowerBound, in: words, turn), text, range)
                rest = range.upperBound..<text.endIndex
            }
        }
        for moment in moments {
            guard let text = moment.text.map(flat), let range = text.range(of: query, options: options) else { continue }
            // Once a visit, however often the picture says it: each visit is somewhere to go.
            for (visit, span) in moment.spans.enumerated() {
                add(.shown(moment: moment.id, visit: visit + 1, of: moment.spans.count), span.start, text, range)
            }
        }
        found.sort { $0.at < $1.at }
        for index in found.indices { found[index].id = index }
        return found
    }

    private static let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    private static func flat(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    /// The word's own time, when the engine timed the words and they still line up with the text.
    private static func time(of index: String.Index, in words: [Substring], _ turn: TranscriptTurn) -> Double {
        guard words.count == turn.words.count, let word = words.lastIndex(where: { $0.startIndex <= index }) else { return turn.start }
        return turn.words[word].start
    }

    private static func context(_ text: String, _ range: Range<String.Index>, reach: Int = 48) -> (String, String) {
        let start = text.index(range.lowerBound, offsetBy: -reach, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: reach, limitedBy: text.endIndex) ?? text.endIndex
        var before = String(text[start..<range.lowerBound]), after = String(text[range.upperBound..<end])
        if start > text.startIndex, let space = before.firstIndex(of: " ") { before = "…" + before[before.index(after: space)...] }
        if end < text.endIndex, let space = after.lastIndex(of: " ") { after = after[..<space] + "…" }
        return (before, after)
    }
}
