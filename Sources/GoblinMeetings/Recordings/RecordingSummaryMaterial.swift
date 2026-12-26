import Foundation
import ImageIO

/// A recording's evidence, numbered so the notes model can cite it: transcript lines (#12) and pictures (F7, and F7.2
/// for the second time it was on screen).
struct RecordingMaterial: Sendable {
    struct Line: Sendable, Equatable {
        var number: Int
        var start: Double
        var end: Double
        /// "S2"; see `speakers`.
        var speaker: String
        var text: String
    }

    /// One time a picture was on screen, cut to the part of the recording it's read in.
    struct Visit: Sendable, Equatable {
        var picture: Int
        /// 1 for the first time it showed in the recording.
        var number: Int
        var start: Double
        var end: Double

        var label: String { number == 1 ? "F\(picture)" : "F\(picture).\(number)" }
    }

    /// A stretch read in one go. Every line belongs to exactly one.
    struct Section: Sendable, Equatable {
        /// 1, 2, 3…
        var number: Int
        var of: Int
        var start: Double
        var end: Double

        func owns(_ time: Double) -> Bool { time >= start && (time < end || number == of) }
    }

    /// What one section carries: characters of speech, a picture counting as `pictureCost`. About an hour of talking.
    static let sectionCost = 60_000
    static let pictureCost = 700
    static let maximumSections = 8
    /// Times one picture is listed in a section, so a camera cut back to a hundred times doesn't bury the rest.
    static let maximumVisits = 8

    var lines: [Line]
    /// By time.
    private(set) var pictures: [RecordingMoment]
    /// The pictures the model can be shown. The others go as their text only.
    private(set) var visible: Set<Int>
    /// Token ("S2") → the voice's label.
    var speakers: [String: String]
    var duration: Double

    /// `showsPictures` is false for a model that takes no images. A picture nobody can see and without text says
    /// nothing, so it's left out.
    init(_ evidence: RecordingSummaryWriter.Evidence, showsPictures: Bool) {
        self.init(turns: evidence.transcript?.turns ?? [], moments: evidence.moments, visible: showsPictures ? Set(evidence.moments.filter { moment in
            CGImageSourceCreateWithURL(evidence.frames.appendingPathComponent(moment.file) as CFURL, nil).map { CGImageSourceGetCount($0) > 0 } ?? false
        }.map(\.id)) : [], duration: evidence.recording.media?.duration ?? 0)
    }

    init(turns: [TranscriptTurn], moments: [RecordingMoment], visible: Set<Int> = [], duration: Double = 0) {
        var tokens: [String: String] = [:]
        speakers = [:]
        for label in turns.map({ $0.label ?? $0.speaker }) where tokens[label] == nil {
            tokens[label] = "S\(tokens.count + 1)"
            speakers["S\(tokens.count)"] = label
        }
        lines = []
        for turn in turns { lines += Self.lines(turn, speaker: tokens[turn.label ?? turn.speaker] ?? "S1", after: lines.count) }
        self.visible = visible
        pictures = []
        self.duration = max(duration, lines.map(\.end).max() ?? 0)
        for moment in moments where visible.contains(moment.id) || !Self.text(moment).isEmpty { insert(moment) }
    }

    var isEmpty: Bool { lines.isEmpty && pictures.isEmpty }

    /// Adds a picture looked up along the way, which can be shown.
    mutating func add(_ moment: RecordingMoment) {
        visible.insert(moment.id)
        insert(moment)
    }

    private mutating func insert(_ moment: RecordingMoment) {
        var moment = moment
        if moment.spans.isEmpty { moment.spans = [.init(start: moment.at, end: moment.at)] }
        duration = max(duration, moment.spans.map(\.end).max() ?? 0)
        pictures.insert(moment, byStart: { $0.spans[0].start })
    }

    /// A picture's text on one line, so nothing written on a screen can pass for a line of the timeline.
    static func text(_ moment: RecordingMoment) -> String {
        (moment.text ?? "").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            .joined(separator: " / ")
    }

    /// One turn as lines of a few sentences, each with its own time: a narrator's single ten-minute turn would
    /// otherwise put every citation at its start.
    static func lines(_ turn: TranscriptTurn, speaker: String, after count: Int) -> [Line] {
        let words = turn.text.split(whereSeparator: \.isWhitespace)
        let timed = turn.words.count == words.count
        // Without a time for each word, words are taken to be evenly spoken.
        func time(_ index: Int) -> Double { turn.start + max(0, turn.end - turn.start) * Double(index) / Double(words.count) }
        var lines: [Line] = [], from = 0, length = 0
        for index in words.indices {
            length += words[index].count + 1
            let sentenceEnds = words[index].last.map { ".?!…".contains($0) } ?? false
            guard index == words.count - 1 || (length >= 240 && sentenceEnds) || length >= 600 else { continue }
            lines.append(Line(number: count + lines.count + 1, start: timed ? turn.words[from].start : time(from),
                              end: timed ? turn.words[index].end : time(index + 1), speaker: speaker,
                              text: words[from...index].joined(separator: " ")))
            from = index + 1
            length = 0
        }
        return lines
    }

    // MARK: Sections

    /// The whole recording when it's short enough for one request, else parts of about the same weight. A part starts
    /// where one of the source's chapters does, or else after the longest pause near where it should.
    func sections(chapters: [RecordingChapter]) -> [Section] {
        let events = (lines.map { (start: $0.start, end: $0.end, cost: $0.text.count) }
            + pictures.map { (start: $0.spans[0].start, end: $0.spans[0].start, cost: Self.pictureCost) }).sorted { $0.start < $1.start }
        let total = events.reduce(0) { $0 + $1.cost }
        let count = min(Self.maximumSections, (total + Self.sectionCost - 1) / Self.sectionCost)
        guard count > 1 else { return [Section(number: 1, of: 1, start: 0, end: duration)] }

        var places: [(cost: Int, time: Double, pause: Double)] = [], passed = 0, spokenTo = 0.0
        for (event, next) in zip(events, events.dropFirst()) {
            passed += event.cost
            spokenTo = max(spokenTo, event.end)
            guard next.start > event.start else { continue }
            let opensChapter = chapters.contains { $0.start > event.start && $0.start <= next.start }
            places.append((passed, next.start, opensChapter ? .infinity : next.start - spokenTo))
        }
        var cuts = [0.0]
        for part in 1..<count {
            let target = total * part / count
            let ahead = places.filter { $0.time > cuts[cuts.count - 1] }
            let near = ahead.filter { abs($0.cost - target) <= total / count / 4 }
            guard let cut = near.max(by: { $0.pause < $1.pause }) ?? ahead.min(by: { abs($0.cost - target) < abs($1.cost - target) }) else { break }
            cuts.append(cut.time)
        }
        return cuts.indices.map { index in
            Section(number: index + 1, of: cuts.count, start: cuts[index], end: index + 1 < cuts.count ? cuts[index + 1] : duration)
        }
    }

    /// Every time a picture was on screen during a section, in order. One already showing when the section starts
    /// counts from there.
    func visits(in section: Section) -> [Visit] {
        pictures.flatMap { moment in
            moment.spans.enumerated().compactMap { index, span -> Visit? in
                guard section.owns(span.start) || (span.start < section.start && span.end > section.start + 1) else { return nil }
                return Visit(picture: moment.id, number: index + 1, start: max(span.start, section.start), end: min(max(span.end, span.start), section.end))
            }.prefix(Self.maximumVisits)
        }
        .sorted { $0.start < $1.start }
    }

    /// At most `limit` of the pictures: the ones the person kept, then an even spread over the rest.
    static func spread(_ pictures: [RecordingMoment], limit: Int) -> [RecordingMoment] {
        guard pictures.count > limit else { return pictures }
        let marked = pictures.filter { $0.reason == .marked }.prefix(limit)
        let others = pictures.filter { $0.reason != .marked }, room = limit - marked.count
        let even = (0..<room).map { others[Int((Double($0) + 0.5) * Double(others.count) / Double(room))] }
        let chosen = Set((marked + even).map(\.id))
        return pictures.filter { chosen.contains($0.id) }
    }
}
