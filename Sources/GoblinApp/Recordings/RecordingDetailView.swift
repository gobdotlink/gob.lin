import AppKit
import GoblinMeetings
import SwiftUI

/// One recording, as a document to skim instead of watching it all: its title and where it came from, the video, the
/// summary with its pictures, the questions asked about it, every picture kept, and the transcript. A bar under the page
/// holds playback and a field to change the summary, or to ask in. Every time on the page goes back to that moment in
/// the original.
struct RecordingDetailView: View {
    let recording: Recording
    @ObservedObject var controller: RecordingsController
    /// What the list asks about deleting.
    var deleting: Binding<RecordingsView.Deletion?> = .constant(nil)
    /// Settings › Meeting Recording, where the notes model is chosen.
    var openNotesSettings: () -> Void = {}
    /// Where Search asked to open it; shown once the page loads, paused, then `onShownMoment`.
    var moment: LibraryMoment?
    var onShownMoment: () -> Void = {}
    /// For screenshots: the page as someone left it (a find, the playhead).
    var previewPage: RecordingPage?

    var body: some View {
        // Another recording is another page: its player stops and its find and scroll start over.
        RecordingPageView(recording: recording, controller: controller, revision: (controller.revisions[recording.id] ?? 0) + controller.voicesRevision,
                          progress: controller.progress[recording.id], page: previewPage, deleting: deleting, openNotesSettings: openNotesSettings,
                          moment: moment, onShownMoment: onShownMoment)
            .id(recording.id)
    }
}

private struct RecordingPageView: View {
    let recording: Recording
    let controller: RecordingsController
    /// Bumped when anything of this recording changed on disk, or People learned or forgot a voice from any.
    let revision: Int
    let progress: RecordingProgress?
    @Binding var deleting: RecordingsView.Deletion?
    let openNotesSettings: () -> Void
    let moment: LibraryMoment?
    let onShownMoment: () -> Void

    @State private var page: RecordingPage
    /// The page itself has the keyboard, not a field, button or popover on it.
    @State private var hasKeyboard = false
    /// The transcript beside the page, remembered like an inspector; put away, it closes the page.
    @AppStorage("recordings.transcriptBeside") private var wantsBeside = true
    @Environment(\.undoManager) private var undoManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(recording: Recording, controller: RecordingsController, revision: Int, progress: RecordingProgress?, page: RecordingPage?,
         deleting: Binding<RecordingsView.Deletion?>, openNotesSettings: @escaping () -> Void, moment: LibraryMoment?, onShownMoment: @escaping () -> Void) {
        self.recording = recording
        self.controller = controller
        self.revision = revision
        self.progress = progress
        _deleting = deleting
        self.openNotesSettings = openNotesSettings
        self.moment = moment
        self.onShownMoment = onShownMoment
        _page = State(initialValue: page ?? RecordingPage(recording, controller: controller))
    }

    private struct LoadKey: Equatable {
        var recording: Recording
        var revision: Int
        var reloads: Int
    }

    var body: some View {
        GeometryReader { geometry in
            // Sound alone reads down one page. Beside a video, only where the page keeps a readable width.
            let fits = page.hasVideo && page.hasScript && geometry.size.width - RecordingTranscriptPanel.width >= 380
            let beside = fits && wantsBeside
            let width = geometry.size.width - (beside ? RecordingTranscriptPanel.width : 0)
            HStack(spacing: 0) {
                // In the middle, the way back to an answer would run into Show Current Line, or be under the small video.
                document(beside: beside, narrow: width < 520, wayBackAside: width < (page.isDocked ? 640 : 520))
                if beside { RecordingTranscriptPanel(page: page).transition(.opacity) }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: beside)
            .onChange(of: beside, initial: true) { page.transcriptBeside = beside }
            .toolbar { tools(fits: fits) }
        }
        .task(id: LoadKey(recording: recording, revision: revision, reloads: page.reloads)) {
            await page.load(recording)
            // Before the moment, which is under what was asked when the transcript is on the page.
            await ask.load()
            // A load that was overtaken leaves it to the one after.
            if let moment, page.loaded, !Task.isCancelled {
                page.show(at: moment.at, picture: moment.picture, source: moment.source)
                onShownMoment()
            }
        }
        .onChange(of: undoManager, initial: true) { page.undoManager = $1 }
        .onAppear { ask.beforeOpening = { [weak page] in page?.makeWayForAsk() } }
        .onDisappear {
            page.player.close()
            page.undoManager = nil
        }
        .background { QuickLookAnchor(preview: page.preview, items: page.preview.items) }
        .background { RecordingInput(page: page) }
        // Here and not beside the field, which isn't there to hear it while it's far down the page.
        .background { Button("Find") { page.find(beside: page.transcriptBeside) }.keyboardShortcut("f").disabled(!page.hasScript).opacity(0).accessibilityHidden(true) }
    }

    private func document(beside: Bool, narrow: Bool, wayBackAside: Bool) -> some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        // Not lazy, so the video keeps its place while the page scrolls.
                        top(narrow: narrow).id(Self.top)
                        if page.loaded, page.hasScript, !beside {
                            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                                Section {
                                    RecordingTranscriptRows(page: page, beside: false).padding(.horizontal, -6)
                                } header: {
                                    RecordingTranscriptHeader(page: page).padding(.top, 12).background(GoblinBrand.plate)
                                }
                            }
                            .padding(.top, 16).id(RecordingTranscriptHeader.place)
                        }
                    }
                    .padding(.horizontal, narrow ? 24 : 32).padding(.top, 24).padding(.bottom, 28)
                    .frame(maxWidth: 760, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                .scrollEdgeEffectStyle(.hard, for: .top)
                .onChange(of: page.goesToVideo) { _, show in
                    guard show else { return }
                    page.goesToVideo = false
                    proxy.scrollTo(Self.video)
                }
                .onScrollPhaseChange { _, phase in if !beside, phase == .interacting || phase == .tracking { page.following = false } }
                .background { if !beside { RecordingScroller(page: page, proxy: proxy) } }
                .background { AskScroller(source: askSource, thread: ask, proxy: proxy) { if !beside { page.following = false } } }
                .overlay(alignment: .bottom) { if !wayBackAside, page.player.youTube == nil { AskWayBack(thread: ask).padding(12) } }
                .environment(ask)
                .overlay(alignment: .bottom) {
                    HStack(alignment: .bottom) {
                        if page.player.youTube == nil {
                            VStack(alignment: .leading, spacing: 8) {
                                if wayBackAside { AskWayBack(thread: ask) }
                                if !beside { ShowCurrentLineButton(page: page) }
                            }
                        }
                        Spacer(minLength: 8)
                        RecordingDockedVideo(page: page) {
                            // Or the next line said would scroll the page away again.
                            if !beside { page.following = false }
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { proxy.scrollTo(Self.top, anchor: .top) }
                        }
                    }
                    .padding(12)
                }
            }
            if page.player.youTube != nil {
                // No floating controls over YouTube. Each is padded by itself, so with neither showing this has no height.
                HStack(spacing: 8) {
                    AskWayBack(thread: ask).padding(.vertical, 8)
                    if !beside { ShowCurrentLineButton(page: page).padding(.vertical, 8) }
                }
                .padding(.horizontal, 12)
            }
            if page.loaded { bar(narrow: narrow) }
        }
        // Space and the arrows play and move once the page has the keyboard, as in any player. What's focused on the page
        // or in a popover from it keeps its keys: SwiftUI asks the page first, so it has to pass them on.
        // `RecordingInput` does the same after a click.
        .background { KeyboardReader(isHere: $hasKeyboard) }
        .focusable().focusEffectDisabled()
        .onKeyPress(.space) { key { page.togglePlay() } }
        .onKeyPress(.leftArrow) { key { page.player.skip(-5) } }
        .onKeyPress(.rightArrow) { key { page.player.skip(5) } }
        .frame(maxWidth: .infinity)
    }

    private static let top = "top"
    private static let video = "video"

    private var ask: AskThread { controller.notes.ask.thread(controller.store.directory(recording.id)) }
    private var writing: Bool { progress?.stage == .summary || [.waiting, .running].contains(recording.summary.status) }
    private var askSource: AskSource {
        AskSource(kind: .recording, directory: controller.store.directory(recording.id), notes: controller.notes, summary: page.summary,
                  summaryIsStale: page.isStale, summaryIsBusy: writing, names: page.names,
                  evidence: { [store = controller.store, id = recording.id] in try await store.askEvidence(id) },
                  edit: { [controller, id = recording.id] in try await controller.editSummary(id, $0, of: $1) })
    }

    private func key(_ action: () -> Void) -> KeyPress.Result {
        // A field that has only just got the keyboard isn't in `hasKeyboard` yet.
        guard hasKeyboard, !(NSApp.keyWindow?.firstResponder is NSText), page.playsHere else { return .ignored }
        action()
        return .handled
    }

    @ViewBuilder private func bar(narrow: Bool) -> some View {
        let plays = page.original == .here || page.player.youTube != nil || page.canPlay && (page.hasScript || page.summary != nil
            || !page.moments.isEmpty || recording.download.status == .done && !recording.isUnfinished)
        if plays || page.summary != nil || ask.isOpen {
            VStack(alignment: .leading, spacing: 8) {
                if plays { RecordingPlayerBar(page: page, narrow: narrow) }
                // One field at a time: asking takes the place of changing the summary.
                if ask.isOpen {
                    AskComposer(source: askSource, thread: ask, notes: controller.notes)
                } else if page.summary != nil {
                    RecordingAskBar(page: page, recording: recording, controller: controller, notes: controller.notes,
                                    writing: writing,
                                    openNotesSettings: openNotesSettings)
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(.bar)
            .overlay(alignment: .top) { Hairline() }
        }
    }

    @ViewBuilder private func top(narrow: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            RecordingHeader(page: page, recording: recording)
            if page.loaded {
                RecordingVoices(page: page).padding(.top, page.hasVoices ? 12 : 0)
                if let change = page.change {
                    MeetingChangeLine(message: change.message, warning: change.warning, onUndo: { page.undoChange() },
                                      undoDisabled: change.isRewrite && writing).padding(.top, 14)
                }
                if case .missing(let why, let changed) = page.original { missing(why, changed: changed).padding(.top, 14) }
                // Reconnecting runs what failed for want of the file again, so the notice above covers it.
                if recording.isUnfinished || !page.isMissing {
                    RecordingWorkView(recording: recording, controller: controller, progress: progress).padding(.top, 14)
                }
                if page.hasVideo, page.original == .here {
                    RecordingInlineVideo(page: page).padding(.top, 18)
                } else if case .page = page.original, page.player.youTubeID != nil || !page.moments.isEmpty {
                    RecordingLinkVideo(page: page).padding(.top, 18).id(Self.video)
                }
                if page.hasScript || !page.moments.isEmpty || page.summary != nil, !recording.isUnfinished || page.summary != nil {
                    RecordingSummarySection(page: page, recording: recording, controller: controller, notes: controller.notes,
                                            progress: progress?.stage == .summary ? progress : nil, openNotesSettings: openNotesSettings)
                        .padding(.top, 22)
                }
                AskSection(source: askSource, thread: ask, notes: controller.notes) { at in
                    // With nothing left to play it goes to the words themselves.
                    AskTime(at: at, title: page.canPlay ? page.playTitle(at) : "Show \(MeetingTimeline.clock(at)) in the transcript") {
                        if page.canPlay { page.play(from: at) } else { page.show(at) }
                    }
                }
                if let soon { Text(soon).font(.status).foregroundStyle(GoblinBrand.plateDetail).padding(.top, 16) }
                if recording.isUnfinished, page.summary == nil {
                    RecordingAutomaticSummaries(controller: controller, notes: controller.notes)
                }
                // Without speech the pictures are the transcript, and are all there with the text on them.
                if !page.moments.isEmpty, !page.turns.isEmpty || !page.hasScript { RecordingPicturesSection(page: page, narrow: narrow).padding(.top, 26) }
                if let nothing { Text(nothing).font(.status).foregroundStyle(GoblinBrand.plateDetail).padding(.top, 20) }
            }
        }
    }

    /// While there's nothing to read yet: what will be here.
    private var soon: String? {
        guard recording.isUnfinished, !page.hasScript, page.moments.isEmpty else { return nil }
        let sees = page.hasVideo || recording.media == nil
        let what = sees ? "I transcribe it and find its key pictures on this Mac. They show up here as they're ready."
            : "I transcribe it on this Mac. The transcript shows up here when it's ready."
        return what + (page.original == .here ? " You can play it already." : "")
    }

    /// Everything ran and there's nothing to read: why there's no transcript.
    private var nothing: String? {
        guard !recording.isUnfinished, !page.hasScript, recording.transcript.status == .skipped else { return nil }
        return recording.transcript.message
    }

    private func missing(_ why: String, changed: Bool) -> some View {
        RecordingNotice {
            StatusRow(.waiting, Text(why + (page.hasScript || page.summary != nil ? " Everything I made from it is still here." : ""))) {
                // Another version is another recording, so there's nothing to reconnect.
                if changed { Button("Choose Files…") { controller.chooseFiles() } } else { Button("Reconnect…") { controller.reconnect(recording.id) } }
            }
        }
    }

    @ToolbarContentBuilder private func tools(fits: Bool) -> some ToolbarContent {
        // Apart from the list's Add and Cancel.
        ToolbarSpacer(.fixed)
        ToolbarItem { AskButton(kind: .recording) { ask.open() }.disabled(!page.hasScript) }
        ToolbarSpacer(.fixed)
        ToolbarItemGroup {
            if fits {
                Button(wantsBeside ? "Hide Transcript Panel" : "Show Transcript Panel", systemImage: "sidebar.right") { wantsBeside.toggle() }
                    .keyboardShortcut("t", modifiers: [.command, .option])
                    .help(wantsBeside ? "Move the transcript under the page (⌥⌘T)" : "Show the transcript beside the page (⌥⌘T)")
            } else if page.hasScript {
                // Without room beside the page it's at the end of it.
                Button("Go to Transcript", systemImage: "text.quote") { page.goesToTranscript = true }
                    .keyboardShortcut("t", modifiers: [.command, .option])
                    .help("Go to the transcript, further down (⌥⌘T)")
            }
            RecordingCopyMenu(page: page)
            Button("Export…", systemImage: "square.and.arrow.up") { page.export() }
                .disabled(!page.hasScript && page.summary == nil)
                .help("Save as Markdown or plain text")
            Menu("Delete", systemImage: "trash") { RecordingDeleteItems(recording: recording, deleting: $deleting) }
                .menuIndicator(.hidden)
                .help("Delete the fetched media, or the whole recording")
        }
    }
}

/// Says whether the focusable view around it has the keyboard itself. `focused(_:)` there is also true for anything in it.
private struct KeyboardReader: View {
    @Environment(\.isFocused) private var isFocused
    @Binding var isHere: Bool

    var body: some View { Color.clear.onChange(of: isFocused, initial: true) { isHere = isFocused } }
}

private struct RecordingCopyMenu: View {
    let page: RecordingPage
    @State private var copied = false

    var body: some View {
        Menu(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
            Button("Copy Transcript") { copy(.words) }.disabled(page.turns.isEmpty)
            Button("Copy Summary") { copy(.summary) }.disabled(page.summary == nil)
            Button("Copy All as Markdown") { copy(.everything) }
        }
        .menuIndicator(.hidden)
        .disabled(!page.hasScript && page.summary == nil)
        .help("Copy the transcript, the summary, or both as Markdown")
    }

    private func copy(_ part: RecordingPage.Part) {
        Task {
            guard let text = await page.text(part) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            try? await Task.sleep(for: .seconds(1.6))
            copied = false
        }
    }
}

// MARK: - The top of the page

/// The title, renamed in place once asked to, then when it was added, how long it is, where it came from, and the way
/// back there.
private struct RecordingHeader: View {
    @Bindable var page: RecordingPage
    let recording: Recording
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Group {
                if page.renaming != nil {
                    TextField("Title", text: $page.title, axis: .vertical)
                        .textFieldStyle(.plain).focused($focused)
                        .onAppear {
                            takeKeyboard()
                            // With VoiceOver on, SwiftUI drops that and the list gets the keyboard. Asked again once the
                            // field is there, unless another one, such as Ask's, has taken it since.
                            DispatchQueue.main.async { if !(NSApp.keyWindow?.firstResponder is NSText) { takeKeyboard() } }
                        }
                        .onSubmit(page.saveTitle)
                        .onExitCommand(perform: cancel)
                        .onChange(of: focused) { _, focused in if !focused { page.saveTitle() } }
                        .accessibilityLabel("Recording title")
                        .background {
                            RoundedRectangle(cornerRadius: Radius.control, style: .continuous).strokeBorder(GoblinBrand.moss).padding(-4)
                        }
                } else {
                    Button { page.renaming = page.title } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(page.title).multilineTextAlignment(.leading)
                            // No taller than the title, or everything under it would move when the field takes its place.
                            IconButtonLabel(symbol: "pencil").padding(.vertical, -2)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help("Rename the recording")
                    .accessibilityLabel(page.title).accessibilityHint("Renames the recording")
                    .accessibilityInputLabels(["Rename", page.title]).accessibilityAddTraits(.isHeader)
                }
            }
            // Room for the outline while renaming, there all along so nothing moves.
            .font(.hero).lineLimit(1...3).padding(.bottom, 4)
            Text(details).font(.status).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).truncationMode(.middle).help(details)
            // The way back to the original has a line of its own, and a link keeps it once its media is gone.
            Group {
                if let link = recording.source.link {
                    HStack {
                        Button("Open on \(recording.source.name)", systemImage: "arrow.up.right") { page.openOriginal(link) }
                            .help(link.youTubeID == nil ? link.page.absoluteString : "Open at the current time in your browser")
                        if page.playsYouTube {
                            Text("Use your browser for Premium.").font(.status).foregroundStyle(GoblinBrand.plateDetail)
                        }
                    }
                } else if let file = page.file {
                    Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                }
            }
            .padding(.top, 6)
            RecordingCategoriesButton(recording: recording, controller: page.controller)
        }
        .onAppear { page.title = recording.title }
        // Picking another recording while typing keeps what was typed.
        .onDisappear { page.saveTitle() }
        .onChange(of: recording.title) { _, now in if page.renaming == nil { page.title = now } }
    }

    private var details: String {
        let added = "Added " + recording.addedAt.formatted(.dateTime.day().month(.wide))
        return [recording.media.map { MeetingTimeline.length($0.duration) }, recording.source.name, recording.source.link?.channel, added]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// At once: left for SwiftUI's next pass, it could take the keyboard back from Ask, pressed in between.
    private func takeKeyboard() {
        focused = true
        NSApp.keyWindow?.layoutIfNeeded()
    }

    private func cancel() {
        page.renaming = nil
        page.title = recording.title
    }
}

/// What's being done and what comes after it, or what didn't work, in the words its row in the list uses. Gone once
/// everything is ready.
private struct RecordingWorkView: View {
    let recording: Recording
    @ObservedObject var controller: RecordingsController
    let progress: RecordingProgress?

    private static let stages: [RecordingStage] = [.download, .transcript, .pictures]
    private var stopped: [RecordingStage] { Self.stages.filter { recording[$0].canRetry } }

    var body: some View {
        // The summary says how it's doing where it's written.
        if progress?.stage != .summary, recording.isUnfinished || !stopped.isEmpty, let status = controller.status(recording) {
            RecordingNotice {
                VStack(alignment: .leading, spacing: 9) {
                    StatusRow(status.light, Text(words(status)).monospacedDigit()) {
                        HStack(spacing: 10) {
                            if let progress, progress.state == .running, !controller.yielding.contains(recording.id), controller.canCancel(recording) {
                                bar(progress)
                            }
                            if controller.canCancel(recording) { Button("Cancel") { controller.stopWork(recording) }.fixedSize() }
                            else if controller.canRetry(recording) { Button("Try Again") { controller.retry(recording.id) }.fixedSize() }
                        }
                    }
                    if let alongside {
                        StatusRow(.waiting, Text(RecordingsController.words(alongside)).monospacedDigit()) {
                            // Under the bar above: Cancel there stops both.
                            HStack(spacing: 10) { bar(alongside); Button("Cancel") {}.fixedSize().hidden() }
                        }
                    }
                    ForEach(also, id: \.self) { StatusRow(recording.isUnfinished ? .off : .problem, Text($0)) }
                }
            }
        }
    }

    /// The other of the two that run side by side, while there's nothing holding both up.
    private var alongside: RecordingProgress? {
        controller.canCancel(recording) && !controller.yielding.contains(recording.id) ? controller.alongside[recording.id] : nil
    }

    private func bar(_ progress: RecordingProgress) -> some View {
        ProgressView(value: progress.fraction).progressViewStyle(.linear).tint(GoblinBrand.moss)
            .frame(minWidth: 40, idealWidth: 90, maxWidth: 90).accessibilityLabel(RecordingsController.words(progress))
    }

    /// The row's words, and why.
    private func words(_ status: RecordingStatus) -> String {
        guard !recording.isUnfinished else { return status.text }
        // The reason says what didn't work by itself.
        if let reason = status.reason { return reason }
        guard status.light == .off else { return status.text }
        if stopped.contains(.download) { return status.text + " before I fetched it" }
        return status.text + (stopped == [.transcript] ? " before the transcript was done" : stopped == [.pictures] ? " before the pictures were done"
            : " before the transcript and pictures were done")
    }

    /// What's next, or what else went wrong for another reason.
    private var also: [String] {
        if recording.isUnfinished {
            return Self.stages.filter { recording[$0].status == .waiting && $0 != alongside?.stage }.compactMap { stage in
                switch stage {
                case .download: "Then fetch it from \(recording.source.name)"
                case .transcript: "Then transcribe it"
                case .pictures: "Then find the key pictures"
                case .summary: nil
                }
            }
        }
        let reasons = stopped.filter { recording[$0].status == .failed }.compactMap { recording[$0].message }
        return reasons.dropFirst().filter { $0 != reasons.first }
    }
}

/// A quiet box for something to know or do about the page, as on a meeting's.
struct RecordingNotice<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(.horizontal, 12).padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: Radius.plate, style: .continuous))
    }
}
