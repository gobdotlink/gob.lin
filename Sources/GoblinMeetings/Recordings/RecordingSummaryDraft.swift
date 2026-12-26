import Foundation

/// One answer from the notes model after its references and quotations were checked: a section's write-up, or the
/// whole recording's.
struct RecordingSummaryDraft: Sendable, Equatable {
    var title: String?
    var overview: String
    var keyPoints: [RecordingSummary.Point]
    var chapters: [RecordingSummary.Chapter]
    var format: RecordingFormat? = nil
    var topics: [String] = []
}

/// Turns the model's answers into drafts. A reference becomes a time only when it names a line or a picture the model
/// was given for that section; quotation marks stay only around words that are really in the recording.
struct RecordingSummaryReader: Sendable {
    static let picturesPerChapter = 3

    private let material: RecordingMaterial
    /// The transcript, then each picture's text, as `Self.letters` compares them.
    private let quotable: [String]

    init(_ material: RecordingMaterial) {
        self.material = material
        quotable = [Self.letters(material.lines.map(\.text).joined())] + material.pictures.map { Self.letters($0.text ?? "") }
    }

    // MARK: A section

    private struct Answer: Decodable {
        struct Point: Decodable { var text: String; var line: Int?; var picture: String? }
        struct Chapter: Decodable { var title: String; var line: Int?; var picture: String?; var points: [Point]; var pictures: [String]? }
        var title: String?
        var overview: String
        var keyPoints: [Point]
        var chapters: [Chapter]
        var format: String?
        var topics: [String]?
    }

    func draft(from data: Data, section: RecordingMaterial.Section, attached: Set<Int>) throws -> RecordingSummaryDraft {
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { throw MeetingNotesError.unreadableAnswer }
        let lines = Dictionary(material.lines.filter { section.owns($0.start) }.map { ($0.number, $0.start) }, uniquingKeysWith: { first, _ in first })
        let listed = Set(material.pictures.filter { attached.contains($0.id) || !RecordingMaterial.text($0).isEmpty }.map(\.id))
        let visits = Dictionary(grouping: material.visits(in: section).filter { listed.contains($0.picture) }, by: \.picture)

        // "F7.2", or "[F7]". A time it wasn't on screen here means the first time it was.
        func visit(_ reference: String?) -> RecordingMaterial.Visit? {
            guard let match = reference?.wholeMatch(of: /\s*\[?F?(\d+)(?:\.(\d+))?\]?\s*/), let id = Int(match.1), let found = visits[id] else { return nil }
            return found.first { $0.number == match.2.flatMap { Int($0) } ?? 1 } ?? found.first
        }
        func point(_ point: Answer.Point) -> RecordingSummary.Point? {
            let text = clean(point.text), shown = visit(point.picture)
            return text.isEmpty ? nil : RecordingSummary.Point(text: text, at: point.line.flatMap { lines[$0] } ?? shown?.start, moment: shown?.picture)
        }

        var chapters: [RecordingSummary.Chapter] = [], used = Set<Int>()
        // A chapter that cites nothing real starts where its points do; one without those either belongs to the one before.
        let found = answer.chapters.map { item -> (start: Double?, chapter: RecordingSummary.Chapter) in
            let points = item.points.compactMap(point)
            let moments = (item.pictures ?? []).compactMap { visit($0)?.picture }.filter { used.insert($0).inserted }
            return (item.line.flatMap { lines[$0] } ?? visit(item.picture)?.start ?? points.compactMap(\.at).min(),
                    .init(title: clean(item.title), start: 0, end: 0, points: points, moments: Array(moments.prefix(Self.picturesPerChapter))))
        }
        var last = section.start
        let placed = found.map { item in
            last = item.start ?? last
            return (start: last, chapter: item.chapter)
        }
        for var (start, chapter) in placed.enumerated().sorted(by: { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }).map(\.element) {
            if let before = chapters.last, start <= before.start || chapter.title.isEmpty {
                guard !chapter.title.isEmpty, let later = chapter.points.compactMap(\.at).filter({ $0 > before.start }).min() else {
                    chapters[chapters.count - 1].points += chapter.points
                    chapters[chapters.count - 1].moments = Array((before.moments + chapter.moments).prefix(Self.picturesPerChapter))
                    continue
                }
                start = later
            }
            guard !chapter.title.isEmpty else { continue }
            chapter.start = start
            chapters.append(chapter)
        }
        for index in chapters.indices { chapters[index].end = index + 1 < chapters.count ? chapters[index + 1].start : max(section.end, chapters[index].start) }
        // The model lists a chapter's pictures best first, which decides what stays; they're shown in the order they came.
        let shown = Dictionary(material.pictures.map { ($0.id, $0.at) }, uniquingKeysWith: { first, _ in first })
        for index in chapters.indices { chapters[index].moments.sort { (shown[$0] ?? 0, $0) < (shown[$1] ?? 0, $1) } }

        let draft = RecordingSummaryDraft(title: answer.title.flatMap { MeetingTitles.sanitize(clean($0)) }, overview: clean(answer.overview),
                                          keyPoints: answer.keyPoints.compactMap(point), chapters: chapters,
                                          format: answer.format.flatMap(RecordingFormat.init(rawValue:)), topics: Self.topics(answer.topics))
        guard !draft.overview.isEmpty || !draft.keyPoints.isEmpty || !draft.chapters.isEmpty else { throw MeetingNotesError.unreadableAnswer }
        return draft
    }

    // MARK: All sections

    private struct Merge: Decodable {
        struct Point: Decodable { var text: String; var note: Int? }
        var title: String?
        var overview: String
        var keyPoints: [Point]
        var continues: [Int]
        var format: String?
        var topics: [String]?
    }

    /// The sections' chapters under one beginning. Each key point keeps the reference of the point it rests on, so
    /// putting parts together can't move or invent one.
    func merged(_ data: Data, _ drafts: [RecordingSummaryDraft]) throws -> RecordingSummaryDraft {
        guard let answer = try? JSONDecoder().decode(Merge.self, from: data) else { throw MeetingNotesError.unreadableAnswer }
        // Numbered as `RecordingSummaryPrompt.mergeInput` lists them.
        let notes = drafts.flatMap { $0.keyPoints + $0.chapters.flatMap(\.points) }
        let points = answer.keyPoints.compactMap { point -> RecordingSummary.Point? in
            let text = clean(point.text), note = point.note.flatMap { notes.indices.contains($0 - 1) ? notes[$0 - 1] : nil }
            return text.isEmpty ? nil : RecordingSummary.Point(text: text, at: note?.at, moment: note?.moment)
        }
        let overview = clean(answer.overview)
        guard !overview.isEmpty else { throw MeetingNotesError.unreadableAnswer }
        return RecordingSummaryDraft(title: answer.title.flatMap { MeetingTitles.sanitize(clean($0)) }, overview: overview, keyPoints: points,
                                     chapters: Self.joined(drafts, continues: Set(answer.continues)),
                                     format: answer.format.flatMap(RecordingFormat.init(rawValue:)), topics: Self.topics(answer.topics))
    }

    /// The sections as they are, for when putting them together didn't work: everything they found is still there.
    static func sideBySide(_ drafts: [RecordingSummaryDraft]) -> RecordingSummaryDraft {
        RecordingSummaryDraft(title: nil, overview: drafts.map(\.overview).filter { !$0.isEmpty }.joined(separator: " "),
                              keyPoints: drafts.flatMap { $0.keyPoints.prefix(3) }, chapters: joined(drafts, continues: []),
                              format: drafts.lazy.compactMap(\.format).first, topics: topics(drafts.flatMap(\.topics)))
    }

    /// The ones on the list, each once.
    private static func topics(_ named: [String]?) -> [String] {
        var seen = Set<String>()
        return Array((named ?? []).filter { RecordingCategories.standardTopics.contains($0) && seen.insert($0).inserted }.prefix(RecordingCategories.suggested))
    }

    /// Every section's chapters in order. One that goes on with the chapter right before it (1-based) becomes part of it,
    /// unless a missing stretch lies between. A picture both sides of a cut chose is shown once.
    private static func joined(_ drafts: [RecordingSummaryDraft], continues: Set<Int>) -> [RecordingSummary.Chapter] {
        var chapters: [RecordingSummary.Chapter] = [], used = Set<Int>()
        for (index, chapter) in drafts.flatMap(\.chapters).enumerated() {
            let moments = chapter.moments.filter { used.insert($0).inserted }
            if continues.contains(index + 1), let before = chapters.last, chapter.start <= before.end + 1 {
                chapters[chapters.count - 1].end = chapter.end
                chapters[chapters.count - 1].points += chapter.points
                chapters[chapters.count - 1].moments += moments
            } else {
                chapters.append(chapter)
                chapters[chapters.count - 1].moments = moments
            }
        }
        return chapters
    }

    // MARK: Text

    /// The model's text on one line, without citations it left in, links, voices that don't exist, or quotation marks
    /// around words nobody said or showed.
    func clean(_ text: String) -> String {
        var text = text.replacing(/\s*\[(?:#\d+|F\d+(?:\.\d+)?|N\d+|\d{1,2}:\d{2}(?::\d{2})?)\]/, with: "")
            .replacing(/\s+/, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            // A link in here could only come from the recording, and nobody should be able to press it.
            .replacingOccurrences(of: "](", with: "] (")
            // The prompt shows the recording's angle brackets as these (`escape`); a command needs the real ones.
            .replacingOccurrences(of: "‹", with: "<").replacingOccurrences(of: "›", with: ">")
        for match in MeetingNotesPrompt.tokenPattern.matches(in: text).reversed() {
            guard let token = match.token, material.speakers[token] == nil else { continue }
            text.replaceSubrange(match.range, with: token)
        }
        return unquoted(text)
    }

    /// Text in quotation marks has to be in the transcript or on a picture, whatever its case, spacing and punctuation;
    /// around anything else the marks go. "…" inside a quotation leaves words out.
    private func unquoted(_ text: String) -> String {
        var text = text
        for match in Self.quotation.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: text) else { continue }
            let words = String(text[range].dropFirst().dropLast())
            let pieces = words.replacingOccurrences(of: "...", with: "…").split(separator: "…").map { Self.letters(String($0)) }.filter { !$0.isEmpty }
            if !quotable.contains(where: { source in pieces.allSatisfy(source.contains) }) { text.replaceSubrange(range, with: words) }
        }
        return text
    }

    /// Single marks count only when no letter touches their outside, so "don't" and "users'" aren't quotations.
    /// A fixed pattern compiles.
    private static let quotation = try! NSRegularExpression(
        pattern: #""[^"]+"|[“„][^“”„]+[”“]|«[^»]+»|「[^」]+」|(?<![\p{L}\p{N}])['‘].+?['’](?![\p{L}\p{N}])"#)

    /// The letters and digits, with the ones text recognition mixes up made the same: "index.htm1" is "index.html".
    static func letters(_ text: String) -> String {
        String(text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).compactMap { character -> Character? in
            switch character {
            case "0": "o"
            case "1", "i": "l"
            default: character.isLetter || character.isNumber ? character : nil
            }
        })
    }
}
