import Foundation

/// A recording as plain text, for pasting into a message or saving where Markdown isn't wanted.
public enum RecordingPlainText {
    /// The words alone, a paragraph per turn. Names only when there's more than one voice, or one with a name.
    public static func words(_ transcript: RecordingTranscript) -> String {
        let named = transcript.showsSpeakers
        return transcript.turns.map { (named ? "\($0.speaker): " : "") + $0.text }.joined(separator: "\n\n")
    }

    /// The text read on each picture that has any, on one line.
    static func shown(_ moments: [RecordingMoment]) -> [(at: Double, text: String)] {
        moments.sorted { $0.at < $1.at }.compactMap { moment in
            let text = (moment.text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return text.isEmpty ? nil : (moment.at, text)
        }
    }

    /// The title and where it came from, the summary, then the transcript with its times, or what was on screen when
    /// nobody spoke.
    public static func export(_ recording: Recording, summary: RecordingSummary?, transcript: RecordingTranscript?, moments: [RecordingMoment],
                              names: [String: String]) -> String {
        var parts = [recording.title,
                     [recording.source.link?.page.absoluteString ?? recording.source.name, recording.media.map { MeetingTimeline.length($0.duration) }]
                         .compactMap { $0 }.joined(separator: " · ")]
        if let summary {
            func line(_ point: RecordingSummary.Point) -> String {
                "• " + summary.resolve(point.text, names: names) + (point.at.map { " (\(MeetingTimeline.clock($0)))" } ?? "")
            }
            if !summary.overview.isEmpty { parts.append(summary.resolve(summary.overview, names: names)) }
            if !summary.keyPoints.isEmpty { parts.append(summary.keyPoints.map(line).joined(separator: "\n")) }
            parts += summary.chapters.map { chapter in
                let title = "\(MeetingTimeline.clock(chapter.start))  \(summary.resolve(chapter.title, names: names))"
                return ([title] + chapter.points.map(line)).joined(separator: "\n")
            }
        }
        if let transcript, !transcript.turns.isEmpty {
            let named = transcript.showsSpeakers
            parts.append("TRANSCRIPT")
            parts += transcript.turns.map { "[\(MeetingTimeline.clock($0.start))] " + (named ? "\($0.speaker): " : "") + $0.text }
        } else {
            let shown = shown(moments)
            if !shown.isEmpty { parts.append("ON SCREEN") }
            parts += shown.map { "[\(MeetingTimeline.clock($0.at))] \($0.text)" }
        }
        return parts.filter { !$0.isEmpty }.joined(separator: "\n\n") + "\n"
    }
}
