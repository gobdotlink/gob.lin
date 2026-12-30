import AppKit
import Combine
import GoblinEngines
import GoblinMeetings
import os
import SwiftUI
import UniformTypeIdentifiers

/// Recordings in the app: what's in the Library, the one background worker, and everything a person can ask for.
/// Works with Meetings off, and asks for no permission.
@MainActor
final class RecordingsController: ObservableObject {
    /// Newest first.
    @Published private(set) var recordings: [Recording] = []
    /// The recordings being worked on now, with how far they've got: in the background, or having a summary written.
    @Published private(set) var progress: [UUID: RecordingProgress] = [:]
    /// The pictures, while the transcript that `progress` tells of is still on its way.
    @Published private(set) var alongside: [UUID: RecordingProgress] = [:]
    /// Work is waiting for a dictation or a meeting to finish.
    @Published private(set) var yielding: Set<UUID> = []
    /// Bumped whenever a recording's transcript, pictures, names or summary change on disk, so a page reads them again.
    @Published private(set) var revisions: [UUID: Int] = [:]
    /// Bumped when People changed, from a recording or anywhere else, so the page on show looks again at who it hears.
    @Published private(set) var voicesRevision = 0
    /// Bumped when I found out what's on some pictures. Only Search shows that, so no page reads anything again.
    @Published private(set) var sights = 0
    /// The recording the page should select when it opens.
    @Published var focusedID: UUID?
    /// Something that went wrong with an import or an edit, as a sentence for an alert. `RecordingsView` shows it.
    @Published var problem: String?
    /// Write a summary as soon as a new recording is ready. Off until the person turns it on, and off again once the notes
    /// model is another one: they said yes to the one they were shown. Which one it is can take a moment to find out.
    var summarizesNew: Bool {
        get { saidYes && agreedModel != nil && (summaryModel == nil || summaryModel == agreedModel) }
        set {
            if newValue, let summaryModel { remember(summaryModel) }
            saidYes = newValue && summaryModel != nil
        }
    }
    /// To the notes model saved with it, which may not be the one chosen now.
    @Published private var saidYes: Bool { didSet { defaults.set(saidYes, forKey: Self.summarizesNewKey) } }
    static let summarizesNewKey = "recordings.summarizesNew"
    private static let summarizesSinceKey = "recordings.summarizesNew.since"
    private static let summarizesUntilKey = "recordings.summarizesNew.until"
    private static let summarizesWithKey = "recordings.summarizesNew.model"
    /// The notes model the yes is for; nil once notes would have gone to another one, so choosing it again isn't a new yes.
    private var agreedModel: String? { defaults.string(forKey: Self.summarizesWithKey) }
    private static let summarizesWorkingKey = "recordings.summarizesNew.working"

    /// Told to stop, and their work hasn't let go yet.
    @Published private(set) var stopping: Set<UUID> = []
    /// The list has been read once.
    @Published private(set) var loaded = false
    /// What gob.lin itself keeps for every recording, in bytes.
    @Published private(set) var bytes = 0
    /// Why voiceprints of recordings couldn't be deleted. A launch tries again.
    @Published private(set) var voicesFailure: String?
    /// The paste sheet while it's up.
    @Published var linkRequest: LinkRequest?

    enum LinkRequest: Identifiable, Equatable {
        case new
        /// The address of this recording wasn't kept, since it can hold a password: paste it again.
        case again(Recording)
        var id: UUID? { if case .again(let recording) = self { recording.id } else { nil } }
    }

    let store: RecordingStore
    /// The notes model, tools and consent, shared with meetings.
    let notes: MeetingNotesModel
    /// Which speech model writes the transcripts.
    let speechModel: RecordingSpeechModel
    /// A meeting is being recorded, so background work waits. Set by the app model, like the two below.
    var meetingIsRecording: @MainActor () -> Bool = { false }
    /// The dictionary's spellings, for summaries.
    var vocabulary: @MainActor () -> [String] = { [] }
    var onHoardChange: @MainActor (UUID) -> Void = { _ in }
    var onOpenedSearchPicture: @MainActor () -> Void = {}
    /// A recording's transcript or pictures are ready.
    var onReady: @MainActor (Recording) -> Void = { _ in }
    /// People learned or forgot a voice from a recording, so meetings look again.
    var peopleChanged: @MainActor () -> Void = {}
    /// The page has this recording selected and its filter still lists it. Set by the page.
    var isShowing: @MainActor (UUID) -> Bool = { _ in false }

    private let defaults: UserDefaults
    private let servicesEnabled: Bool
    private let speechModels: SpeechModelService?
    private let gate: SpeechPriorityGate
    private let logger = Logger(subsystem: "app.goblin.dictation", category: "recordings")
    private lazy var queue = makeQueue()
    private(set) lazy var importDesk = makeImportDesk()
    /// Launch recovery, then each add after the one before, so the same file dropped twice is found the second time.
    private var adding: Task<Void, Never>?
    /// Finding out what's on pictures, each look after the one before.
    private var looking: Task<Void, Never>?
    /// The stage to run once a link has been pasted again.
    private var wantsLink: [UUID: RecordingStage] = [:]
    private var summaries: [UUID: Task<Void, Never>] = [:]
    /// What the last summary was asked with, so Try Again asks for the same.
    private var summaryRequests: [UUID: SummaryRequest] = [:]
    /// Being deleted: out of the list at once, while their work lets go.
    private var removals: [UUID: Task<Void, Never>] = [:]
    /// In the queue only for voiceprints, which isn't news when it's done.
    private var onlyVoiceprints: Set<UUID> = []
    /// Learning the voices already named, each time after the one before, and after a no has deleted what there was.
    private var learning: Task<Void, Never>?, forgetting: Task<Void, Never>?
    /// What each worker last said, before a model's download is said instead.
    private var reported: [UUID: [RecordingStage: RecordingProgress]] = [:]
    /// A model's first download, while the worker waits for it.
    private var download: (model: String, fraction: Double)?
    private var reads = 0
    private var quitting = false
    private var watching: AnyCancellable?
    private var watchingAccess: AnyCancellable?
    private var startingWithNano: AnyCancellable?
    private var cleanup: AnyCancellable?

    private struct SummaryRequest {
        var override: NotesSettings?
        var style: NotesStyle?
        var ask: String?
    }

    init(defaults: UserDefaults, servicesEnabled: Bool, store: RecordingStore, notes: MeetingNotesModel,
         speechModels: SpeechModelService? = nil, gate: SpeechPriorityGate = SpeechPriorityGate()) {
        self.defaults = defaults
        self.servicesEnabled = servicesEnabled
        self.store = store
        self.notes = notes
        self.speechModels = speechModels
        self.gate = gate
        speechModel = RecordingSpeechModel(defaults: defaults, servicesEnabled: servicesEnabled)
        saidYes = defaults.bool(forKey: Self.summarizesNewKey)
        speechModel.whenQuiet = { [weak self] in
            while self?.mustYield == true { try await Task.sleep(for: .milliseconds(500)) }
        }
        speechModel.dictationUsesNano = { [weak speechModels] in
            guard let speechModels else { return false }
            return [speechModels.selectedModel, speechModels.pendingModel].contains(SpeechModelCatalog.cohereNano)
        }
        if servicesEnabled {
            startingWithNano = speechModels?.$state.filter { $0 == .ready }.sink { [weak self, weak speechModels] _ in
                Task { @MainActor in if speechModels?.selectedModel == SpeechModelCatalog.cohereNano { self?.speechModel.startWithNano() } }
            }
        }
        // It tells before it changes, so this looks right after.
        watching = notes.objectWillChange.sink { [weak self] in
            Task { @MainActor in
                guard let self, let agreed = self.agreedModel, let model = self.summaryModel, model != agreed else { return }
                self.defaults.removeObject(forKey: Self.summarizesWithKey)
                self.defaults.set(Date(), forKey: Self.summarizesUntilKey)
            }
        }
    }

    subscript(_ id: UUID) -> Recording? { recordings.first { $0.id == id } }

    // MARK: Bringing in

    /// Opens the file picker.
    func chooseFiles() {
        guard servicesEnabled else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audiovisualContent]
        panel.allowsMultipleSelection = true
        panel.message = "Choose audio or video. I read your files where they are and never change them."
        panel.prompt = "Import"
        show(panel) { [weak self] in self?.add(files: $0) }
    }

    /// Adds each file and starts on them; one that can't be used is reported and doesn't stop the rest. A file already
    /// here is shown instead of added twice.
    func add(files: [URL]) {
        bringIn { [self] in
            var refused: [String] = []
            var added: UUID?, known: UUID?
            for file in files {
                do {
                    let (id, isNew) = try await bring(file)
                    if isNew { added = added ?? id } else { known = known ?? id }
                } catch { refused.append(error.localizedDescription) }
            }
            if let show = added ?? known { focusedID = show }
            guard !refused.isEmpty else { return }
            problem = refused.prefix(3).joined(separator: "\n") + (refused.count > 3 ? "\nThe same goes for \(refused.count - 3) more." : "")
        }
    }

    /// Adds a pasted link. Throws before anything is fetched when it isn't one gob.lin can use.
    func add(link text: String) throws {
        let link = try RecordingLink(text)
        bringIn { [self] in
            do { focusedID = try await bring(link).id } catch { problem = error.localizedDescription }
        }
    }

    /// Adds one file and starts on it, or finds it already here.
    private func bring(_ file: URL, as id: UUID = UUID()) async throws -> (id: UUID, isNew: Bool) {
        // Off the main thread: a file on a network disk can take a while to answer.
        let reference = try await Task.detached { try RecordingStore.reference(file) }.value
        let source = RecordingSource(name: file.lastPathComponent, file: reference)
        if let here = await store.existing(source), removals[here.id] == nil { return (here.id, false) }
        var recording = Recording(id: id, title: file.deletingPathExtension().lastPathComponent, source: source)
        recording.media = try await RecordingMedia.inspect(file)
        try await store.add(recording)
        queue.add(id)
        return (id, true)
    }

    /// `askedByPerson` is false for what an AI app adds without a yes to that one: what someone stopped then stays stopped.
    private func bring(_ link: RecordingLink, as id: UUID = UUID(), askedByPerson: Bool = true) async throws -> (id: UUID, isNew: Bool) {
        let source = RecordingSource(name: link.site, link: link.saved)
        if let here = await store.existing(source), removals[here.id] == nil {
            // Pasted again because the saved address wasn't enough, or in the hope it works this time.
            if let stage = wantsLink.removeValue(forKey: here.id) ?? (here.fetchesAgain(askedByPerson: askedByPerson) ? .download : nil) {
                await startStage(here.id, stage, link: link)
            }
            return (here.id, false)
        }
        try await store.add(Recording(id: id, title: Self.title(of: link), source: source))
        queue.add(id, link: link)
        return (id, true)
    }

    /// What connected AI apps ask to add, while the person lets them. It goes the same way in as everything else.
    private func makeImportDesk() -> MCPImportDesk {
        let desk = MCPImportDesk(allowed: { [defaults] in defaults.bool(forKey: MCPLibraryAccess.recordingsKey) && defaults.bool(forKey: MCPLibraryAccess.importsKey) },
                                 enqueue: { [weak self] in self?.bringIn($0) }) { [weak self] source, id, approved in
            guard let self else { throw CancellationError() }
            switch source {
            case .file(let file): return try await bring(file, as: id)
            case .link(let link): return try await bring(link, as: id, askedByPerson: approved)
            }
        }
        desk.onApproved = { [weak self] in
            switch $0 {
            case .success(let id): self?.focusedID = id
            case .failure(let error): self?.problem = error.localizedDescription
            }
        }
        return desk
    }

    /// Screenshots don't look for tools on this Mac.
    var canLookForTools: Bool { servicesEnabled }

    /// The recording a link would show instead of adding it again.
    func existing(_ link: RecordingLink) -> Recording? { recordings.first { $0.source.link?.identity == link.saved.identity } }

    private func bringIn(_ work: @escaping @MainActor () async -> Void) {
        guard servicesEnabled, !quitting else { return }
        let before = adding
        adding = Task {
            await before?.value
            await work()
            await reload()
        }
    }

    /// What a link is called until its own title is known.
    private static func title(of link: RecordingLink) -> String {
        let name = link.saved.page.deletingPathExtension().lastPathComponent
        return link.kind == .page || name.isEmpty || name == "/" ? "\(link.site) recording" : name
    }

    private func show(_ panel: NSOpenPanel, then use: @escaping ([URL]) -> Void) {
        NSApp.activate()
        let done: (NSApplication.ModalResponse) -> Void = { if $0 == .OK { use(panel.urls) } }
        // A sheet on the Library window, or on its own when that isn't up or already has one.
        if let window = NSApp.windows.first(where: { $0.isVisible && $0.identifier?.rawValue.hasPrefix("settings") == true }), window.attachedSheet == nil {
            panel.beginSheetModal(for: window, completionHandler: done)
        } else {
            panel.begin(completionHandler: done)
        }
    }

    // MARK: Work

    /// Stops the work on a recording, or takes it out of the queue. What's finished stays.
    func cancel(_ id: UUID) {
        Task { await queue.stop(id) }
    }

    /// Runs a failed or cancelled stage again (a failed download brings the ones after it along).
    func retry(_ id: UUID, _ stage: RecordingStage) {
        if stage == .summary {
            let request = summaryRequests[id]
            summarize(id, override: request?.override, style: request?.style, ask: request?.ask)
        } else { run(id, stage) }
    }

    /// Runs a finished stage again, keeping the last result until the new one is ready.
    func redo(_ id: UUID, _ stage: RecordingStage) { retry(id, stage) }

    /// Runs every stage that failed or was cancelled again, as a row's Try Again does.
    func retry(_ id: UUID) {
        guard let recording = self[id] else { return }
        let stages = [RecordingStage.download, .transcript, .pictures].filter { recording[$0].canRetry }
        if stages.isEmpty, recording.summary.canRetry { retry(id, .summary) } else { stages.forEach { run(id, $0) } }
    }

    private func run(_ id: UUID, _ stage: RecordingStage, link: RecordingLink? = nil) {
        // Work being stopped takes anything asked for now with it.
        guard servicesEnabled, !quitting, !stopping.contains(id) else { return }
        Task { await startStage(id, stage, link: link) }
    }

    private func startStage(_ id: UUID, _ stage: RecordingStage, link: RecordingLink? = nil) async {
        // Work being stopped takes anything asked for now with it.
        guard servicesEnabled, !quitting, !stopping.contains(id) else { return }
        guard let recording = try? await store.recording(id), !recording[stage].isOpen else { return }
        var stages: Set = [stage]
        if let source = recording.source.link {
            // Fetched media expires, so looking at it again starts by fetching it.
            if source.mediaFile == nil { stages.insert(.download) }
            if stages.contains(.download), link == nil, source.needsFreshLink, !queue.hasLink(id) {
                wantsLink[id] = stage
                linkRequest = .again(recording)
                return
            }
        }
        if stages.contains(.download) { stages.formUnion([.transcript, .pictures].filter { recording[$0].canRetry }) }
        do {
            try await store.update(id) { [stages] in $0.wait(for: stages, link: link) }
            onlyVoiceprints.remove(id)
            // Pasting a signed video's link fetches it once without its limit.
            queue.add(id, link: link, once: recording.source.link?.automatic == true)
        } catch { problem = error.localizedDescription }
        await changed(id)
    }

    /// Asks for the file again after it moved.
    func reconnect(_ id: UUID) {
        guard servicesEnabled, let recording = self[id] else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audiovisualContent]
        panel.message = "Where is \(recording.source.name) now?"
        panel.prompt = "Reconnect"
        show(panel) { [weak self] in if let file = $0.first { self?.reconnect(id, to: file) } }
    }

    private func reconnect(_ id: UUID, to file: URL) {
        edit(id) { [self] in
            let facts = try await RecordingMedia.inspect(file)
            try await store.reconnect(id, to: file, duration: facts.duration)
            // What failed for want of the file can run now.
            let recording = try await store.recording(id)
            for stage in [RecordingStage.transcript, .pictures] where recording[stage].status == .failed { run(id, stage) }
        }
    }

    /// Waits while a dictation runs or a meeting records: both come before anything here. The speech engine yields to
    /// dictation by itself; this holds back the rest of the work too.
    private func yield(_ id: UUID) async throws {
        try Task.checkCancellation()
        guard mustYield else { return }
        yielding.insert(id)
        defer { yielding.remove(id) }
        try await giveWay()
    }

    private func giveWay() async throws {
        try Task.checkCancellation()
        // shortcut: looks twice a second while it waits; a signal from the gate and the meeting if that ever shows.
        while mustYield { try await Task.sleep(for: .milliseconds(500)) }
    }

    private var mustYield: Bool { gate.isForegroundActive || meetingIsRecording() }

    private func makeQueue() -> RecordingQueue {
        let downloading: @Sendable (String) -> @Sendable (Double?) -> Void = { [weak self] model in
            { fraction in Task { @MainActor in self?.modelDownload(model, fraction) } }
        }
        // As meetings transcribe what was left for later: dictation's own model when it can, else a copy that goes
        // once the queue is empty. The language is detected, since an import needn't be in the one dictation is in.
        let engine = MeetingSpeechEngine(gate: gate, dictationEngine: { [weak self] in try await self?.sharedEngine() },
                                         shouldYield: { [weak self] in await self?.mustYield ?? false },
                                         onDownload: downloading("speech model"))
        let diarizer = MeetingPostProcessOptions.nemotron(preset: MeetingPostProcessOptions.defaultPreset,
                                                          modelDownload: downloading("model that tells voices apart"),
                                                          pause: { [weak self] in try await self?.giveWay() })
        var processor = RecordingProcessor(store: store, engine: engine, diarizer: diarizer) { [logger] line in logger.info("\(line, privacy: .private)") }
        processor.cohere = { [speechModel] in try await speechModel.transcriber() }
        speechModel.isTranscribing = { [weak self] in
            self?.reported.values.contains { $0[.transcript].map { $0.state == .running } == true } == true
        }
        let queue = RecordingQueue(store: store) { [weak self, processor] id, link, progress in
            try await processor.run(id, link: link, pause: { [weak self] in
                try Task.checkCancellation()
                try await self?.yield(id)
            }, progress: progress)
        }
        queue.onProgress = { [weak self] id, progress in self?.heard(progress, from: id) }
        queue.onChange = { [weak self] id, finished in self?.moved(id, finished: finished) }
        queue.onProblem = { [weak self] error in self?.problem = error.localizedDescription }
        queue.onEmpty = { await engine.unload() }
        return queue
    }

    private func sharedEngine() async throws -> (any PCMSpeechEngine)? {
        guard let speechModels else { return nil }
        let subscription = speechModels.$state.sink { [weak self, weak speechModels] state in
            guard speechModels?.selectedModel.servesMeetings == true else { return }
            if case .preparing(let progress) = state, progress.phase == .downloading {
                self?.modelDownload("speech model", progress.fractionCompleted ?? 0)
            } else {
                // Downloaded, and still to be loaded, which can take minutes.
                self?.modelDownload("speech model", nil)
            }
        }
        defer {
            subscription.cancel()
            modelDownload("speech model", nil)
        }
        return try await speechModels.backgroundEngine()
    }

    /// Finds out what's on the pictures nobody has looked at yet, for search. Nothing waits for it. After a look at 20
    /// recordings the rest is left for the next launch, so a big library isn't gone through all at once.
    private func look(at ids: [UUID]) {
        guard servicesEnabled, !quitting else { return }
        let before = looking
        looking = Task(priority: .utility) { [weak self, store, logger] in
            await before?.value
            var looked = 0
            for id in ids where looked < 20 {
                let found = await RecordingSights.fill(id, in: store, pause: { [weak self] in try await self?.mayLook(at: id) },
                                                       log: { logger.info("\($0, privacy: .private)") })
                if found {
                    looked += 1
                    self?.sights += 1
                }
            }
        }
    }

    /// Waits like `yield`, without saying so on the page: nobody asked for this. Throws when it's no longer any use.
    private func mayLook(at id: UUID) async throws {
        while !quitting, removals[id] == nil {
            guard mustYield else { return }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw CancellationError()
    }

    private func modelDownload(_ model: String, _ fraction: Double?) {
        if let fraction { download = (model, fraction) } else if download?.model == model { download = nil } else { return }
        for id in reported.keys { showProgress(id) }
    }

    private func heard(_ progress: RecordingProgress, from id: UUID) {
        let before = reported[id, default: [:]].updateValue(progress, forKey: progress.stage)
        // What it came to is read from disk first, so a row never says it's waiting its turn on the way there.
        if before?.state != progress.state { Task { await changed(id); showProgress(id) } }
        if progress.state != .ended { showProgress(id) }
    }

    private func showProgress(_ id: UUID) {
        guard let reported = reported[id] else { return }
        // The transcript leads: it's ready first, and it's what most people wait for.
        let open = [RecordingStage.download, .transcript, .pictures].compactMap { reported[$0] }.filter { $0.state != .ended }
        let running = open.filter { $0.state == .running }.map(shown)
        guard let first = running.first ?? open.first else { return }
        if progress[id] != first { progress[id] = first }
        let second = running.dropFirst().first
        if alongside[id] != second { alongside[id] = second }
    }

    private func shown(_ progress: RecordingProgress) -> RecordingProgress {
        var shown = progress
        // Whole percents: a scan can report far more often than a row needs to be drawn.
        shown.fraction = progress.fraction.map { (min(1, max(0, $0)) * 100).rounded(.down) / 100 }
        if progress.stage == .transcript, let download {
            shown.fraction = download.fraction
            shown.detail = "Downloading the \(download.model)"
        }
        return shown
    }

    private func moved(_ id: UUID, finished: Bool) {
        // Only its voices were listened to: nothing in the list changed, and it isn't news.
        if onlyVoiceprints.contains(id) {
            guard !queue.contains(id) else { return }
            onlyVoiceprints.remove(id)
            if finished { voicesChanged() }
            return
        }
        if queue.isStopping(id) { stopping.insert(id) }
        if !queue.contains(id) { reported[id] = nil }
        Task {
            await changed(id)
            // Only once the list has the outcome, so a row never says it's waiting its turn on the way there.
            if !queue.isStopping(id) { stopping.remove(id) }
            if !queue.contains(id), progress[id]?.stage != .summary { (progress[id], alongside[id]) = (nil, nil) }
            if finished { await ready(id) }
            if finished { voicesChanged() }
        }
    }

    // MARK: Editing

    func rename(_ id: UUID, to title: String) { edit(id) { [store] in try await store.rename(id, to: title) } }
    func setFormat(_ id: UUID, _ format: RecordingFormat?) { edit(id) { [store] in try await store.setFormat(format, of: id) } }
    func setTopic(_ id: UUID, _ topic: String, _ on: Bool) { edit(id) { [store] in try await store.setTopic(topic, on, of: id) } }

    /// Every topic to choose from: the ones I know, and the person's own.
    var topics: [String] {
        Set(RecordingCategories.standardTopics + recordings.flatMap { $0.categories?.topics ?? [] }).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Names voices, label → name, all at once.
    func nameSpeakers(_ id: UUID, _ names: [String: String]) {
        edit(id) { [self] in
            defer { voicesChanged() }
            try await store.nameSpeakers(id, names)
            // Voiceprints from before People learned from all through a recording are made again, now they teach it.
            makeVoiceprints(id)
        }
    }

    /// Says voices are music or another sound, not someone, or takes that back.
    func markNotVoices(_ id: UUID, _ labels: [String], _ on: Bool) { edit(id) { [store] in try await store.markNotVoices(id, labels, on) } }

    static let rememberVoicesKey = "recordings.rememberVoices"

    /// Voices in recordings are remembered too, while Remember voices is on. Nil until the person has said: what they
    /// agreed to for meetings covers no recording.
    var remembersVoices: Bool? { defaults.object(forKey: Self.rememberVoicesKey) as? Bool }

    static let coversNamedKey = "recordings.rememberVoices.named"

    /// Whether that yes is for recordings named before it too. Nil for one given before that was part of the question:
    /// it was for recordings as they're added or opened.
    var coversNamed: Bool? { remembersVoices == true ? defaults.object(forKey: Self.coversNamedKey) as? Bool : nil }

    /// Yes makes voiceprints of recordings already named, and of others as they're added or opened; no deletes the ones made.
    func setRemembersVoices(_ on: Bool) {
        objectWillChange.send()
        defaults.set(on, forKey: Self.rememberVoicesKey)
        if on { setCoversNamed(true) } else { forgetting = Task { try? await forgetVoices() } }
    }

    func setCoversNamed(_ on: Bool) {
        objectWillChange.send()
        defaults.set(on, forKey: Self.coversNamedKey)
        learnNamed()
    }

    /// Learns the voices already named in recordings nobody has opened since, when the yes is for those too, and learns
    /// the outdated ones again. One at a time, since each holds its whole sound in memory.
    private func learnNamed() {
        guard servicesEnabled, coversNamed == true else { return }
        let before = learning, forgetting = forgetting
        learning = Task(priority: .utility) {
            await forgetting?.value
            await before?.value
            for id in await store.unlearned() + store.outdated() {
                guard !quitting, coversNamed == true else { return }
                // A cloud drive can have taken one back while the others were listened to.
                guard await store.hasMediaHere(id) else { continue }
                await listen(to: id)
                await queue.finished(id)
            }
        }
    }

    /// People changed: a voice can have another name now, or none.
    func lookAgainAtVoices() { voicesRevision += 1 }

    private func voicesChanged() {
        lookAgainAtVoices()
        peopleChanged()
    }

    /// Deletes every recording's voiceprints, leaving the answer as it is; a failure stays in Settings until it works.
    func forgetVoices() async throws {
        defer { voicesChanged() }
        do {
            try await store.forgetVoices()
            voicesFailure = nil
        } catch {
            voicesFailure = error.localizedDescription
            throw error
        }
    }

    /// Voiceprints for a recording transcribed before its voices were remembered, or outdated ones again. Asked for as it's
    /// opened or named; without someone there, only for the named ones they said yes to.
    func makeVoiceprints(_ id: UUID) {
        guard servicesEnabled else { return }
        Task { await listen(to: id) }
    }

    private func listen(to id: UUID) async {
        // One being worked on makes its own.
        guard await store.needsVoiceprints(id), !quitting, removals[id] == nil, !queue.contains(id) else { return }
        onlyVoiceprints.insert(id)
        queue.add(id)
    }

    /// Keeps the picture at a time in playback.
    func keepPicture(_ id: UUID, at seconds: Double) {
        edit(id) { [store] in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let moment = try await RecordingPictures.capture(try await store.mediaURL(id), at: seconds, reason: .marked, into: folder)
            try await store.addMoments([moment], imagesIn: folder, for: id)
        }
    }

    func deleteFetchedMedia(_ id: UUID) {
        guard self[id]?.isUnfinished == false else { return }
        edit(id) { [store] in try await store.deleteFetchedMedia(id) }
    }

    /// Out of the list and off the disk at once, so a quit can't bring it back. What its work still wrote before it
    /// let go is deleted after.
    func delete(_ id: UUID) {
        guard removals[id] == nil else { return }
        notes.ask.forget(store.directory(id))
        recordings.removeAll { $0.id == id }
        removals[id] = Task {
            try? await store.delete(id)
            summaries[id]?.cancel()
            await queue.stop(id)
            await summaries[id]?.value
            do {
                try await store.delete(id)
                queue.forget(id)
                (progress[id], alongside[id], revisions[id], summaryRequests[id], wantsLink[id]) = (nil, nil, nil, nil, nil)
            } catch { problem = "I couldn't delete that recording. \(error.localizedDescription)" }
            removals[id] = nil
            voicesChanged()
            await reload()
        }
    }

    private func edit(_ id: UUID, _ change: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await change() } catch { problem = error.localizedDescription }
            await changed(id)
        }
    }

    // MARK: Summary

    /// Writes the summary with the chosen notes model, or `override`. Pressing it is the yes to sending the transcript
    /// and pictures to that model.
    func summarize(_ id: UUID, override: NotesSettings? = nil, style: NotesStyle? = nil, ask: String? = nil) {
        summaryRequests[id] = SummaryRequest(override: override, style: style, ask: ask)
        writeSummary(id)
    }

    func cancelSummary(_ id: UUID) { summaries[id]?.cancel() }

    func removePicture(_ moment: Int, fromChapter chapter: Int, of id: UUID) {
        edit(id) { [store] in
            try await store.editSummary(id) { summary in
                if summary.chapters.indices.contains(chapter) { summary.chapters[chapter].moments.removeAll { $0 == moment } }
            }
        }
    }

    /// Puts an answer's lines into the summary, or takes them out again. Returns what was changed.
    func editSummary(_ id: UUID, _ edit: SummaryEdit, of version: Date? = nil) async throws -> SummaryEdit {
        let made = try await store.editSummary(id, edit, of: version)
        await changed(id)
        return made
    }

    func restoreSummary(_ earlier: String, of id: UUID) {
        edit(id) { [store] in
            try await store.restoreSummary(earlier, for: id)
            try await store.update(id) { $0.summary = RecordingWork(.done) }
        }
    }

    /// The model summaries go to now, as saved for `summarizesNew`.
    private var summaryModel: String? { notes.settings.map { "\($0.tool.rawValue)/\($0.model ?? "")" } }

    /// Consent applies only to the model shown when automatic summaries are enabled. What's still being worked on is new
    /// too, since its page is where most people are asked; what's done isn't.
    private func remember(_ model: String) {
        defaults.set(Date(), forKey: Self.summarizesSinceKey)
        defaults.removeObject(forKey: Self.summarizesUntilKey)
        defaults.set(model, forKey: Self.summarizesWithKey)
        defaults.set(recordings.filter(\.isUnfinished).map(\.id.uuidString), forKey: Self.summarizesWorkingKey)
    }

    private var optIn: RecordingSummaryConsent? {
        guard saidYes, let since = defaults.object(forKey: Self.summarizesSinceKey) as? Date else { return nil }
        return RecordingSummaryConsent(since: since, until: defaults.object(forKey: Self.summarizesUntilKey) as? Date, model: agreedModel,
                                       working: Set((defaults.stringArray(forKey: Self.summarizesWorkingKey) ?? []).compactMap(UUID.init(uuidString:))))
    }

    /// Who new recordings go to without being asked each time ("Anthropic"); nil while none do.
    var newSummariesGoTo: String? {
        guard notes.choice != .none, summarizesNew else { return nil }
        return optIn?.model.flatMap { $0.split(separator: "/").first }.flatMap { NotesTool(rawValue: String($0)) }?.company
    }

    /// A recording's background work got to the end: says so, and summarizes it if new ones are.
    private func ready(_ id: UUID) async {
        guard !quitting, removals[id] == nil, let recording = try? await store.recording(id), !recording.isUnfinished,
              recording.transcript.status == .done || recording.pictures.status == .done else { return }
        onReady(recording)
        await summarizeNew(recording)
    }

    /// The one summary a new recording gets by itself, when the person said yes to that.
    private func summarizeNew(_ recording: Recording) async {
        let id = recording.id
        guard optIn?.wants(recording) == true else { return }
        await notes.ready()
        // Finding the tools takes a moment, in which the yes can be taken back or a summary asked for by hand.
        guard !quitting, let now = try? await store.recording(id), let consent = optIn, consent.wants(now) else { return }
        if notes.choice == .none {
            await setSummary(id, RecordingWork(.cancelled, message: "The notes model was set to None, so I didn't summarize this one."))
        } else if let model = summaryModel, model != consent.model {
            summarizesNew = false
            await setSummary(id, RecordingWork(.cancelled, message: "The notes model changed, so I stopped summarizing new recordings by myself."))
        } else { writeSummary(id, under: consent) }
    }

    /// `consent` is the opt-in an automatic summary rests on; nil when the person asked for this one.
    private func writeSummary(_ id: UUID, under consent: RecordingSummaryConsent? = nil) {
        guard servicesEnabled, !quitting, summaries[id] == nil, removals[id] == nil else { return }
        let request = consent == nil ? summaryRequests[id] ?? SummaryRequest() : SummaryRequest()
        // Where the page said it goes. Any change of the notes model before it does stops it, as with a meeting's notes.
        let choice = notes.choice, shown = summaryModel
        progress[id] = RecordingProgress(stage: .summary)
        summaries[id] = Task {
            await notes.ready()
            let model = if let consent { consent.model } else { shown ?? summaryModel }
            let work = await write(id, request) { [self] in
                guard !quitting, notes.choice != .none, consent == nil || optIn == consent else { return false }
                return request.override != nil || (notes.choice == choice && summaryModel == model)
            }
            // Nil when a quit cut it short: the next launch says so.
            if let work { await setSummary(id, work) }
            summaries[id] = nil
            if progress[id]?.stage == .summary { progress[id] = nil }
        }
    }

    /// Writes and saves a summary, and returns what came of it.
    private func write(_ id: UUID, _ request: SummaryRequest, stillWanted: @escaping @MainActor @Sendable () -> Bool) async -> RecordingWork? {
        guard var settings = request.override ?? notes.settings else {
            return RecordingWork(.failed, message: "There's no notes model to write with. Choose one in Settings › Meeting Recording.")
        }
        guard case .ready(let install)? = notes.tools[settings.tool] else {
            let error = notes.tools[settings.tool] == .notInstalled ? MeetingNotesError.notInstalled(settings.tool) : .signedOut(settings.tool)
            return RecordingWork(.failed, message: error.localizedDescription)
        }
        let changed = RecordingWork(.cancelled, message: "The notes model changed, so I stopped before sending anything more.")
        guard stillWanted() else { return quitting ? nil : changed }
        if let style = request.style { settings.style = style }
        if let ask = request.ask { settings.ask = ask }
        await setSummary(id, RecordingWork(.running))
        let run = NotesTools.runner(install)
        do {
            try await RecordingSummaryWriter.write(id, in: store, settings: settings, vocabulary: vocabulary(), runner: { request in
                var request = request
                let proceed = request.proceed
                // Asked right before each request leaves this Mac.
                request.proceed = {
                    guard await proceed() else { return false }
                    return await stillWanted()
                }
                return try await run(request)
            }, progress: { [weak self] progress in
                Task { @MainActor in if let self, self.summaries[id] != nil, self.progress[id] != progress { self.progress[id] = progress } }
            }, log: { [logger] line in logger.info("\(line, privacy: .private)") })
            return RecordingWork(.done)
        } catch {
            guard !quitting else { return nil }
            if Task.isCancelled { return RecordingWork(await store.summary(id) == nil ? .cancelled : .done) }
            if error is CancellationError { return changed }
            if case RecordingError.nameChanged = error { return RecordingWork(.cancelled, message: error.localizedDescription) }
            // The tool's own message can hold anything it chose to say back, so it stays private in the log.
            logger.error("summary failed: \(error.localizedDescription, privacy: .private)")
            return RecordingWork(.failed, message: error.localizedDescription)
        }
    }

    private func setSummary(_ id: UUID, _ work: RecordingWork) async {
        _ = try? await store.update(id) { $0.summary = work }
        await changed(id)
    }

    // MARK: Lifecycle

    /// Once at launch: picks up what a quit cut short.
    func start() {
        let runs = servicesEnabled
        if runs {
            importDesk.open(root: store.root)
            cleanup = Timer.publish(every: 15 * 60, tolerance: 30, on: .main, in: .common).autoconnect().sink { [weak self] _ in
                Task { [weak self] in
                    guard let self, !quitting else { return }
                    let inUse = Set(recordings.map(\.id).filter { isShowing($0) || queue.contains($0) || summaries[$0] != nil })
                    if await store.expireFetchedMedia(excluding: inUse) { await reload() }
                }
            }
            // Turned off in Settings: what an AI app still wanted added goes at once.
            watchingAccess = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.importDesk.recheck() }
        }
        adding = Task {
            if runs {
                if let failure = await store.recover() { voicesFailure = failure.localizedDescription }
                // Pictures from before I looked at them, or from a look a quit cut short.
                look(at: await store.list().map(\.id))
                for recording in await store.list().reversed() where recording.isUnfinished { queue.add(recording.id) }
                learnNamed()
            }
            await reload()
            guard runs, let consent = optIn else { return }
            // Ready just before a quit, so nothing was sent yet. One after the other, and adding doesn't wait for them.
            let left = recordings.filter(consent.wants).map(\.id)
            Task {
                for id in left {
                    if let recording = self[id] { await summarizeNew(recording) }
                    await summaries[id]?.value
                }
            }
        }
    }

    /// Stops promptly. What's unfinished is still waiting on disk, and the next launch picks it up.
    func shutdown() async {
        guard servicesEnabled, !quitting else { return }
        quitting = true
        cleanup = nil
        importDesk.close()
        for summary in summaries.values { summary.cancel() }
        notes.ask.cancelAll()
        // At once, not after the queue: a program that compiles for a minute would outlive the quit.
        let models = Task { await speechModel.shutdown() }
        let closing = Task {
            await notes.ask.saved()
            await queue.quit()
            for summary in summaries.values { await summary.value }
            for removal in removals.values { await removal.value }
            await models.value
        }
        // A fetch asks its tools to stop and ends them after 2 s, so this waits a little longer than that. Work that
        // still won't let go is left where it is: it says `running` on disk, which the next launch reads.
        _ = await MeetingsController.finishes(closing, within: .seconds(3.5))
    }

    /// Reads the list again. A read overtaken by a newer one is dropped.
    func reload() async {
        reads += 1
        let read = reads
        let list = await store.list()
        guard read == reads else { return }
        let next = list.filter { removals[$0.id] == nil }
        if next != recordings { recordings = next }
        loaded = true
        var bytes = 0
        for recording in list { bytes += await store.bytes(recording.id) }
        if read == reads, bytes != self.bytes { self.bytes = bytes }
    }

    private func changed(_ id: UUID) async {
        // This one first: the read of the whole list below can be overtaken by a newer one.
        if let recording = try? await store.recording(id), let index = recordings.firstIndex(where: { $0.id == id }) { recordings[index] = recording }
        revisions[id, default: 0] += 1
        onHoardChange(id)
        // Every way a picture is kept ends here: a scan, one the person kept, one a summary looked up.
        look(at: [id])
        await reload()
    }

    /// Synthetic work for screenshots, where nothing runs.
    func usePreview(progress: [UUID: RecordingProgress], alongside: [UUID: RecordingProgress] = [:], yielding: Bool = false) {
        self.progress = progress
        self.alongside = alongside
        self.yielding = yielding ? Set(progress.keys) : []
    }
}
