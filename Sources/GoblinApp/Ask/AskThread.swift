import AppKit
import GoblinMeetings
import Observation
import os

/// The meeting or recording a page asks about: where its questions are kept, how to read it, and its notes or summary.
@MainActor struct AskSource {
    let kind: AskEvidence.Kind
    let directory: URL
    let notes: MeetingNotesModel
    /// What's shown on the page, for answers to go into; nil before there is one.
    var summary: (any EditableSummary)?
    /// The transcript was made again since the summary was written, so its voices may be numbered differently.
    var summaryIsStale = false
    /// It's being written right now, which would replace any change made to it.
    var summaryIsBusy = false
    /// Label → the voice's current name.
    var names: [String: String] = [:]
    /// How a line as stored reads in `summary`, such as with a meeting's spelling fixes.
    var reading: (String) -> String = { $0 }
    let evidence: @Sendable () async throws -> AskEvidence
    /// Changes lines of the summary, shows them on the page, and returns what was changed. With a date, only the version
    /// written then is changed.
    let edit: @MainActor (SummaryEdit, Date?) async throws -> SummaryEdit

    /// "notes" or "summary".
    var summaryName: String { kind == .meeting ? "notes" : "summary" }

    /// "Added 5 key points."
    func said(_ changes: [SummaryEdit.Change]) -> String {
        func count(_ number: Int, _ noun: String) -> String { "\(number) \(noun)\(number == 1 ? "" : "s")" }
        let added = changes.filter { $0.before == nil }.count, reworded = changes.count - added
        let new = count(added, kind == .meeting ? "line" : "key point")
        return reworded == 0 ? "Added \(new)\(kind == .meeting ? " to the notes" : "")." : "Reworded \(count(reworded, "line"))\(added == 0 ? "" : " and added \(new)")."
    }

    /// Where Apply puts these, in words that find the place on the page.
    func place(_ changes: [SummaryEdit.Change]) -> String {
        let added = changes.filter { $0.before == nil }.count
        let place = kind == .meeting ? "under “\(MeetingNotes.addedHeading)”" : "at the end of Key points"
        return added == changes.count ? "Apply adds \(added == 1 ? "this" : "these") \(place)."
            : added == 0 ? "Apply rewords \(changes.count == 1 ? "this line where it is" : "these lines where they are")."
            : "Apply rewords lines where they are, and adds new ones \(place)."
    }
}

/// Every conversation open since launch, one per meeting or recording, so a question keeps running and a draft stays
/// while the person looks at something else. What was answered is kept in the source's own folder.
@MainActor final class AskThreads {
    private var threads: [String: AskThread] = [:]

    func thread(_ directory: URL) -> AskThread {
        if let thread = threads[directory.path] { return thread }
        let thread = AskThread(directory: directory)
        threads[directory.path] = thread
        return thread
    }

    /// The meeting or recording was deleted, and its folder with it.
    func forget(_ directory: URL) {
        let thread = threads.removeValue(forKey: directory.path)
        thread?.cancel()
        thread?.leave()
    }

    func cancelAll() { for thread in threads.values { thread.cancel() } }

    /// What was answered or cleared so far is on disk.
    func saved() async { for thread in threads.values { await thread.saving?.value } }
}

/// The questions asked about one meeting or recording, and the one being answered.
@MainActor @Observable final class AskThread {
    enum Work: Equatable {
        case asking(String)
        /// Working out what an answer changes in the summary.
        case rewriting(UUID)
    }

    struct Failure: Equatable {
        /// What was being done, for Try Again; nil when trying again wouldn't help.
        var work: Work?
        var message: String
    }

    /// What Add or Rewrite would change, before it does.
    struct Preview: Equatable {
        var answer: UUID
        /// The version of the summary it was worked out for, the only one it's applied to.
        var version: Date
        var edit: SummaryEdit
        /// Changes the person unticked.
        var skipped: Set<UUID> = []

        var chosen: SummaryEdit { SummaryEdit(changes: edit.changes.filter { !skipped.contains($0.id) }) }
    }

    /// Something an answer put in, as ⌘Z has it: each on its own, so undoing one leaves the others to undo.
    private final class Applied {
        let edit: SummaryEdit
        init(_ edit: SummaryEdit) { self.edit = edit }
    }

    let directory: URL
    private(set) var answers: [SourceAnswer] = []
    private(set) var loaded = false
    /// The transcript as it is now; answers from another one can't change the summary.
    private(set) var revision: String?
    var draft = ""
    /// The bar under the page asks questions, in place of its field for changing the summary.
    private(set) var isOpen = false
    /// Bumped to bring the latest question into view.
    private(set) var returns = 0
    /// Put the keyboard in the field, once it's there.
    var startsTyping = false
    /// What the page does before the field gets the keyboard: ends anything else there that has it or is about to.
    @ObservationIgnored var beforeOpening: (() -> Void)?
    /// The conversation is on screen.
    var isInView = false
    var work: Work?
    var failure: Failure?
    var preview: Preview?
    /// The answer whose preview just opened or whose change just went in, until the page has its Apply or its Undo in view.
    var confirming: UUID?
    /// Lines of the summary an answer put there, lit for a moment after Show in Summary, which leads to the first.
    private(set) var shown: [SummaryEdit.Line] = []
    /// Bumped to bring them into view.
    private(set) var shows = 0
    /// The answer that led there, to go back to.
    private(set) var origin: UUID?
    /// Answers whose end, where that button is, is on screen.
    private var seen: Set<UUID> = []
    /// The window's, while this conversation's page is showing.
    @ObservationIgnored weak var undoManager: UndoManager?
    /// What ⌘Z can still take out, oldest first. Kept here, as an undo manager doesn't keep its targets.
    @ObservationIgnored private var undoable: [Applied] = []
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var showing: Task<Void, Never>?
    @ObservationIgnored fileprivate var saving: Task<Void, Never>?
    @ObservationIgnored private let logger = Logger(subsystem: "app.goblin.dictation", category: "ask")

    init(directory: URL) { self.directory = directory }

    var isEmpty: Bool { answers.isEmpty && work == nil && failure == nil }

    /// Reads what was asked before, once, and which transcript this is, each time the page loads.
    func load() async {
        let directory = directory
        let (saved, revision) = await Task.detached { (SourceChat.read(directory), MeetingNotesFile.sourceHash(directory)) }.value
        self.revision = revision
        guard !loaded else { return }
        answers = saved
        loaded = true
    }

    /// Shows the field, or comes back to it and to the latest answer from wherever a citation led. From an answer's lines
    /// in the summary, it's back to that answer.
    func open() {
        beforeOpening?()
        isOpen = true
        startsTyping = true
        back()
        // What's typed next can be waiting already, and would go to what has the keyboard now, such as the title.
        NSApp.keyWindow?.layoutIfNeeded()
    }

    /// The same, leaving the field as it is.
    func back() { returns += 1 }

    func close() { isOpen = false }

    /// The page went. ⌘Z on the next one mustn't change this one's summary; the Undo under each answer still can.
    func leave() {
        isInView = false
        confirming = nil
        seen = []
        stopShowing()
        for change in undoable { undoManager?.removeAllActions(withTarget: change) }
        undoable = []
        undoManager = nil
    }

    func cancel() { task?.cancel() }

    // MARK: Asking

    static func question(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || text.count > SourceAsk.maximumQuestion ? nil : text
    }

    func ask(_ text: String, _ source: AskSource) {
        guard loaded, work == nil, let question = Self.question(text), let settings = source.notes.settings else { return }
        if draft == text { draft = "" }
        run(.asking(question), source, settings) { [weak self] runner, proceed in
            let evidence = try await source.evidence()
            let answer = try await SourceAsk.answer(question, from: evidence, after: self?.answers ?? [], settings: settings, runner: runner, proceed: proceed)
            // Stopped just as it arrived: the question is back in the field.
            try Task.checkCancellation()
            guard let self else { return }
            revision = evidence.revision
            answers.append(answer)
            save()
            AccessibilityNotification.Announcement(answer.points.isEmpty ? "I couldn't find that." : "Answered.").post()
        }
        stopShowing()
        returns += 1
    }

    func tryAgain(_ source: AskSource) {
        guard let work = failure?.work else { return }
        switch work {
        case .asking(let question): ask(question, source)
        case .rewriting(let id): if let answer = answers.first(where: { $0.id == id }) { rewrite(answer, source) }
        }
    }

    /// One request at a time. The model the person was shown has to be the one it goes to: a change in Settings while
    /// it gets ready stops it, and so does the source being deleted, which sync can do too.
    private func run(_ work: Work, _ source: AskSource, _ settings: NotesSettings,
                     _ body: @escaping @MainActor (@escaping NotesModelRunner, @escaping @Sendable () async -> Bool) async throws -> Void) {
        let notes = source.notes, choice = notes.choice, kind = source.kind, directory = directory
        failure = nil
        preview = nil
        guard case .ready(let install) = notes.tools[settings.tool] else {
            failure = Failure(work: work, message: (notes.tools[settings.tool] == .notInstalled ? MeetingNotesError.notInstalled(settings.tool)
                : .signedOut(settings.tool)).localizedDescription)
            return
        }
        let wanted: @MainActor @Sendable () -> Bool = {
            let now = notes.settings
            return notes.choice == choice && now?.tool == settings.tool && now?.model == settings.model && (kind == .recording || notes.meetingsEnabled())
                && FileManager.default.fileExists(atPath: directory.path)
        }
        self.work = work
        task = Task {
            do {
                try await body(NotesTools.runner(install), { await wanted() })
            } catch {
                if error is CancellationError || Task.isCancelled {
                    if case .asking(let question) = work, draft.isEmpty { draft = question }
                } else {
                    failure = Failure(work: work, message: Self.message(error))
                    // The tool's own message can hold anything it chose to say back, so it stays private in the log.
                    logger.error("ask failed: \(error.localizedDescription, privacy: .private)")
                }
            }
            self.work = nil
        }
    }

    static func message(_ error: any Error) -> String {
        switch error {
        case MeetingNotesError.failed(let tool, let message): "\(tool.title) couldn't answer: \(message)"
        case MeetingNotesError.unreadableAnswer: "The answer came back in a shape I couldn't read."
        case MeetingNotesError.noTranscript: "There's no transcript to ask about yet."
        case RecordingError.nameChanged: "A speaker's name changed, so I stopped before sending anything else."
        default: error.localizedDescription
        }
    }

    func clear() {
        cancel()
        stopShowing()
        (answers, failure, preview) = ([], nil, nil)
        save()
    }

    /// In order, so an older save can't land on a newer one.
    private func save() {
        let answers = answers, directory = directory, before = saving
        saving = Task {
            await before?.value
            do { try await Task.detached { try SourceChat.write(answers, to: directory) }.value } catch {
                // Deleted meanwhile, there's nowhere to keep it and nothing to say.
                guard FileManager.default.fileExists(atPath: directory.path) else { return }
                failure = Failure(work: nil, message: "I couldn't save these questions. \(error.localizedDescription)")
            }
        }
    }

    // MARK: Into the summary

    /// Only an answer from the transcript as it is now, with a summary to put it in.
    func canChangeSummary(_ answer: SourceAnswer, _ source: AskSource) -> Bool {
        source.summary != nil && !answer.points.isEmpty && answer.evidence == revision
    }

    /// Only a summary from this transcript too: an older one's voices can be numbered differently, so a rewrite could put one
    /// person's words under another's name. It's due to be written again anyway.
    func canRewrite(_ answer: SourceAnswer, _ source: AskSource) -> Bool {
        canChangeSummary(answer, source) && !source.summaryIsStale
    }

    /// Trying again does what failed, so a rewrite only while one is still offered.
    func canTryAgain(_ source: AskSource) -> Bool {
        switch failure?.work {
        case .asking: true
        case .rewriting(let id): answers.contains { $0.id == id && canRewrite($0, source) }
        case nil: false
        }
    }

    /// What this answer changed is still in the summary, which may have been written again since.
    func applied(_ answer: SourceAnswer, _ source: AskSource) -> SummaryEdit? {
        guard let summary = source.summary else { return nil }
        return answer.applied.last { $0.isIn(summary, reading: source.reading) }
    }

    /// Leads to the lines this answer put in the summary, wherever on the page they are.
    func show(_ answer: SourceAnswer, _ source: AskSource) {
        guard let summary = source.summary, let edit = applied(answer, source) else { return }
        showing?.cancel()
        let changes = edit.changes(in: summary, reading: source.reading)
        // New lines are the ones to look for; reworded ones are where they were.
        shown = (changes.filter { $0.before == nil } + changes.filter { $0.before != nil }).compactMap(\.after)
        origin = answer.id
        shows += 1
        showing = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            shown = []
            // They fit on screen together, so there was nowhere to come back from.
            if !isAway { origin = nil }
        }
    }

    /// The person followed an answer into the summary, and it's off screen now.
    var isAway: Bool { origin.map { !seen.contains($0) } ?? false }

    func sees(_ answer: UUID, _ visible: Bool) {
        if visible { seen.insert(answer) } else { seen.remove(answer) }
        if visible, origin == answer { origin = nil }
    }

    private func stopShowing() {
        showing?.cancel()
        (shown, origin) = ([], nil)
    }

    func add(_ answer: SourceAnswer, _ source: AskSource) {
        guard work == nil, let summary = source.summary else { return }
        failure = nil
        confirming = answer.id
        preview = Preview(answer: answer.id, version: summary.writtenAt,
                          edit: .adding(answer, to: summary, names: source.names, sameVoices: !source.summaryIsStale, reading: source.reading))
    }

    func rewrite(_ answer: SourceAnswer, _ source: AskSource) {
        guard work == nil, canRewrite(answer, source), let summary = source.summary, let settings = source.notes.settings else { return }
        run(.rewriting(answer.id), source, settings) { [weak self] runner, proceed in
            let evidence = try await source.evidence()
            // The transcript was made again since, as it can be before Try Again. The answer says so, and offers Ask Again.
            guard evidence.revision == answer.evidence else { self?.revision = evidence.revision; return }
            let edit = try await SourceAsk.rewrite(summary, with: answer, from: evidence, settings: settings, runner: runner, proceed: proceed)
            try Task.checkCancellation()
            self?.preview = Preview(answer: answer.id, version: summary.writtenAt, edit: edit)
        }
    }

    func apply(_ source: AskSource) {
        guard let preview, !source.summaryIsBusy, !preview.chosen.changes.isEmpty else { return }
        self.preview = nil
        Task {
            do {
                let made = try await source.edit(preview.chosen, preview.version)
                guard !made.changes.isEmpty, let index = answers.firstIndex(where: { $0.id == preview.answer }) else {
                    failure = Failure(work: nil, message: "The \(source.summaryName) changed meanwhile, so I left \(source.kind == .meeting ? "them" : "it") alone. Try once more.")
                    return
                }
                answers[index].applied.append(made)
                confirming = preview.answer
                save()
                AccessibilityNotification.Announcement(source.said(made.changes)).post()
                let left = preview.chosen.changes.count - made.changes.count
                if left > 0 { failure = Failure(work: nil, message: "\(left == 1 ? "One line" : "\(left) lines") changed meanwhile, so I left \(left == 1 ? "it" : "them") alone.") }
                guard let undoManager else { return }
                let change = Applied(made)
                undoable.append(change)
                undoManager.registerUndo(withTarget: change) { change in MainActor.assumeIsolated { self.undo(change, source) } }
                undoManager.setActionName("Change \(source.summaryName.capitalized)")
            } catch { failure = Failure(work: nil, message: error.localizedDescription) }
        }
    }

    /// Takes out what an answer put in this version of the summary.
    func undo(_ id: UUID, _ source: AskSource) {
        guard let answer = answers.first(where: { $0.id == id }), let edit = applied(answer, source) ?? answer.applied.last else { return }
        undo(undoable.last { $0.edit == edit } ?? Applied(edit), source)
    }

    /// What was applied is remembered all the same: whether it's in the summary is seen from the summary (`applied`),
    /// which can be another version by now, or go back to the one that has it.
    private func undo(_ change: Applied, _ source: AskSource) {
        failure = nil
        Task {
            do {
                guard try await source.edit(change.edit.reversed, nil).changes.isEmpty else {
                    // Done, so ⌘Z moves on to the change before it.
                    undoable.removeAll { $0 === change }
                    undoManager?.removeAllActions(withTarget: change)
                    return
                }
                failure = Failure(work: nil, message: "That isn't in the \(source.summaryName) anymore. An earlier version can still have it.")
            } catch { failure = Failure(work: nil, message: error.localizedDescription) }
        }
    }

    /// Said beside a rewrite's Undo when the version it replaced has something from an answer, which no rewrite carries over.
    func left(in version: any EditableSummary) -> String? {
        answers.contains { $0.applied.contains { $0.isIn(version) } } ? "Edits from Ask are in the previous version." : nil
    }
}
