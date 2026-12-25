import GoblinMeetings
import SwiftUI

/// The summary on a recording's page: the overview, key points, then chapters with their points and pictures. Every
/// point goes back to the moment it came from. What the model wrote is shown as plain text, so nothing said or shown in
/// a video can turn into a link. Before there is one, it says who would get what, and offers to write it.
struct RecordingSummarySection: View {
    let page: RecordingPage
    let recording: Recording
    @ObservedObject var controller: RecordingsController
    @ObservedObject var notes: MeetingNotesModel
    let progress: RecordingProgress?
    let openNotesSettings: () -> Void

    /// From the moment it's asked for, before the record says so.
    private var writing: Bool { progress != nil || [.waiting, .running].contains(recording.summary.status) }

    /// Why the last try came to nothing. A person's own Cancel has nothing to explain.
    private var trouble: String? {
        switch recording.summary.status {
        case .failed: recording.summary.message ?? "I couldn't write the summary."
        case .cancelled: recording.summary.message
        default: nil
        }
    }

    /// With the notes model set to None, why there's no summary goes on the line that has Notes Settings, not above it.
    private var stoppedWithoutModel: String? {
        page.summary == nil && notes.choice == .none && recording.summary.status == .cancelled ? recording.summary.message : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if writing {
                HStack(alignment: .bottom) {
                    // The row in the list says the same.
                    MeetingWritingLine(text: progress == nil ? "Writing the summary" : controller.status(recording)?.text ?? "Writing the summary",
                                       goblin: page.summary == nil)
                    Spacer(minLength: 8)
                    Button("Cancel") { controller.cancelSummary(recording.id) }.font(.status)
                }
                .padding(.bottom, 14)
            } else if let trouble, stoppedWithoutModel == nil {
                RecordingNotice {
                    StatusRow(page.summary == nil && recording.summary.status == .failed ? .problem : .waiting, Text(trouble)) {
                        // The controller remembers what was asked for. Before the first one, Write Summary below says who gets it.
                        if page.summary != nil { Button("Try Again") { controller.retry(recording.id, .summary) } }
                    }
                }
                .padding(.bottom, 14)
            } else if page.isStale {
                RecordingNotice {
                    StatusRow(.waiting, Text("The transcript or the pictures changed after I wrote this.")) {
                        Button("Write Again", action: writeAgain).disabled(notes.settings == nil)
                    }
                }
                .padding(.bottom, 14)
            }
            if let summary = page.summary {
                content(summary).opacity(writing ? 0.4 : 1)
                byline(summary).padding(.top, 22)
            } else if writing {
                MeetingPlaceholderLines().accessibilityElement(children: .ignore).accessibilityLabel("Writing the summary")
            } else {
                offer
            }
        }
        .task { await notes.ready() }
    }

    private func writeAgain() {
        controller.summarize(recording.id, style: page.summary?.written.style, ask: page.summary?.written.ask)
    }

    // MARK: Before the first one

    @ViewBuilder private var offer: some View {
        if notes.choice == .none {
            placeholder(stoppedWithoutModel ?? "Choose a notes model and I can write summaries.", button: "Notes Settings…", action: openNotesSettings)
        } else if notes.scanning {
            placeholder("Looking for Codex and Claude Code on this Mac…")
        } else if let settings = notes.settings {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("No summary yet").font(.row.weight(.semibold))
                        Text("I write just this one with \(notes.describe(settings)), which sends its \(evidence) to \(settings.tool.company).")
                            .font(.status).foregroundStyle(GoblinBrand.plateDetail).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button("Write Summary") { controller.summarize(recording.id) }.prominent()
                }
                Hairline()
                Toggle(isOn: $controller.summarizesNew) {
                    Text("Summarize new recordings").font(.status)
                    Text(RecordingAutomaticSummaries.detail(settings)).rowDetail()
                }
                .toggleStyle(PlateToggleStyle()).controlSize(.small)
            }
            .padding(14)
            .overlay(RoundedRectangle(cornerRadius: Radius.plate, style: .continuous).strokeBorder(.primary.opacity(0.12), lineWidth: 1))
        } else if let tool = notes.unlistedTool {
            placeholder("\(tool.title) is signed in, but I couldn't get its models.", button: "Check Again") { notes.refresh() }
        } else {
            placeholder("Install Codex or Claude Code and sign in, and I can write a summary here.", button: "Check Again") { notes.refresh() }
        }
    }

    /// What leaves this Mac.
    private var evidence: String {
        page.turns.isEmpty ? "pictures" : page.moments.isEmpty ? "transcript" : "transcript and pictures"
    }

    private func placeholder(_ text: String, button: String? = nil, action: @escaping () -> Void = {}) -> some View {
        HStack(spacing: 10) {
            Label(text, systemImage: "doc.text").font(.status).foregroundStyle(GoblinBrand.plateDetail).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let button { Button(button, action: action).font(.status) }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .overlay(RoundedRectangle(cornerRadius: Radius.plate, style: .continuous)
            .strokeBorder(.primary.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
    }

    // MARK: The summary

    private func content(_ summary: RecordingSummary) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if !summary.overview.isEmpty {
                Text(verbatim: summary.resolve(summary.overview, names: page.names)).font(.transcript).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    .askWords(summary.overview).askLine(summary.overview)
            }
            if !summary.keyPoints.isEmpty {
                CapsHeader("Key points").accessibilityAddTraits(.isHeader).padding(.top, 22).padding(.bottom, 6)
                ForEach(Array(summary.keyPoints.enumerated()), id: \.offset) { _, point in line(point, summary) }
            }
            ForEach(Array(summary.chapters.enumerated()), id: \.offset) { index, chapter in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: summary.resolve(chapter.title, names: page.names)).font(.cardTitle).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    RecordingTime(at: chapter.start, page: page).padding(.trailing, 5)
                }
                .padding(.top, 24).padding(.bottom, 4)
                ForEach(Array(chapter.points.enumerated()), id: \.offset) { _, point in line(point, summary, shown: chapter.moments) }
                RecordingFigures(chapter: index, ids: chapter.moments, page: page)
            }
            if !summary.written.gaps.isEmpty {
                RecordingNotice {
                    StatusRow(.waiting, Text(gaps(summary.written.gaps))) {
                        // Out of date, the same button is already above.
                        if !page.isStale { Button("Write Again", action: writeAgain).disabled(notes.settings == nil || writing) }
                    }
                }
                .padding(.top, 20)
            }
        }
    }

    /// One point, the picture it rests on unless the chapter shows it anyway, and its time.
    private func line(_ point: RecordingSummary.Point, _ summary: RecordingSummary, shown: [Int] = []) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("•").foregroundStyle(.secondary).frame(width: 16).accessibilityHidden(true)
            Text(verbatim: summary.resolve(point.text, names: page.names)).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).askWords(point.text, point.at)
            if let id = point.moment, !shown.contains(id), let moment = page.moment(id) {
                RecordingPictureButton(moment: moment, page: page, pixels: 320, aspect: page.shape, radius: 4)
                    // A short recording's summary has no chapters, so this is the only place its pictures show.
                    // Upright ones are held to the height of a wide one, or the points would drift apart.
                    .frame(width: summary.chapters.isEmpty ? min(134, 90 * page.shape) : min(56, 62 * page.shape))
                    .alignmentGuide(.firstTextBaseline) { $0[.top] + 13 }
            }
            if let at = point.at { RecordingTime(at: at, page: page).padding(.horizontal, 5) }
        }
        .font(.transcript).padding(.vertical, 3).askLine(point.text, point.at)
    }

    private func gaps(_ spans: [MeetingScreen.Span]) -> String {
        let times = spans.map { "\(MeetingTimeline.clock($0.start))–\(MeetingTimeline.clock($0.end))" }
        let parts = times.count == 1 ? "that part isn't" : "those parts aren't"
        return "I couldn't summarize \(ListFormatter.localizedString(byJoining: times)), so \(parts) covered here."
    }

    private func byline(_ summary: RecordingSummary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(byline(summary.written)).font(.meta).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if !page.earlier.isEmpty {
                Menu(page.earlier.count == 1 ? "1 earlier version" : "\(page.earlier.count) earlier versions") {
                    ForEach(page.earlier) { version in
                        let written = version.summary.written
                        let what = written.ask.map { "“\($0.count > 40 ? String($0.prefix(40)) + "…" : $0)”" } ?? written.style.title
                        Button("Go Back to \(what) · \(written.createdAt.formatted(date: .abbreviated, time: .shortened))") {
                            controller.restoreSummary(version.id, of: recording.id)
                        }
                    }
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.visible).fixedSize()
                .font(.meta).foregroundStyle(GoblinBrand.mossText).disabled(writing)
            }
        }
        .padding(.top, 10)
        .overlay(alignment: .top) { Hairline() }
    }

    /// "Written with GPT-6.2-Sol through Codex · Concise · asked: “…” · from the transcript and pictures · 21:50".
    private func byline(_ written: RecordingSummary.Provenance) -> String {
        let tool = NotesTool(rawValue: written.tool), through = tool?.title ?? written.tool
        let model = written.model.map { id in tool.flatMap { notes.option($0, id) }?.title ?? id }
        // Not how many: `images` counts what was sent, contact sheets too.
        let sources = [page.turns.isEmpty ? nil : "the transcript", written.images > 0 ? "\(page.turns.isEmpty ? "the " : "")pictures" : nil]
        return ["Written with " + (model.map { "\($0) through \(through)" } ?? through), written.style.title, written.ask.map { "asked: “\($0)”" },
                sources.contains { $0 != nil } ? "from " + sources.compactMap { $0 }.joined(separator: " and ") : nil,
                written.createdAt.formatted(date: .abbreviated, time: .shortened)]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

/// While a recording is being worked on: whether it gets a summary once it's ready, like the ones after it, and who
/// would get what. Nothing to show without a notes model; its page offers a summary, or says what's missing, when it's done.
struct RecordingAutomaticSummaries: View {
    @ObservedObject var controller: RecordingsController
    @ObservedObject var notes: MeetingNotesModel

    var body: some View {
        // A stack, since a group with nothing in it never runs its task.
        VStack(spacing: 0) {
            if let settings = notes.settings {
                Toggle(isOn: $controller.summarizesNew) {
                    Text("Summarize new recordings").font(.status)
                    Text(Self.detail(settings)).rowDetail()
                }
                .toggleStyle(PlateToggleStyle()).controlSize(.small)
                .padding(14)
                .overlay(RoundedRectangle(cornerRadius: Radius.plate, style: .continuous).strokeBorder(.primary.opacity(0.12), lineWidth: 1))
                .padding(.top, 16)
            }
        }
        .task { await notes.ready() }
    }

    /// Which recordings go without being asked each time, what's sent, and to whom.
    static func detail(_ settings: NotesSettings) -> String {
        "Only new imports, and any in progress when you turn this on. Sends each one's transcript and pictures to \(settings.tool.company). If the notes model changes, I stop."
    }
}

/// The pictures that illustrate a chapter: one is two-thirds wide, two sit side by side, three or more go in thirds.
struct RecordingFigures: View {
    let chapter: Int
    let ids: [Int]
    let page: RecordingPage

    var body: some View {
        let shown = ids.compactMap(page.moment)
        if !shown.isEmpty {
            ScreenGrid(columns: shown.count == 2 ? 2 : 3, span: shown.count == 1 ? 2 : 1, spacing: 14, rowSpacing: 14) {
                ForEach(shown) { moment in
                    let upright = moment.height > moment.width
                    VStack(alignment: .leading, spacing: 5) {
                        RecordingPictureButton(moment: moment, page: page, pixels: shown.count == 1 ? 1_000 : 700, chapter: chapter)
                            // An upright picture would run down the page at full width.
                            .frame(maxWidth: upright ? 280 * CGFloat(moment.width) / CGFloat(moment.height) : .infinity, alignment: .leading)
                        RecordingVisits(moment: moment, page: page, room: shown.count == 1 ? 5 : 3)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.leading, 24).padding(.top, 8).padding(.bottom, 4)
        }
    }
}

/// Once there's a summary: how long to write it, with which model, and a field to say what to change. Looks and works like
/// the bar under a meeting's notes. The version before is kept, so any of these can be undone.
struct RecordingAskBar: View {
    let page: RecordingPage
    let recording: Recording
    @ObservedObject var controller: RecordingsController
    @ObservedObject var notes: MeetingNotesModel
    /// A summary is being written now.
    let writing: Bool
    let openNotesSettings: () -> Void
    @State private var ask = ""
    @FocusState private var focused: Bool

    private static let suggestions = ["Make it shorter", "Write it as steps", "More detail"]

    private var canWrite: Bool { !notes.scanning && notes.settings != nil && !writing }
    private var style: NotesStyle { page.summary?.written.style ?? notes.style }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if focused, ask.isEmpty, canWrite {
                HStack(spacing: 6) {
                    ForEach(Self.suggestions, id: \.self) { suggestion in
                        Button(suggestion) { send(suggestion) }.buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                    }
                }
                .transition(.opacity)
            }
            HStack(spacing: 8) {
                menu
                field
            }
        }
        .animation(.easeOut(duration: 0.14), value: focused)
    }

    private var menu: some View {
        Menu {
            Section(notes.settings.map { "Write again with \(notes.describe($0)) · sends to \($0.tool.company)" } ?? "Write again") {
                ForEach(NotesStyle.allCases) { choice in
                    Button { controller.summarize(recording.id, style: choice) } label: {
                        if choice == style { Label(choice.title, systemImage: "checkmark") } else { Text(choice.title) }
                    }
                }
                Menu("With Another Model") {
                    ForEach(NotesTool.allCases) { tool in
                        if let options = notes.readyModels[tool] {
                            Section("\(tool.title) · sends to \(tool.company)") {
                                ForEach(options) { option in
                                    Button(option.title) {
                                        let settings = NotesSettings(tool: tool, model: option.id, effort: option.defaultEffort, style: style)
                                        controller.summarize(recording.id, override: settings, style: style)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .disabled(!canWrite)
            Divider()
            Toggle(isOn: $controller.summarizesNew) {
                Text("Summarize New Recordings")
                if let settings = notes.settings { Text(RecordingAutomaticSummaries.detail(settings)) }
            }
            .disabled(notes.settings == nil && !controller.summarizesNew)
            Button("Notes Settings…", action: openNotesSettings)
        } label: {
            Label(style.title, systemImage: "doc.text")
        }
        .menuStyle(.button).buttonStyle(.bordered).buttonBorderShape(.capsule).fixedSize()
        .help("Write the summary again")
        .accessibilityLabel("Write again, now \(style.title)")
    }

    private var prompt: String {
        canWrite ? "Tell me what to change…" : writing ? "Writing…" : notes.scanning ? "Looking for notes models…" : "Choose a notes model to change this"
    }

    private var field: some View {
        let ready = MeetingNotesPrompt.cleanAsk(ask) != nil && canWrite
        return HStack(spacing: 6) {
            TextField(prompt, text: $ask)
                .textFieldStyle(.plain).font(.row).focused($focused)
                .onSubmit { send(ask) }
                .accessibilityLabel("What to change in the summary")
            Button { send(ask) } label: {
                Image(systemName: "arrow.up").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 22, height: 22).background(GoblinBrand.moss.opacity(ready ? 1 : 0.35), in: Circle()).contentShape(Circle())
            }
            .buttonStyle(.plain).disabled(!ready)
            .help("Write the summary again").accessibilityLabel("Write the summary again")
        }
        .padding(.leading, 12).padding(.trailing, 4).frame(height: 30)
        .background(Color(nsColor: .textBackgroundColor), in: Capsule())
        .overlay(Capsule().strokeBorder(focused ? AnyShapeStyle(GoblinBrand.moss) : AnyShapeStyle(.primary.opacity(0.14)), lineWidth: focused ? 1 : 0.5))
        .disabled(!canWrite)
    }

    private func send(_ text: String) {
        guard let clean = MeetingNotesPrompt.cleanAsk(text), canWrite else { return }
        ask = ""
        focused = false
        controller.summarize(recording.id, style: style, ask: clean)
    }
}
