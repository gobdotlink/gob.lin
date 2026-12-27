import AppKit
import GoblinMeetings
import SwiftUI

/// Recordings in the Library: a list grouped by the day each was added, beside the selected one. The Meetings page's
/// sibling, for files and links brought in.
struct RecordingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var recordings: RecordingsController
    @State private var selectedID: UUID?
    @State private var search = ""
    @State private var filter = Filter.all
    @State private var categories = RecordingCategoryFilter()
    @State private var deleting: Deletion?

    enum Filter: String, CaseIterable {
        case all = "All Recordings", working = "In Progress", unfinished = "Unfinished", audio = "Audio", video = "Video"

        var symbol: String {
            switch self {
            case .all: SettingsSection.recordings.symbol
            case .working: "hourglass"
            case .unfinished: "exclamationmark.triangle"
            case .audio: "waveform"
            case .video: "film"
            }
        }
    }

    enum Deletion { case media(Recording), recording(Recording) }

    init(model: AppModel) {
        self.model = model
        _recordings = ObservedObject(wrappedValue: model.recordings)
    }

    private var list: [Recording] { recordings.recordings }
    private var selected: Recording? { list.first { $0.id == selectedID } }

    private func matches(_ recording: Recording, _ filter: Filter) -> Bool {
        switch filter {
        case .all: true
        case .working: recording.isUnfinished || recordings.progress[recording.id] != nil
        case .unfinished: recordings.canRetry(recording)
        case .audio: recording.media.map { !$0.hasVideo } ?? false
        case .video: recording.media?.hasVideo ?? false
        }
    }

    private var shown: [Recording] {
        let query = search.trimmingCharacters(in: .whitespaces)
        return list.filter { recording in
            matches(recording, filter) && categories.matches(recording) && (query.isEmpty || ([recording.title, recording.source.name, recording.source.link?.channel ?? ""] + (recording.categories?.words ?? []))
                .contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }

    private var days: [(day: Date, recordings: [Recording])] {
        Dictionary(grouping: shown) { Calendar.current.startOfDay(for: $0.addedAt) }.sorted { $0.key > $1.key }.map { ($0.key, $0.value) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let ask = recordings.importDesk.asked.first { ImportRequestRow(ask: ask, desk: recordings.importDesk, summariesGoTo: recordings.newSummariesGoTo) }
            content
        }
            .toolbar {
                ToolbarTitle(title: "Recordings", subtitle: subtitle, leading: 16)
                ToolbarSpacer(.flexible)
                ToolbarItem {
                    Menu("Add", systemImage: "plus") {
                        Button("Choose Files…") { recordings.chooseFiles() }.keyboardShortcut("o")
                        Button("Paste Link…") { recordings.linkRequest = .new }.keyboardShortcut("l")
                        Divider()
                        TranscriptionModelItem(speechModel: recordings.speechModel, dictation: model.speechModels) { model.openRecordingModel() }
                    }
                    .help("Add audio or video from this Mac (⌘O), or from a link (⌘L)")
                }
                if let recording = selected, recordings.canCancel(recording) || recordings.canRetry(recording) {
                    ToolbarSpacer(.fixed)
                    ToolbarItem {
                        if recordings.canCancel(recording) {
                            Button("Cancel", systemImage: "stop.circle") { recordings.stopWork(recording) }
                                .keyboardShortcut(".").help("Stop working on this recording (⌘.)")
                        } else {
                            Button("Try Again", systemImage: "arrow.clockwise") { recordings.retry(recording.id) }
                                .keyboardShortcut("r").help("Do what didn't finish again (⌘R)")
                        }
                    }
                }
            }
            // A toolbar menu's items hear their shortcuts only once it has been opened, so these answer from the start.
            .background {
                Group {
                    Button("Choose Files…") { recordings.chooseFiles() }.keyboardShortcut("o")
                    Button("Paste Link…") { recordings.linkRequest = .new }.keyboardShortcut("l")
                }
                .opacity(0).accessibilityHidden(true)
            }
            .searchable(text: $search, placement: .toolbar, prompt: "Search recordings")
            .scrollEdgeEffectStyle(.hard, for: .top)
            // Filtered when it's asked: one that just finished has left In Progress before the list is drawn again.
            .onAppear { recordings.isShowing = { id in selectedID == id && shown.contains { $0.id == id } } }
            .onDisappear { recordings.isShowing = { _ in false } }
            // Once it's in the list, which takes a moment for what was just added.
            .onChange(of: recordings.focusedID.flatMap { recordings[$0]?.id }, initial: true) { _, focus in
                guard let focus else { return }
                // What was just added shows, whatever the list was narrowed to.
                (selectedID, search, filter) = (focus, "", .all)
                categories.show(recordings[focus])
                recordings.focusedID = nil
            }
            // The list as it is by now: what's above can have widened it in this same update.
            .onChange(of: shown.map(\.id), initial: true) {
                if !shown.contains(where: { $0.id == selectedID }) { selectedID = shown.first?.id }
            }
            .sheet(item: $recordings.linkRequest) { RecordingLinkSheet(recordings: recordings, request: $0) }
            .alert("I couldn't do that", isPresented: Binding(get: { recordings.problem != nil }, set: { if !$0 { recordings.problem = nil } })) {
                Button("OK") { recordings.problem = nil }
            } message: { Text(recordings.problem ?? "") }
            .alert(deletionTitle, isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { deletion in
                switch deletion {
                case .media(let recording): Button("Delete Fetched Media", role: .destructive) { recordings.deleteFetchedMedia(recording.id) }
                case .recording(let recording): Button("Delete Recording", role: .destructive) { recordings.delete(recording.id) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { deletion in
                switch deletion {
                case .media: Text("I'll keep the transcript, pictures and summary, but you can't play it until I fetch it again.")
                case .recording(let recording):
                    Text(recording.source.link == nil ? "This removes its transcript, pictures and summary from this Mac. Your own file stays where it is."
                                                      : "This removes its transcript, pictures, summary and fetched media from this Mac.")
                }
            }
    }

    @ViewBuilder private var content: some View {
        if recordings.loaded, list.isEmpty {
            EmptyRecordingsView(summariesGoTo: recordings.newSummariesGoTo, chooseFiles: { recordings.chooseFiles() }, pasteLink: { recordings.linkRequest = .new })
        } else {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    filters
                    Group {
                        if shown.isEmpty, recordings.loaded {
                            if !search.isEmpty { NothingInList(text: search) { model.searchLibrary(search) } }
                            else { Text(!categories.isEmpty ? "Nothing in those categories here." : filter == .unfinished ? "Everything finished." : filter == .working ? "I'm not working on anything." : "Nothing like that here yet.")
                                .font(.status).foregroundStyle(.secondary) }
                        } else { recordingList }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    storageFooter
                }
                .frame(width: 330)
                Rectangle().fill(.primary.opacity(0.1)).frame(width: 1)
                Group {
                    if let recording = selected {
                        RecordingDetailView(recording: recording, controller: recordings, deleting: $deleting, openNotesSettings: { model.openSettings(.meetingRecording) },
                                            moment: model.libraryMoment.flatMap { $0.id == .recording(recording.id) ? $0 : nil }, onShownMoment: { model.libraryMoment = nil })
                            .id(recording.id)
                    } else {
                        ContentUnavailableView("Pick a recording", systemImage: SettingsSection.recordings.symbol)
                    }
                }
                .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                .background(GoblinBrand.plate)
            }
        }
    }

    private var subtitle: String {
        let total = list.reduce(0) { $0 + ($1.media?.duration ?? 0) }
        let count = "\(list.count.formatted()) \(list.count == 1 ? "recording" : "recordings")"
        return total >= 60 ? "\(count) · \(MeetingTimeline.length(total))" : count
    }

    private var filters: some View {
        Menu {
            ForEach(Filter.allCases, id: \.self) { value in
                if value == .audio { Divider() }
                Button { filter = value } label: {
                    Label("\(value.rawValue) · \(list.filter { matches($0, value) }.count.formatted())", systemImage: filter == value ? "checkmark" : value.symbol)
                }
            }
            RecordingCategoryMenus(recordings: list, filter: $categories)
        } label: {
            HStack {
                Text(filtered).font(.row.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 8)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .help(filtered)
        .accessibilityLabel("Filter recordings: \(filtered)")
        .padding(.horizontal, 16).frame(height: 44)
        .overlay(alignment: .bottom) { Divider() }
    }

    /// "All Recordings · Podcast · no Gaming".
    private var filtered: String {
        ([filter.rawValue] + categories.only.map(\.title).sorted() + categories.hidden.map { "no \($0.title)" }.sorted()).joined(separator: " · ")
    }

    /// What gob.lin itself keeps. A person's own files stay where they are and don't count.
    private var storageFooter: some View {
        let size = ByteCountFormatter.string(fromByteCount: Int64(recordings.bytes), countStyle: .file)
        let fetched = list.contains { $0.source.link?.mediaFile != nil }
        return Text(fetched ? "Fetched media kept about a week · \(size)" : "\(size) used").font(.meta).foregroundStyle(.secondary).monospacedDigit()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 12)
            .overlay(alignment: .top) { Divider() }
    }

    private var recordingList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(days, id: \.day) { group in
                        Text(MeetingDay.title(group.day)).font(.meta.weight(.semibold)).foregroundStyle(.secondary)
                            .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 4)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(Array(group.recordings.enumerated()), id: \.element.id) { index, recording in
                            RecordingRow(recording: recording, status: recordings.status(recording), store: recordings.store,
                                         revision: recordings.revisions[recording.id] ?? 0, selected: recording.id == selectedID)
                                .overlay(alignment: .top) {
                                    if index > 0, recording.id != selectedID, group.recordings[index - 1].id != selectedID {
                                        Hairline().padding(.leading, 66)
                                    }
                                }
                                .id(recording.id)
                                .contentShape(Rectangle())
                                .onTapGesture { selectedID = recording.id }
                                .accessibilityAction { selectedID = recording.id }
                                .accessibilityActions {
                                    if recordings.canCancel(recording) { Button("Cancel") { recordings.stopWork(recording) } }
                                    if recordings.canRetry(recording) { Button("Try Again") { recordings.retry(recording.id) } }
                                }
                                .contextMenu { menu(recording) }
                        }
                    }
                }
                .padding(.horizontal, 6).padding(.bottom, 12)
            }
            .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
            .arrowKeySelection(shown.map(\.id), selection: $selectedID)
            .onChange(of: selectedID) { _, id in if let id { proxy.scrollTo(id) } }
        }
    }

    @ViewBuilder private func menu(_ recording: Recording) -> some View {
        if recordings.canCancel(recording) { Button("Cancel") { recordings.stopWork(recording) } }
        if recordings.canRetry(recording) { Button("Try Again") { recordings.retry(recording.id) } }
        if let link = recording.source.link {
            Button("Open on \(recording.source.name)") { NSWorkspace.shared.open(link.page) }
        } else {
            Button("Show in Finder") { reveal(recording) }
        }
        Divider()
        RecordingDeleteItems(recording: recording, deleting: $deleting)
    }

    private func reveal(_ recording: Recording) {
        Task {
            do { NSWorkspace.shared.activateFileViewerSelecting([try await recordings.store.mediaURL(recording.id)]) }
            catch { recordings.problem = error.localizedDescription }
        }
    }

    private var deletionTitle: String {
        switch deleting {
        case .media(let recording): "Delete the fetched media for \(recording.title)?"
        case .recording(let recording): "Delete \(recording.title)?"
        case nil: ""
        }
    }
}

/// The way from Add to the choice of model, with the one new recordings get now under it.
private struct TranscriptionModelItem: View {
    @ObservedObject var speechModel: RecordingSpeechModel
    @ObservedObject var dictation: SpeechModelService
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            Text("Transcription Model…")
            Text(RecordingModelSection.name(of: speechModel.active, dictation: dictation.selectedModel))
        }
    }
}

/// A file or a link a connected AI app wants added, with where it is. One at a time; the next shows once this is answered.
struct ImportRequestRow: View {
    let ask: MCPImportDesk.Ask
    let desk: MCPImportDesk
    /// The company new recordings go to for a summary by themselves; nil when none do.
    var summariesGoTo: String?
    /// The one whose buttons answer: not in its first moment, when a click was meant for what was there before.
    @State private var ready: UUID?

    var body: some View {
        StatusRow(.waiting, Text("\(wish) \(rest)")) {
            HStack(spacing: 8) {
                Button("Don't Add") { desk.decline(ask.id) }
                Button("Add") { desk.approve(ask.id) }
            }
            .foregroundStyle(.primary).disabled(ready != ask.id)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        // The page's own least width. The window asks how small it can get at no width at all, where the words would wrap
        // a letter a line and push the whole page, these buttons too, out of the window.
        .frame(minWidth: 751)
        .overlay(alignment: .bottom) { Divider() }
        .task(id: ask.id) {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { ready = ask.id }
        }
    }

    private var wish: Text {
        let place = Text(verbatim: ask.place).fontWeight(.semibold)
        return switch ask.source {
        case .file: Text("An AI app wants to add \(place).")
        case .link: Text("An AI app wants me to fetch \(place).")
        }
    }

    private var rest: String {
        let more = desk.asked.count - 1
        return [ask.hidesQuery ? "I don't show the rest of the address, since it can be a password." : nil,
                "I transcribe it on this Mac, and AI apps can read what I make of it.",
                summariesGoTo.map { "Its transcript and pictures then go to \($0) for a summary." },
                more > 0 ? "\(more) more after this." : nil].compactMap(\.self).joined(separator: " ")
    }
}

/// What can be deleted of a recording, for its row's menu and its page's. Each asks first.
struct RecordingDeleteItems: View {
    let recording: Recording
    @Binding var deleting: RecordingsView.Deletion?

    var body: some View {
        if let link = recording.source.link {
            Button("Delete Fetched Media…") { deleting = .media(recording) }.disabled(recording.isUnfinished || link.mediaFile == nil)
        }
        Button("Delete Recording…", role: .destructive) { deleting = .recording(recording) }
    }
}

/// Nothing brought in yet: a rare surface, so the full goblin, quill out and ready to write.
struct EmptyRecordingsView: View {
    /// The company new recordings go to for a summary by themselves; nil when none do.
    var summariesGoTo: String?
    var chooseFiles: () -> Void = {}
    var pasteLink: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            PixelSprite(sprite: .look, scale: 2)
                .overlay(alignment: .bottomLeading) { PixelSprite(sprite: .quill, scale: 2).offset(x: -4, y: 6) }
            Text("Give me something to listen to.").font(.cardTitle).padding(.top, 18)
            Text("Drop audio or video anywhere in this window, or paste a link. I'll write down what's said and keep the pictures that matter.")
                .foregroundStyle(.secondary).frame(maxWidth: 380).padding(.top, 4)
            HStack(spacing: 10) {
                Button(action: chooseFiles) { Label("Choose Files…", systemImage: "folder") }.prominent()
                Button(action: pasteLink) { Label("Paste Link…", systemImage: "link") }
            }
            .controlSize(.large).buttonBorderShape(.capsule).padding(.top, 18)
            Text(summariesGoTo.map { "I transcribe on this Mac, then send each one's transcript and pictures to \($0) for a summary." }
                ?? "Everything stays on this Mac unless you ask for a summary.")
                .font(.meta).foregroundStyle(GoblinBrand.plateDetail).frame(maxWidth: 380).padding(.top, 8)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
