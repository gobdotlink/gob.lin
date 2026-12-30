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
        let read = await withTaskGroup(of: Reading.self) { group in
            var left = unread.makeIterator(), read: [Int: String] = [:]
            func readNext() {
                guard !Task.isCancelled, let screen = left.next() else { return }
                let image = MeetingScreens.imageURL(screen, in: directory)
                group.addTask {
                    do { return Reading(id: screen.id, text: .success(try await recognize(image, ahead: true))) } catch { return Reading(id: screen.id, text: .failure(error)) }
                }
            }
            for _ in 0..<(helperCount ?? 1) { readNext() }
            for await reading in group {
                switch reading.text {
                case .success(let text): read[reading.id] = text
                case .failure(is CancellationError): break
                case .failure(let error): log("screen \(reading.id): couldn't read its text: \(error.localizedDescription)")
                }
                readNext()
            }
            return read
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

    /// Not a tuple: Swift 6.3's optimizer lost the ID when a task returned one with a `Result` in it.
    private struct Reading: Sendable {
        var id: Int
        var text: Result<String, any Error>
    }

    #if os(macOS)
    /// Set once at launch by the app (`ScreenTextHelper.use`), before anything reads.
    nonisolated(unsafe) static var helpers: ScreenTextHelpers?
    /// How many pictures are read at once; nil when they're read here, one at a time.
    static var helperCount: Int? { helpers?.count }
    #else
    static let helperCount: Int? = nil
    #endif

    /// The image's text, paragraphs in reading order; "" for a screen with no text, so it isn't read again. One that goes
    /// `ahead` waits only for a read that's running, not for an import's other pictures.
    static func recognize(_ url: URL, ahead: Bool = false) async throws -> String {
        #if os(macOS)
        if let text = try await helpers?.read(url, ahead: ahead) { return text }
        #endif
        return try await inTurn(turns, ahead: ahead) { try await read(url) }
    }

    /// One read at a time: Vision (macOS 26) can crash while it cleans up after one if another is running.
    private static let turns = RecordingLanes()

    /// Throws when cancelled while it waits. A read that has started is never cancelled: Vision would return at once and still
    /// be busy when the next one starts.
    static func inTurn<T: Sendable>(_ turns: RecordingLanes, ahead: Bool = false, _ read: @escaping @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        if !turns.enter(.pictures) { try await turns.wait(.pictures, ahead: ahead) }
        // Its own task, so a cancel doesn't reach the read.
        return try await Task {
            defer { turns.leave(.pictures) }
            return try await read()
        }.value
    }

    /// Only for `inTurn` and a helper, which make sure no other is running.
    static func read(_ url: URL) async throws -> String {
        let documents = try await RecognizeDocumentsRequest().perform(on: url)
        let text = documents.map(\.document.text.transcript).joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { return text }
        // The document reader finds nothing in some screens (a slide of scattered labels) that plain lines still read.
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        return try await request.perform(on: url).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}
