import Foundation

public enum RecordingSummaryMarkdown {
    /// The summary as Markdown with its times, for copying and export. No images: a picture is named by its time. The
    /// title goes above it (`RecordingStore.markdown`).
    public static func export(_ summary: RecordingSummary, moments: [RecordingMoment], names: [String: String]) -> String {
        func say(_ text: String) -> String { plain(summary.resolve(text, names: names)) }
        func time(_ seconds: Double) -> String { WordAssembly.timestamp(seconds) }
        func line(_ point: RecordingSummary.Point) -> String { "- \(say(point.text))" + (point.at.map { " [\(time($0))]" } ?? "") }

        var blocks = summary.overview.isEmpty ? [] : [say(summary.overview)]
        if !summary.keyPoints.isEmpty { blocks.append("## Key points\n\n" + summary.keyPoints.map(line).joined(separator: "\n")) }
        for chapter in summary.chapters {
            let pictures = chapter.moments.compactMap { id in moments.first { $0.id == id }.map { time($0.at) } }
            let lines = chapter.points.map(line)
                + (pictures.isEmpty ? [] : ["- \(pictures.count == 1 ? "Picture" : "Pictures") at \(pictures.joined(separator: ", "))"])
            blocks.append((["## \(say(chapter.title)) [\(time(chapter.start))–\(time(chapter.end))]"] + (lines.isEmpty ? [] : [lines.joined(separator: "\n")]))
                .joined(separator: "\n\n"))
        }
        if !summary.written.gaps.isEmpty {
            blocks.append("_Not covered: " + summary.written.gaps.map { "\(time($0.start))–\(time($0.end))" }.joined(separator: ", ") + "._")
        }
        return blocks.joined(separator: "\n\n")
    }

    /// Words from a recording can't become a link, a picture or HTML where the Markdown is opened. A web address goes in
    /// as code, since many apps make a link of a bare one.
    static func plain(_ text: String) -> String {
        let escaped = ["\\", "<", "[", "`"].reduce(text) { $0.replacingOccurrences(of: $1, with: "\\" + $1) }
        return escaped.replacing(#/(?i)(?:(?:https?|ftp)://|www\.)[^\s\\]*[^\s\\.,;:!?)\]}"'”’]/#) { match in
            let url = match.output
            let before = escaped[..<match.range.lowerBound]
            for mark in ["***", "___", "**", "__", "*", "_"] where before.hasSuffix(mark) && url.hasSuffix(mark) {
                // An underscore in a word like “source_” opens no emphasis.
                if mark.first == "_", let prior = before.dropLast(mark.count).last,
                   !prior.isWhitespace && !prior.isPunctuation && !prior.isSymbol { break }
                return "`\(url.dropLast(mark.count))`" + mark
            }
            return "`\(url)`"
        }
    }
}
