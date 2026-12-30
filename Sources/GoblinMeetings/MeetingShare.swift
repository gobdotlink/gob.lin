import CoreGraphics
import CoreText
import Foundation

/// What goes into a copy of a meeting made for someone else.
public enum MeetingSharePart: Sendable, CaseIterable {
    case notes, transcript, notesAndTranscript

    var hasNotes: Bool { self != .transcript }
    var hasTranscript: Bool { self != .notes }
}

public enum MeetingShareError: Error, LocalizedError, Equatable {
    case noNotes, noTranscript, notWritten

    public var errorDescription: String? {
        switch self {
        case .noNotes: "This meeting has no notes yet. Write them first, or share only the transcript."
        case .noTranscript: "This meeting has no transcript to share."
        case .notWritten: "I couldn't make the PDF. Check that this Mac has free space, then try again."
        }
    }
}

/// A meeting as someone who wasn't given gob.lin reads it. "You" becomes the name of the person sharing, since the reader
/// would take it for themselves. What the person typed or marked during the call is theirs and never goes in.
public struct MeetingShareDocument: Sendable, Equatable {
    public enum Block: Sendable, Equatable {
        case heading(String)
        case paragraph(String)
        case bullet(String, at: Double?)
        case task(String, owner: String?, due: String?, done: Bool, at: Double?)
        case turn(String, speaker: String, at: Double)
        case footnote(String)
    }

    public var title: String
    /// When, how long and where, then who spoke.
    public var details: [String]
    public var blocks: [Block]
}

extension MeetingShareDocument {
    /// `names` is label → name as the notes should read it, and `me` the name of the person sharing.
    init(_ part: MeetingSharePart, detail: MeetingDetail, notes: MeetingNotes?, names: [String: String], notesAreStale: Bool = false, me: String,
         timeZone: TimeZone = .current, locale: Locale = .current) throws {
        if part.hasNotes, notes == nil { throw MeetingShareError.noNotes }
        if part.hasTranscript, detail.turns.isEmpty { throw MeetingShareError.noTranscript }
        let you = MeetingPostProcessor.microphoneLabel
        func shown(_ name: String) -> String { name == you ? me : name }

        let summary = detail.summary
        title = summary.title
        var date = Date.FormatStyle(date: .complete, time: .shortened, locale: locale)
        date.timeZone = timeZone
        details = [[summary.startedAt.formatted(date), MeetingTimeline.length(summary.duration), summary.sourceName]
            .filter { !$0.isEmpty }.joined(separator: " · ")]
        var speakers: [String] = []
        for name in summary.speakers.map(shown) where !MeetingTimeline.isUnnamed(name) && !speakers.contains(name) { speakers.append(name) }
        if !speakers.isEmpty { details.append(speakers.joined(separator: ", ")) }

        blocks = []
        if part.hasNotes, let notes {
            var readable = names.mapValues(shown)
            if readable[you] == nil { readable[you] = me }
            func say(_ text: String) -> String { notes.resolve(text, names: readable) }
            // A time only helps a reader who has the transcript to look it up in.
            func time(_ at: Double?) -> Double? { part.hasTranscript && !notesAreStale ? at : nil }
            if !notes.summary.isEmpty { blocks.append(.paragraph(say(notes.summary))) }
            if !notes.actionItems.isEmpty {
                blocks.append(.heading("Action items"))
                blocks += notes.actionItems.map {
                    .task(say($0.task), owner: notes.ownerName($0, names: readable).map(shown), due: $0.due.map(say), done: $0.done == true, at: time($0.at))
                }
            }
            if !notes.decisions.isEmpty {
                blocks.append(.heading("Decisions"))
                blocks += notes.decisions.map { decision in
                    let status = switch decision.status {
                    case .decided: ""
                    case .open: " (still open)"
                    case .disagreed: " (no agreement)"
                    }
                    return .bullet(say(decision.text) + status, at: time(decision.at))
                }
            }
            for section in notes.sections where !section.items.isEmpty {
                blocks.append(.heading(say(section.heading)))
                blocks += section.items.map { .bullet(say($0.text), at: time($0.at)) }
            }
            guard !blocks.isEmpty else { throw MeetingShareError.noNotes }
            if part.hasTranscript, notesAreStale {
                blocks.insert(.footnote("The transcript changed after these notes were written, so they may be out of date."), at: 0)
            }
        }
        if part.hasTranscript {
            if part.hasNotes { blocks.append(.heading("Transcript")) }
            blocks += detail.turns.map {
                .turn($0.text.replacingOccurrences(of: "\n", with: " "), speaker: shown($0.speaker), at: $0.start)
            }
        }
        blocks.append(.footnote(part.hasNotes ? "AI wrote these notes from the recording, so check anything important."
                                    : "Transcribed automatically, so some words may be wrong."))
    }
}

extension MeetingStore {
    /// The meeting as `part` shares it. `me` is the name to use for the person sharing; without one it's the name the call
    /// app showed for them, then the Mac account's.
    public func shareDocument(_ id: String, _ part: MeetingSharePart, me: String? = nil) throws -> MeetingShareDocument {
        let detail = try detail(id)
        let directory = try directory(for: id)
        let (notes, names, stale) = part.hasNotes ? Self.notesToShare(directory, detail) : (nil, [:], false)
        return try MeetingShareDocument(part, detail: detail, notes: notes, names: names, notesAreStale: stale, me: Self.sharerName(me, detail))
    }

    /// The notes, the names to read them by, and whether the transcript was made again since.
    static func notesToShare(_ directory: URL, _ detail: MeetingDetail) -> (MeetingNotes?, names: [String: String], stale: Bool) {
        guard let notes = MeetingNotesFile.read(directory) else { return (nil, [:], false) }
        let stale = MeetingNotesFile.isStale(notes, directory: directory)
        return (notes, stale ? notes.written.names ?? [:] : detail.speakerNames, stale)
    }

    static func sharerName(_ me: String?, _ detail: MeetingDetail) -> String {
        [me, detail.participants.me, NSFullUserName()].lazy
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && $0 != MeetingPostProcessor.microphoneLabel } ?? MeetingPostProcessor.microphoneLabel
    }
}

/// A file made to give someone else, before it's written anywhere.
public struct MeetingShareCopy: Sendable {
    /// What someone else with gob.lin opens (see `SharedMeeting`). Resources/Info.plist declares it.
    public static let meetingExtension = "goblinmeeting"
    public static let meetingType = "app.goblin.meeting"

    public var fileName: String
    public var data: Data

    /// Copies made for the share menu, which may still be reading one after it closes. Each goes at the first share or
    /// launch a day later.
    static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("gob.lin Shared", isDirectory: true)
    static let keep: TimeInterval = 86_400

    public func write(to url: URL) throws { try data.write(to: url, options: .atomic) }

    /// Writes the copy under its own name in a folder of its own, and clears away those older than a day.
    public func temporaryFile() throws -> URL {
        Self.removeOld()
        let directory = Self.folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        // Only this account can read it.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent(fileName)
        try write(to: url)
        return url
    }

    /// Deletes the share menu's copies made more than a day ago.
    public static func removeOld(now: Date = Date(), in directory: URL? = nil) {
        let copies = (try? FileManager.default.contentsOfDirectory(at: directory ?? folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for copy in copies {
            guard let made = try? copy.resourceValues(forKeys: [.creationDateKey]).creationDate, now.timeIntervalSince(made) > keep else { continue }
            try? FileManager.default.removeItem(at: copy)
        }
    }
}

/// Lays a `MeetingShareDocument` out as a PDF with selectable text.
public enum MeetingSharePDF {
    public static func copy(_ document: MeetingShareDocument) throws -> MeetingShareCopy {
        MeetingShareCopy(fileName: MeetingStorage.safeName(document.title) + ".pdf", data: try data(document))
    }

    static func data(_ document: MeetingShareDocument, locale: Locale = .current) throws -> Data {
        // US Letter where paper is measured in inches, A4 elsewhere.
        var page = locale.measurementSystem == .us ? CGRect(x: 0, y: 0, width: 612, height: 792) : CGRect(x: 0, y: 0, width: 595, height: 842)
        let data = NSMutableData()
        let info = [kCGPDFContextTitle: document.title, kCGPDFContextCreator: "gob.lin"] as CFDictionary
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &page, info) else {
            throw MeetingShareError.notWritten
        }
        let text = attributed(document)
        let setter = CTFramesetterCreateWithAttributedString(text)
        let column = CGPath(rect: page.insetBy(dx: 60, dy: 64), transform: nil)
        var ranges: [CFRange] = [], start = 0
        while start < text.length {
            let frame = CTFramesetterCreateFrame(setter, CFRange(location: start, length: 0), column, nil)
            let fits = CTFrameGetVisibleStringRange(frame).length
            guard fits > 0 else { throw MeetingShareError.notWritten }
            let end = pageEnd(text, from: start, to: start + fits)
            ranges.append(CFRange(location: start, length: end - start))
            start = end
        }
        for (index, range) in ranges.enumerated() {
            context.beginPDFPage(nil)
            CTFrameDraw(CTFramesetterCreateFrame(setter, range, column, nil), context)
            if ranges.count > 1 {
                let number = CTLineCreateWithAttributedString(run("\(index + 1) of \(ranges.count)", Style.small))
                context.textPosition = CGPoint(x: page.midX - CTLineGetTypographicBounds(number, nil, nil, nil) / 2, y: 34)
                CTLineDraw(number, context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    /// Moves a heading or a speaker's name at the foot of a page to the next, with what it introduces.
    private static func pageEnd(_ text: NSAttributedString, from start: Int, to end: Int) -> Int {
        guard end < text.length else { return end }
        var end = end
        while end > start {
            var range = NSRange()
            guard text.attribute(keepWithNext, at: end - 1, longestEffectiveRange: &range, in: NSRange(location: 0, length: end)) != nil,
                  range.location > start else { break }
            end = range.location
        }
        return end
    }

    // MARK: Text

    private static let keepWithNext = NSAttributedString.Key("gob.lin.keepWithNext")

    private struct Style {
        var size: CGFloat
        var semibold = false
        var gray: CGFloat = 0
        var before: CGFloat = 0
        var after: CGFloat = 0
        /// Lines after the first start here, and so does the text after a bullet's tab.
        var indent: CGFloat = 0
        var keeps = false

        static let title = Style(size: 22, semibold: true, after: 6)
        static let details = Style(size: 10.5, gray: 0.38, after: 2)
        static let heading = Style(size: 13.5, semibold: true, before: 16, after: 5, keeps: true)
        static let body = Style(size: 11, after: 6)
        static let item = Style(size: 11, after: 5, indent: 18)
        static let speaker = Style(size: 11, semibold: true, before: 6, after: 1, keeps: true)
        static let small = Style(size: 9, gray: 0.38, before: 18)
    }

    private static func run(_ string: String, _ style: Style, semibold: Bool? = nil, gray: CGFloat? = nil) -> NSAttributedString {
        let font = CTFontCreateUIFontForLanguage(semibold ?? style.semibold ? .emphasizedSystem : .system, style.size, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, style.size, nil)
        var attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: gray ?? style.gray, alpha: 1),
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph(style),
        ]
        if style.keeps { attributes[keepWithNext] = true }
        return NSAttributedString(string: string, attributes: attributes)
    }

    private static func paragraph(_ style: Style) -> CTParagraphStyle {
        var before = style.before, after = style.after, indent = style.indent, spacing: CGFloat = 2.5
        var tabs = (style.indent > 0 ? [CTTextTabCreate(.natural, Double(style.indent), nil)] : []) as CFArray
        return withUnsafePointer(to: &before) { before in withUnsafePointer(to: &after) { after in
            withUnsafePointer(to: &indent) { indent in withUnsafePointer(to: &spacing) { spacing in withUnsafePointer(to: &tabs) { tabs in
                let length = MemoryLayout<CGFloat>.size
                let settings = [
                    CTParagraphStyleSetting(spec: .paragraphSpacingBefore, valueSize: length, value: before),
                    CTParagraphStyleSetting(spec: .paragraphSpacing, valueSize: length, value: after),
                    CTParagraphStyleSetting(spec: .headIndent, valueSize: length, value: indent),
                    CTParagraphStyleSetting(spec: .lineSpacingAdjustment, valueSize: length, value: spacing),
                    CTParagraphStyleSetting(spec: .tabStops, valueSize: MemoryLayout<CFArray>.size, value: tabs),
                ]
                return CTParagraphStyleCreate(settings, settings.count)
            } } }
        } }
    }

    static func attributed(_ document: MeetingShareDocument) -> NSAttributedString {
        let text = NSMutableAttributedString()
        func line(_ style: Style, _ runs: NSAttributedString...) {
            runs.forEach(text.append)
            text.append(run("\n", style))
        }
        func time(_ at: Double?, _ style: Style) -> NSAttributedString {
            at.map { run("  " + WordAssembly.timestamp($0), style, semibold: false, gray: 0.38) } ?? NSAttributedString()
        }
        line(.title, run(document.title, .title))
        for detail in document.details { line(.details, run(detail, .details)) }
        line(.details, run(" ", .details))
        for block in document.blocks {
            switch block {
            case .heading(let words): line(.heading, run(words, .heading))
            case .paragraph(let words): line(.body, run(words, .body))
            case .bullet(let words, let at): line(.item, run("•\t" + words, .item), time(at, .item))
            case .task(let words, let owner, let due, let done, let at):
                line(.item, run(done ? "☑\t" : "☐\t", .item), run(owner.map { $0 + ": " } ?? "", .item, semibold: true),
                     run(words, .item), run(due.map { " (\($0))" } ?? "", .item, gray: 0.38), time(at, .item))
            case .turn(let words, let speaker, let at):
                line(.speaker, run(speaker, .speaker), time(at, .speaker))
                line(.body, run(words, .body))
            case .footnote(let words): line(.small, run(words, .small))
            }
        }
        return text
    }
}
