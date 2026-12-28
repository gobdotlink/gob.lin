import GoblinMeetings
import SwiftUI

/// Search in the Library: every meeting and recording that has the words, and where. A click opens its page at that
/// moment, paused; coming back finds everything as it was left. Dictations are searched in History.
struct LibrarySearchView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var search: LibrarySearchModel
    @ObservedObject private var meetings: MeetingsController
    @ObservedObject private var recordings: RecordingsController
    @FocusState private var typing: Bool
    @FocusState private var inResults: Bool

    init(model: AppModel) {
        self.model = model
        _search = ObservedObject(wrappedValue: model.librarySearch)
        _meetings = ObservedObject(wrappedValue: model.meetings)
        _recordings = ObservedObject(wrappedValue: model.recordings)
    }

    /// What's looked through, as the title and the field say it.
    private var scope: String { model.showsMeetings ? "Meetings and Recordings" : "Recordings" }

    private var picked: [LibraryResult] { search.meaning.picked }

    private var rows: [LibrarySearchModel.Row] {
        func rows(_ results: [LibraryResult], byMeaning: Bool) -> [LibrarySearchModel.Row] {
            results.flatMap { result in
                let row = LibrarySearchModel.Row(item: result.id, byMeaning: byMeaning)
                return [row] + LibraryResultView.shown(result, unfolded: search.unfolded.contains(row)).map { .init(item: result.id, place: $0, byMeaning: byMeaning) }
            }
        }
        return rows(picked, byMeaning: true) + rows(search.results, byMeaning: false)
    }

    var body: some View {
        Group {
            if search.words.isEmpty { nothingAsked } else { page }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar {
            ToolbarTitle(title: "Search \(scope)")
            ToolbarSpacer(.flexible)
        }
        .searchable(text: $search.query, placement: .toolbar, prompt: "Words, people or titles")
        .searchFocused($typing)
        .onSubmit(of: .search) {
            guard let first = rows.first else { return }
            search.selection = search.selection ?? first
            inResults = true
        }
        .background { Button("Find") { typing = true }.keyboardShortcut("f").opacity(0).accessibilityHidden(true) }
        .onAppear {
            search.refresh()
            // With recording off the list isn't read at launch, and the results take their icons from it.
            if model.showsMeetings, meetings.meetings.isEmpty { meetings.refreshList() }
            // Back from a moment: the arrow keys go on from there.
            DispatchQueue.main.async { if search.selection == nil { typing = true } else { inResults = true } }
        }
        .onDisappear { search.rest() }
        .onChange(of: meetings.meetings) { search.refresh() }
        .onChange(of: recordings.revisions) { search.refresh() }
        .onChange(of: recordings.sights) { search.refresh() }
        .onChange(of: recordings.voicesRevision) { search.refresh() }
        .onChange(of: recordings.recordings) { search.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .meetingsEdited)) { _ in search.refresh() }
    }

    private var nothingAsked: some View {
        ContentUnavailableView {
            Label("Search \(scope)", systemImage: SettingsSection.search.symbol)
        } description: {
            Text("I look through what was said, notes, summaries, people and the text on screen. Your dictations have their own search in History.")
        }
    }

    private var page: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Not lazy, so coming back can scroll to any row. There are 40 results at most.
                VStack(alignment: .leading, spacing: 10) {
                    LibraryMeaningStrip(search: search, notes: search.notes) { model.openSettings(.meetingRecording) }
                    if case .found(let results, let name) = search.meaning, !results.isEmpty {
                        header("Found by meaning", "\(name) picked these, so check them in the original.")
                        list(results, byMeaning: true)
                    }
                    if !search.results.isEmpty {
                        if !picked.isEmpty { header("Matching words") }
                        list(search.results, byMeaning: false)
                    } else if picked.isEmpty {
                        Group {
                            if search.searched == nil { Text("Reading your \(scope.lowercased())…").font(.status).foregroundStyle(.secondary) }
                            else { ContentUnavailableView.search(text: search.words) }
                        }
                        .frame(maxWidth: .infinity).padding(.top, 60)
                    }
                }
                .padding(.horizontal, 28).padding(.top, 6).padding(.bottom, 28)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .scrollEdgeEffectStyle(.hard, for: .top)
            .arrowKeySelection(rows, selection: $search.selection)
            .focused($inResults)
            .onKeyPress(.return) {
                guard let row = search.selection else { return .ignored }
                open(row)
                return .handled
            }
            .onChange(of: search.selection) { _, row in if let row { proxy.scrollTo(row) } }
            .onAppear { if let row = search.selection { DispatchQueue.main.async { proxy.scrollTo(row, anchor: .center) } } }
        }
    }

    private func header(_ title: String, _ detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            CapsHeader(title).accessibilityAddTraits(.isHeader)
            if let detail { Text(detail).font(.meta).foregroundStyle(.secondary) }
        }
        .padding(.leading, 14).padding(.top, 10)
    }

    private func list(_ results: [LibraryResult], byMeaning: Bool) -> some View {
        ForEach(results) { result in
            let row = LibrarySearchModel.Row(item: result.id, byMeaning: byMeaning)
            LibraryResultView(result: result, row: row, selection: search.selection, unfolded: search.unfolded.contains(row), meetings: meetings,
                              recordings: recordings, open: open) { search.unfolded.insert(row) }
        }
    }

    private func open(_ row: LibrarySearchModel.Row) {
        search.selection = row
        if let moment = row.moment(in: row.byMeaning ? picked : search.results) { model.openLibrary(moment) }
    }
}

/// One meeting or recording: what it is, then the places in it that match.
private struct LibraryResultView: View {
    let result: LibraryResult
    let row: LibrarySearchModel.Row
    let selection: LibrarySearchModel.Row?
    let unfolded: Bool
    let meetings: MeetingsController
    let recordings: RecordingsController
    let open: (LibrarySearchModel.Row) -> Void
    let unfold: () -> Void

    /// The places shown before it's unfolded, by their order.
    static func shown(_ result: LibraryResult, unfolded: Bool) -> Range<Int> { 0..<(unfolded ? result.places.count : min(3, result.places.count)) }

    var body: some View {
        let shown = Self.shown(result, unfolded: unfolded)
        Plate(padding: 6) {
            VStack(alignment: .leading, spacing: 0) {
                button(row) {
                    HStack(alignment: .top, spacing: 10) {
                        icon.frame(width: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(result.item.title).font(.row.weight(.semibold)).lineLimit(1)
                            Text(facts).font(.meta).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                            if !result.matched.isEmpty { Text("Matches \(ListFormatter.localizedString(byJoining: result.matched))").font(.meta).lineLimit(1) }
                        }
                    }
                }
                ForEach(shown, id: \.self) { index in
                    let row = LibrarySearchModel.Row(item: result.id, place: index, byMeaning: row.byMeaning)
                    button(row) { place(result.places[index]) }
                        .accessibilityHint(result.places[index].at == nil ? "Opens it" : "Opens it at this moment")
                }
                if shown.count < result.places.count {
                    Button("Show \(result.places.count - shown.count) More", action: unfold)
                        .buttonStyle(.plain).font(.status).foregroundStyle(GoblinBrand.mossText).padding(.leading, 62).padding(.vertical, 6)
                } else if result.placeCount > result.places.count {
                    Text("And \(result.placeCount - result.places.count) more in there.").font(.meta).foregroundStyle(.secondary).monospacedDigit()
                        .padding(.leading, 62).padding(.vertical, 6)
                }
            }
        }
    }

    private func button(_ row: LibrarySearchModel.Row, @ViewBuilder label: () -> some View) -> some View {
        Button { open(row) } label: {
            label().padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(selection == row ? AnyShapeStyle(GoblinBrand.selection) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selection == row ? .isSelected : [])
        .id(row)
    }

    @ViewBuilder private var icon: some View {
        switch result.id {
        case .meeting(let id): if let meeting = meetings.meetings.first(where: { $0.id == id }) { MeetingIcon(meeting: meeting, size: 28) }
        case .recording(let id): if let recording = recordings[id] { thumbnail(recording) }
        }
    }

    private func thumbnail(_ recording: Recording, showing: Int? = nil, width: CGFloat = 44) -> some View {
        RecordingThumbnail(recording: recording, store: recordings.store, revision: recordings.revisions[recording.id] ?? 0, showing: showing, width: width)
    }

    /// "Dec 3, 2026 · 42 min · Zoom".
    private var facts: String {
        [result.item.date.formatted(date: .abbreviated, time: .omitted), result.item.duration >= 1 ? MeetingTimeline.length(result.item.duration) : nil,
         result.item.source].compactMap { $0 }.joined(separator: " · ")
    }

    private func place(_ place: LibraryResult.Place) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(place.at.map(MeetingTimeline.clock) ?? "").font(.status).monospacedDigit().foregroundStyle(GoblinBrand.mossText).frame(width: 44, alignment: .trailing)
            // Big enough to judge the guess by.
            if place.source == .sight, case .recording(let id) = result.id, let recording = recordings[id] {
                thumbnail(recording, showing: place.picture, width: 110)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.words(place)).font(.status).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                Text(Self.source(place)).font(.meta).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private static func words(_ place: LibraryResult.Place) -> AttributedString {
        var text = AttributedString(place.source == .sight ? "Looks like " : place.speaker.map { $0 + ": " } ?? "")
        text.foregroundColor = .secondary
        return place.excerpt.reduce(text) { text, part in
            var part = (AttributedString(part.text), part.isMatch)
            if part.1 { part.0.font = .status.weight(.semibold) }
            return text + part.0
        }
    }

    static func source(_ place: LibraryResult.Place) -> String {
        switch place.source {
        case .transcript: "Transcript"
        case .notes: "Notes"
        case .typedNotes: "Your notes"
        case .screen: "On screen"
        case .summary: "Summary"
        case .sight where place.unchecked.isEmpty: "A guess from the picture"
        case .sight:
            "Partial match, a guess from the picture. I didn't check \(ListFormatter.localizedString(byJoining: place.unchecked.map { "“\($0)”" }))."
        }
    }
}

/// Searching by meaning: who would get what, and the button that sends it. Nothing goes without that click.
private struct LibraryMeaningStrip: View {
    @ObservedObject var search: LibrarySearchModel
    @ObservedObject var notes: MeetingNotesModel
    let openNotesSettings: () -> Void

    var body: some View {
        content
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(RoundedRectangle(cornerRadius: Radius.plate, style: .continuous).strokeBorder(.primary.opacity(0.12), lineWidth: 1))
            .task { await notes.ready() }
    }

    @ViewBuilder private var content: some View {
        if search.meaning == .looking, let settings = notes.settings {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Looking for what you mean with \(notes.describe(settings))…").font(.status).foregroundStyle(GoblinBrand.plateDetail)
                Spacer(minLength: 8)
                Button("Cancel") { search.stopLooking() }
            }
        } else if case .failed(let why) = search.meaning {
            again(.problem, why, button: "Try Again")
        } else if case .found(let results, let name) = search.meaning {
            again(results.isEmpty ? .off : .ready, results.isEmpty ? "\(name) found nothing that fits." : "Searched by meaning with \(name).", button: "Search Again")
        } else if notes.scanning {
            other("Looking for Codex and Claude Code on this Mac…")
        } else if let settings = notes.settings {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text("Don't remember the words?").font(.row.weight(.semibold))
                        InfoButton {
                            Text("\(notes.describe(settings)) suggests other ways to say it. I look for those on this Mac, and it picks from the closest excerpts.")
                            Text("It runs only when you click. It points at places and writes no answer, and it can miss some or pick wrong ones.")
                        }
                    }
                    sharing(settings.tool, settings.tool == .codex ? "Would send" : "Sends")
                }
                Spacer(minLength: 8)
                let button = Button("Search by Meaning") { search.lookForMeaning() }.keyboardShortcut(.return)
                // The next thing to do only when the words found nothing.
                if search.results.isEmpty, search.searched != nil { button.prominent() } else { button }
            }
        } else if notes.choice == .none {
            other("Choose a notes model and I can search by meaning too.", button: "Notes Settings…", action: openNotesSettings)
        } else if let tool = notes.unlistedTool {
            other("\(tool.title) is signed in, but I couldn't get its models.", button: "Check Again") { notes.refresh() }
        } else {
            other("Install Codex or Claude Code and sign in, and I can search by meaning too.", button: "Check Again") { notes.refresh() }
        }
    }

    /// Who would get what. It stands by every button that sends, since the notes model can change between two searches.
    private func sharing(_ tool: NotesTool, _ sends: String) -> some View {
        Text("\(sends) your question to \(tool.recipient), then up to \(LibraryMeaning.excerptLimit) matching excerpts with their titles, dates and speakers.")
            .font(.status).foregroundStyle(GoblinBrand.plateDetail).fixedSize(horizontal: false, vertical: true)
    }

    private func again(_ state: LightState, _ text: String, button: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            StatusRow(state, Text(text)) { Button(button) { search.lookForMeaning() }.disabled(notes.settings == nil) }
            // Under the words, not under the light.
            if let settings = notes.settings { sharing(settings.tool, "Another search would send").padding(.leading, 17) }
        }
    }

    private func other(_ text: String, button: String? = nil, action: @escaping () -> Void = {}) -> some View {
        HStack(spacing: 10) {
            Text(text).font(.status).foregroundStyle(GoblinBrand.plateDetail).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let button { Button(button, action: action) }
        }
    }
}

/// A list's own search found nothing in its titles and names, but someone may have said it.
struct NothingInList: View {
    let text: String
    let search: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("No Results for “\(text)”", systemImage: "magnifyingglass")
        } description: {
            Text("This field only looks at the list, not at what was said.")
        } actions: {
            Button("Search Transcripts Too", action: search)
        }
    }
}
