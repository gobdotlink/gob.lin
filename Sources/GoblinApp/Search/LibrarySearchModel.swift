import Foundation
import GoblinMeetings
import os

/// Somewhere in a meeting or a recording to open its page at, once.
struct LibraryMoment: Equatable {
    var id: LibraryItemID
    /// Nil opens the page at its top.
    var at: Double?
    /// The shared screen or key picture to show there.
    var picture: Int?
    /// Where what was found is from.
    var source: PassageSource?
}

/// The Search page. It lives with the app and not with the page, so the words, the results and the place someone was at
/// are still there when they come back from one.
@MainActor final class LibrarySearchModel: ObservableObject {
    /// Looking for what a question means, with the notes model. Always for the words in the field now.
    enum Meaning: Equatable {
        case idle, looking
        /// With the model's name, for the line that says who picked them.
        case found([LibraryResult], by: String)
        case failed(String)

        var picked: [LibraryResult] { if case .found(let picked, _) = self { picked } else { [] } }
    }

    /// What the arrow keys move through: a meeting or a recording, then its places.
    struct Row: Hashable {
        var item: LibraryItemID
        /// Nil: the meeting or the recording itself.
        var place: Int?
        /// In what the model picked, not in what the words found.
        var byMeaning = false

        /// What it opens; nil when it isn't among these.
        func moment(in results: [LibraryResult]) -> LibraryMoment? {
            guard let result = results.first(where: { $0.id == item }) else { return nil }
            guard let place else { return LibraryMoment(id: item) }
            guard result.places.indices.contains(place) else { return nil }
            let found = result.places[place]
            return LibraryMoment(id: item, at: found.at, picture: found.picture, source: found.source)
        }
    }

    @Published var query = "" { didSet { if query != oldValue { typed() } } }
    @Published private(set) var results: [LibraryResult] = [] { didSet { letGo(oldValue, results, byMeaning: false) } }
    /// The words `results` are for; nil until something was looked for.
    @Published private(set) var searched: String?
    @Published private(set) var meaning = Meaning.idle { didSet { letGo(oldValue.picked, meaning.picked, byMeaning: true) } }
    @Published var selection: Row?
    /// Showing every place instead of the first few.
    @Published var unfolded: Set<Row> = []

    let notes: MeetingNotesModel
    private let library: LibrarySearch
    private let servicesEnabled: Bool
    /// Whether meetings are looked through. Asked at each read, since it can change while one runs.
    private let showsMeetings: () -> Bool
    /// Nothing is in memory, so finding nothing would say nothing.
    private var unread = true
    private var reading: Task<Void, Never>?
    private var readAgain = false
    private var searching: Task<Void, Never>?
    private var asking: Task<Void, Never>?
    private var resting: Task<Void, Never>?
    private let logger = Logger(subsystem: "app.goblin.dictation", category: "search")

    init(library: LibrarySearch, notes: MeetingNotesModel, servicesEnabled: Bool, showsMeetings: @escaping () -> Bool) {
        self.library = library
        self.notes = notes
        self.servicesEnabled = servicesEnabled
        self.showsMeetings = showsMeetings
    }

    var words: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// A row is told by its number, so it isn't selected anymore once Return would open something else.
    private func letGo(_ before: [LibraryResult], _ now: [LibraryResult], byMeaning: Bool) {
        guard let row = selection, row.byMeaning == byMeaning, row.moment(in: before) != row.moment(in: now) else { return }
        selection = nil
    }

    // MARK: On this Mac

    /// The page is there: reads what changed, then looks again.
    func refresh() {
        resting?.cancel()
        read()
    }

    /// While it's reading, another call waits and is done once.
    @discardableResult private func read() -> Task<Void, Never> {
        if let reading { readAgain = true; return reading }
        let task = Task {
            var meetings = false
            repeat {
                readAgain = false
                meetings = showsMeetings()
                await library.refresh(meetings: meetings)
            } while readAgain || meetings != showsMeetings()
            (reading, unread) = (nil, false)
            look()
            if case .found(let picked, let name) = meaning {
                let left = await left(of: picked, by: name)
                // Not when someone typed or looked again meanwhile.
                if meaning == .found(picked, by: name), meaning != left { meaning = left }
            }
        }
        reading = task
        return task
    }

    /// What the model picked and is still there. When none of it is, the offer comes back.
    private func left(of picked: [LibraryResult], by name: String) async -> Meaning {
        let left = await library.remaining(picked)
        return left.isEmpty && !picked.isEmpty ? .idle : .found(left, by: name)
    }

    /// The page went away. What was read goes a little later, unless someone comes back; the results stay.
    func rest() {
        resting?.cancel()
        resting = Task {
            try? await Task.sleep(for: .seconds(300))
            guard !Task.isCancelled, reading == nil else { return }
            unread = true
            await library.clear()
        }
    }

    private func typed() {
        asking?.cancel()
        meaning = .idle
        selection = nil
        unfolded = []
        look(after: .milliseconds(80))
    }

    private func look(after pause: Duration = .zero) {
        searching?.cancel()
        guard !words.isEmpty else { (results, searched) = ([], nil); return }
        // `refresh` looks once it's done.
        guard !unread else {
            if searched != words { (results, searched) = ([], nil) }
            return
        }
        let query = query, words = words
        searching = Task {
            if pause > .zero { try? await Task.sleep(for: pause) }
            guard !Task.isCancelled else { return }
            let found = await library.search(query)
            guard !Task.isCancelled else { return }
            if found != results { results = found }
            searched = words
        }
    }

    // MARK: By meaning

    /// Sends the question, then the closest excerpts, to the notes model. Only ever called from its button: that click is
    /// the yes, for this question alone. It doesn't turn on anything that sends by itself.
    func lookForMeaning() {
        guard servicesEnabled, meaning != .looking, !words.isEmpty, var settings = notes.settings,
              case .ready(let install) = notes.tools[settings.tool] else { return }
        // Picking from a short list needs no long thought.
        if let model = settings.model, notes.option(settings.tool, model)?.efforts.contains("low") == true { settings.effort = "low" }
        let question = words, name = notes.modelName(settings), tool = settings.tool, model = settings.model, notes = notes
        meaning = .looking
        // Still the model the page named; None can be chosen meanwhile too.
        let sameModel: @MainActor @Sendable () -> Bool = { notes.settings?.tool == tool && notes.settings?.model == model }
        asking = Task { [settings] in
            do {
                let found = try await LibraryMeaning.find(question, in: library, settings: settings, runner: NotesTools.runner(install),
                                                          reread: { await self.read().value }) {
                    await MainActor.run { !Task.isCancelled && sameModel() }
                }
                await read().value
                let left = await left(of: found, by: name)
                guard !Task.isCancelled else { return }
                meaning = left
            } catch {
                guard !Task.isCancelled else { return }
                meaning = .failed(!(error is CancellationError) ? Self.why(error) : sameModel() ? "Something I was about to send changed or is gone, so I stopped."
                                                                                               : "The notes model changed, so I stopped.")
                // The tool's own message can hold anything it chose to say back, so it stays private in the log.
                logger.error("search by meaning failed: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    func stopLooking() {
        asking?.cancel()
        meaning = .idle
    }

    private static func why(_ error: any Error) -> String {
        switch error as? MeetingNotesError {
        case .failed(let tool, let message): "\(tool.title) couldn't search: \(message)"
        case .unreadableAnswer: "The answer came back in a shape I couldn't read."
        default: error.localizedDescription
        }
    }

    // MARK: Screenshots

    /// Words already looked for, with what a model would have picked. Nothing is sent.
    func usePreview(_ words: String, meetings: Bool, meaning: (LibrarySearch) async -> Meaning = { _ in .idle }) async {
        await library.refresh(meetings: meetings)
        unread = false
        query = words
        searching?.cancel()
        results = words.isEmpty ? [] : await library.search(words)
        searched = words.isEmpty ? nil : words
        self.meaning = await meaning(library)
    }
}

extension AppModel {
    /// Whether the Meetings page is there, so what's in it can be searched, opened and asked about: while Record meetings or
    /// Sync Meetings is on, and always while a meeting is saved, so its audio can be kept. It gives no AI app access.
    var showsMeetings: Bool { meetings.enabled || meetingsSync.isOn || meetings.hasMeetings }

    /// Opens a meeting's or a recording's page at a moment, paused.
    func openLibrary(_ moment: LibraryMoment) {
        libraryMoment = moment
        switch moment.id {
        case .meeting(let meeting):
            meetings.show(meetingID: meeting)
            openSettings(.meetings)
        case .recording(let recording):
            recordings.focusedID = recording
            openSettings(.recordings)
        }
    }

    /// Opens Search with these words.
    func searchLibrary(_ text: String) {
        librarySearch.query = text
        openSettings(.search)
    }
}
