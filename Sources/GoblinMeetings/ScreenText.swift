import Foundation
import Vision

/// The text on each shared screen, read on this Mac after the call, so search and the notes can use what was shown.
enum ScreenText {
    /// Reads the text of every screen in screens.json that has none yet and saves it there. Screens already read are
    /// skipped, so running again only does what's left. A screen that can't be read is logged and skipped; it never
    /// fails the meeting. Stops early on cancellation, leaving the rest for the next run.
    static func fill(_ directory: URL, log: @Sendable (String) -> Void = { _ in }) async {
        let screens = MeetingScreens.load(from: directory)
        let unread = screens.filter { $0.text == nil }
        guard !unread.isEmpty else { return }
        var read: [Int: String] = [:]
        for screen in unread {
            if Task.isCancelled { break }
            do {
                read[screen.id] = try await recognize(MeetingScreens.imageURL(screen, in: directory))
            } catch {
                log("screen \(screen.id): couldn't read its text: \(error.localizedDescription)")
            }
        }
        guard !read.isEmpty else { return }
        // Re-read before saving: a screen deleted meanwhile stays deleted.
        let current = MeetingScreens.load(from: directory).map { screen in
            var screen = screen
            if screen.text == nil, let text = read[screen.id] { screen.text = text }
            return screen
        }
        do {
            try MeetingScreens.save(current, to: directory)
            log("read the text of \(read.count) shared \(read.count == 1 ? "screen" : "screens")")
        } catch {
            log("shared screens: couldn't save their text: \(error.localizedDescription)")
        }
    }

    /// The image's text, paragraphs in reading order; "" for a screen with no text, so it isn't read again.
    static func recognize(_ url: URL) async throws -> String {
        let documents = try await RecognizeDocumentsRequest().perform(on: url)
        let text = documents.map(\.document.text.transcript).joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { return text }
        // The document reader finds nothing in some screens (a slide of scattered labels) that plain lines still read.
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        return try await request.perform(on: url).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}
