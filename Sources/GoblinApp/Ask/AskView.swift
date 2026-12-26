import GoblinMeetings
import SwiftUI

/// The questions asked about a meeting or recording, under its notes or summary: each with its answer, and under every
/// point the moments it rests on. An answer can go into the notes, once the person has seen what would change, and then
/// leads to where it went. The field to ask in is in the bar under the page (`AskComposer`), so it stays put while a time
/// leads somewhere else.
struct AskSection<Times: View>: View {
    let source: AskSource
    let thread: AskThread
    @ObservedObject var notes: MeetingNotesModel
    /// A time as the page's own summary shows it.
    @ViewBuilder let time: (Double) -> Times
    @Environment(\.undoManager) private var undoManager
    @State private var clearing = false
    /// The question VoiceOver goes back to.
    @AccessibilityFocusState private var heard: UUID?

    /// The question to come back to.
    static var latest: String { "ask-latest" }
    /// The end of an answer: what can be done with it, or that it's in the summary.
    static func end(_ answer: UUID) -> String { "ask-end-\(answer.uuidString)" }
    /// Apply, under what an answer would change.
    static func apply(_ answer: UUID) -> String { "ask-apply-\(answer.uuidString)" }

    var body: some View {
        if !thread.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline) {
                    CapsHeader("Your questions").accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    if !thread.answers.isEmpty {
                        Button { clearing = true } label: { AskLabel("Clear…") }.buttonStyle(.plain)
                            .help("Delete these questions and answers")
                    }
                }
                ForEach(thread.answers) { answer in
                    row(answer).id(answer.id == thread.answers.last?.id && !isAsking ? Self.latest : answer.id.uuidString)
                }
                if isAsking { pending.id(Self.latest) }
                if thread.failure != nil, thread.failure?.work == nil { failure }
                if !thread.isOpen {
                    // Under a line of its own: it goes on from all of them, not only the last answer.
                    VStack(alignment: .leading, spacing: 6) {
                        Hairline().padding(.bottom, 8)
                        Button("Ask a Follow-Up", systemImage: "text.bubble") { thread.open() }.font(.status)
                        // Rewriting from here sends something too.
                        if let settings = notes.settings { Text(Self.sharing(source, notes.describe(settings), settings.tool)).font(.meta).foregroundStyle(.secondary) }
                    }
                    .padding(.top, 20)
                }
            }
            .padding(.top, 26)
            .onChange(of: thread.returns) { if let origin = thread.origin { heard = origin } }
            .onScrollVisibilityChange(threshold: 0.01) { thread.isInView = $0 }
            .onChange(of: undoManager, initial: true) { thread.undoManager = $1 }
            .onDisappear { thread.leave() }
            .confirmationDialog("Delete these questions and answers?", isPresented: $clearing) {
                Button("Delete", role: .destructive) { thread.clear() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("What you already added to the \(source.summaryName) stays there.")
            }
        }
    }

    /// Who gets what, before anything goes.
    static func sharing(_ source: AskSource, _ model: String, _ tool: NotesTool) -> String {
        let sends = tool == .codex ? "would send" : "sends"
        return "I answer with \(model). Each question \(sends) the title and length, the transcript with names, the text on \(source.kind == .meeting ? "shared screens" : "its pictures"), and your earlier questions and answers to \(tool.recipient)."
            + (source.summary == nil ? "" : " Rewriting the \(source.summaryName) \(sends) \(source.kind == .meeting ? "them" : "it") too.")
    }

    // MARK: One question

    /// The person's own words, on a quiet plate that hangs out so they line up with the answer under them.
    private func question(_ text: String) -> some View {
        Text(verbatim: text).font(.row.weight(.semibold)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            .accessibilityLabel("You asked: \(text)").accessibilityAddTraits(.isHeader)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: Radius.transcriptBubble, style: .continuous))
            .padding(.horizontal, -12).padding(.top, 20).padding(.bottom, 10)
    }

    /// Being answered, or what went wrong.
    private var isAsking: Bool {
        if case .asking = thread.work ?? thread.failure?.work { true } else { false }
    }

    @ViewBuilder private var pending: some View {
        if case .asking(let text) = thread.work ?? thread.failure?.work {
            VStack(alignment: .leading, spacing: 0) {
                question(text)
                if thread.work != nil { working("Looking through the transcript") } else { failure }
            }
        }
    }

    private func working(_ text: String) -> some View {
        HStack {
            MeetingWritingLine(text: text, goblin: false)
            Spacer(minLength: 8)
            Button("Cancel") { thread.cancel() }.font(.status)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var failure: some View {
        if let failure = thread.failure {
            RecordingNotice {
                StatusRow(.problem, Text(failure.message)) {
                    if thread.canTryAgain(source) { Button("Try Again") { thread.tryAgain(source) }.disabled(notes.settings == nil) }
                    else { Button("Dismiss") { thread.failure = nil } }
                }
            }
            .padding(.top, 6)
        }
    }

    private func row(_ answer: SourceAnswer) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            question(answer.question).accessibilityFocused($heard, equals: answer.id)
            if answer.points.isEmpty {
                Text(answer.partial ? "I couldn't find that in the parts I read. This one is too long to read at once, so naming the topic or who said it helps."
                     : "I couldn't find that in this \(source.kind.rawValue).")
                    .font(.transcript).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                let texts = answer.points.map { text($0, answer) }, ends = SourceAnswer.questionEnds(texts)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(answer.points.enumerated()), id: \.offset) { index, point in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            if answer.points.count > 1 { Text("•").foregroundStyle(.secondary).frame(width: 16).accessibilityHidden(true) }
                            VStack(alignment: .leading, spacing: 0) {
                                words(texts[index], question: ends?[index]).lineSpacing(2).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                                HStack(spacing: 0) { ForEach(point.times, id: \.self) { time($0) } }.padding(.leading, -AskTime.inset)
                            }
                        }
                        .font(.transcript)
                    }
                }
                if answer.partial {
                    Text("From the parts about this. It's too long to read at once.").font(.meta).foregroundStyle(.secondary).padding(.top, 6)
                }
                VStack(alignment: .leading, spacing: 0) { after(answer) }
                    // What's scrolled to: all of it and some room under it, clear of the bar.
                    .background { Color.clear.id(Self.end(answer.id)).padding(.bottom, -16) }
                    .onScrollVisibilityChange(threshold: 0.5) { thread.sees(answer.id, $0) }
                    .padding(.top, 8)
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// The words as they are, a question in them up to `end` in semibold. Plain text, so nothing said or shown can turn
    /// into a link.
    private func words(_ text: String, question end: String.Index?) -> Text {
        guard let end else { return Text(verbatim: text) }
        return Text("\(Text(verbatim: String(text[..<end])).fontWeight(.semibold))\(Text(verbatim: String(text[end...])))")
    }

    private func text(_ point: SourceAnswer.Point, _ answer: SourceAnswer) -> String {
        answer.resolve(point.text, names: source.names, revision: thread.revision)
    }

    // MARK: Into the summary

    @ViewBuilder private func after(_ answer: SourceAnswer) -> some View {
        if thread.work == .rewriting(answer.id) {
            working("Working out what would change")
        } else if let preview = thread.preview, preview.answer == answer.id {
            AskPreview(source: source, thread: thread, preview: preview, time: time)
        } else if let edit = thread.applied(answer, source) {
            MeetingChangeLine(message: source.said(source.summary.map { edit.changes(in: $0, reading: source.reading) } ?? edit.changes),
                              action: "Show in \(source.summaryName.capitalized)", onAction: { thread.show(answer, source) },
                              onUndo: { thread.undo(answer.id, source) }, undoDisabled: source.summaryIsBusy)
        } else {
            HStack(spacing: 12) {
                Group {
                    if thread.canChangeSummary(answer, source) {
                        let name = source.summaryName.capitalized
                        Button("Add to \(name)…") { thread.add(answer, source) }.font(.status)
                            .help("See this answer as lines in the \(source.summaryName) before adding them")
                        if thread.canRewrite(answer, source) {
                            Button { thread.rewrite(answer, source) } label: { AskLabel("Rewrite \(name)…") }.buttonStyle(.plain).disabled(notes.settings == nil)
                                .help("See which lines of the \(source.summaryName) this answer changes before changing them")
                        }
                    } else if thread.revision != nil, answer.evidence != thread.revision {
                        Text("The transcript changed after I answered this.").font(.meta).foregroundStyle(.secondary)
                        Button("Ask Again") { thread.ask(answer.question, source) }.font(.status).disabled(notes.settings == nil)
                    }
                }
                .disabled(thread.work != nil || source.summaryIsBusy)
                CopyIconButton(title: "Copy answer") {
                    answer.points.map { text($0, answer) }.joined(separator: "\n")
                }
                Spacer(minLength: 0)
            }
        }
        if thread.failure?.work == .rewriting(answer.id) { failure }
    }
}

/// A moment an answer rests on. They sit side by side, so each has room to press and shows it's the one under the pointer.
struct AskTime: View {
    let at: Double
    let title: String
    let action: () -> Void
    @State private var hovering = false

    /// Beside the digits, for lining them up with the words.
    static let inset: CGFloat = 6

    var body: some View {
        Button(action: action) {
            Text(MeetingTimeline.clock(at)).font(.meta).monospacedDigit().foregroundStyle(GoblinBrand.mossText)
                .padding(.horizontal, Self.inset).frame(minHeight: 24)
                .background(.primary.opacity(hovering ? 0.07 : 0), in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovering = $0 }
        .help(title).accessibilityLabel(title)
    }
}

/// A quiet action in moss, with room around the words to press.
private struct AskLabel: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View { Text(title).font(.status).foregroundStyle(GoblinBrand.mossText).frame(minHeight: 22).contentShape(.rect) }
}

/// What an answer would change in the notes or summary: new lines as they'd read, and reworded ones with what goes and
/// what comes marked. Each can be left out. Nothing changes before Apply, and it says so: these look like the lines
/// they'd become.
private struct AskPreview<Times: View>: View {
    let source: AskSource
    let thread: AskThread
    let preview: AskThread.Preview
    let time: (Double) -> Times

    /// Another version of the summary is showing now, whose lines and voices these weren't worked out for.
    private var isOutdated: Bool { preview.version != source.summary?.writtenAt }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if isOutdated {
                Text("This was for another version of the \(source.summaryName).").font(.status)
            } else if preview.edit.changes.isEmpty {
                Text("The \(source.summaryName) already \(source.kind == .meeting ? "say" : "says") this.").font(.status)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Not in the \(source.summaryName) yet").font(.row.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    // With nothing ticked there's no Apply, and the page stays as it is.
                    Text(source.place(preview.chosen.changes.isEmpty ? preview.edit.changes : preview.chosen.changes)).font(.status).foregroundStyle(GoblinBrand.plateDetail).fixedSize(horizontal: false, vertical: true)
                }
                let new = preview.edit.changes.filter { $0.before == nil }, reworded = preview.edit.changes.filter { $0.before != nil }
                part(reworded.isEmpty ? nil : "New lines", new)
                part(new.isEmpty ? nil : "Reworded", reworded)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                if isOutdated || preview.edit.changes.isEmpty {
                    Button("Done") { thread.preview = nil }
                } else {
                    Button("Cancel") { thread.preview = nil }
                    Button("Apply") { thread.apply(source) }.prominent()
                        .disabled(preview.chosen.changes.isEmpty || source.summaryIsBusy)
                }
            }
            .font(.status)
            .background { Color.clear.id(AskSection<Times>.apply(preview.answer)).padding(.bottom, -28) }
        }
        .padding(14)
        .overlay(RoundedRectangle(cornerRadius: Radius.plate, style: .continuous).strokeBorder(.primary.opacity(0.12), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("What changes in the \(source.summaryName)")
    }

    /// Titled only next to the other kind.
    @ViewBuilder private func part(_ title: String?, _ changes: [SummaryEdit.Change]) -> some View {
        if !changes.isEmpty {
            if let title { CapsHeader(title) }
            ForEach(changes) { change in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Toggle(isOn: Binding(get: { !preview.skipped.contains(change.id) }, set: { keep(change.id, $0) })) {
                        if let before = change.before, let after = change.after {
                            InlineDiff(from: say(before.text), to: say(after.text))
                        } else {
                            Text(verbatim: say(change.after?.text ?? "")).lineSpacing(2)
                        }
                    }
                    .toggleStyle(.checkbox).tint(GoblinBrand.moss)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                    if let at = change.after?.at { time(at).padding(.vertical, -5) }
                }
                .font(.transcript)
            }
        }
    }

    private func say(_ text: String) -> String { source.summary?.resolve(text, names: source.names) ?? text }

    private func keep(_ id: UUID, _ keeps: Bool) {
        if keeps { thread.preview?.skipped.remove(id) } else { thread.preview?.skipped.insert(id) }
    }
}

/// The bar's row while asking: the question, who it goes to, and the way back to the page's own row. Its draft stays
/// through anything else done on the page, and off it.
struct AskComposer: View {
    let source: AskSource
    @Bindable var thread: AskThread
    @ObservedObject var notes: MeetingNotesModel
    @FocusState private var focused: Bool

    private var suggestions: [String] {
        source.kind == .meeting ? ["What was decided, and why?", "What's still open?", "Who does what next?"]
            : ["What's the main point?", "What do they recommend?", "What are the steps?"]
    }

    private var prompt: String { thread.answers.isEmpty ? "Ask about this \(source.kind.rawValue)…" : "Ask a follow-up…" }
    private var ready: Bool { notes.settings != nil && !notes.scanning && (source.kind == .recording || notes.meetingsEnabled()) }
    private var tooLong: Bool { thread.draft.count > SourceAsk.maximumQuestion }
    private var canSend: Bool { ready && thread.loaded && thread.work == nil && AskThread.question(thread.draft) != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if ready, thread.loaded, thread.isEmpty, thread.draft.isEmpty {
                // As many as fit whole.
                ViewThatFits(in: .horizontal) { ForEach([3, 2, 1], id: \.self) { suggested($0) } }
            }
            HStack(alignment: .bottom, spacing: 8) {
                if !thread.isEmpty, !thread.isInView || thread.isAway {
                    Button("Back to Answers", systemImage: thread.isAway ? "arrow.down" : "arrow.up") { thread.open() }
                        .buttonStyle(.bordered).buttonBorderShape(.capsule).fixedSize().frame(height: 30)
                        .help("Go back to your questions on the page")
                }
                field
                Button { thread.close() } label: { Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).frame(width: 28, height: 30).contentShape(.rect) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help("Close Ask (esc). What you typed stays.").accessibilityLabel("Close Ask")
            }
            line
        }
        .onExitCommand { thread.close() }
        .task { await notes.ready() }
    }

    private func suggested(_ count: Int) -> some View {
        HStack(spacing: 6) {
            ForEach(suggestions.prefix(count), id: \.self) { suggestion in
                Button(suggestion) { thread.ask(suggestion, source) }.buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
            }
        }
    }

    private var field: some View {
        HStack(alignment: .bottom, spacing: 6) {
            TextField(prompt, text: $thread.draft, axis: .vertical)
                .textFieldStyle(.plain).font(.row).lineLimit(1...5).focused($focused)
                .onSubmit { send() }
                // Only when Ask was pressed: opening a page where it was left open leaves the keyboard alone.
                .background { DraftWrap(prompt: prompt, starts: thread.startsTyping) { thread.startsTyping = false } }
                .padding(.vertical, 7)
                .accessibilityLabel("Question about this \(source.kind.rawValue)")
            Button(action: send) {
                Image(systemName: "arrow.up").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 22, height: 22).background(GoblinBrand.moss.opacity(canSend ? 1 : 0.35), in: Circle()).contentShape(Circle())
            }
            .buttonStyle(.plain).disabled(!canSend).padding(.bottom, 4)
            .help("Ask").accessibilityLabel("Ask")
        }
        .padding(.leading, 12).padding(.trailing, 4).frame(minHeight: 30)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous)
            .strokeBorder(focused ? AnyShapeStyle(GoblinBrand.moss) : AnyShapeStyle(.primary.opacity(0.14)), lineWidth: focused ? 1 : 0.5))
    }

    private func send() { if canSend { thread.ask(thread.draft, source) } }

    /// Who gets the question, or why it can't be asked.
    private var line: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Group {
                if tooLong {
                    Text("That's \(thread.draft.count.formatted()) characters. A question can have \(SourceAsk.maximumQuestion.formatted()).")
                } else if notes.scanning || notes.tools.isEmpty {
                    Text("Looking for Codex and Claude Code on this Mac…")
                } else if source.kind == .meeting, !notes.meetingsEnabled() {
                    Text("Turn on Record meetings in Settings › Meeting Recording to ask about this meeting.")
                } else if let settings = notes.settings {
                    Text(AskSection<EmptyView>.sharing(source, notes.describe(settings), settings.tool))
                } else if notes.choice == .none {
                    Text("Notes are off. Choose a notes model in Settings › Meeting Recording to ask about this \(source.kind.rawValue).")
                } else if let tool = notes.unlistedTool {
                    Text("\(tool.title) is signed in, but I couldn't get its models.")
                } else {
                    Text("Install Codex or Claude Code and sign in, and you can ask about this \(source.kind.rawValue).")
                }
            }
            .font(.meta).foregroundStyle(tooLong ? AnyShapeStyle(GoblinBrand.candleText) : AnyShapeStyle(.secondary)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if notes.settings == nil, !notes.scanning, !notes.tools.isEmpty, notes.choice != .none {
                Button("Check Again") { notes.refresh() }.font(.meta)
            }
        }
    }
}

/// The system's growing field gets the right height at any width, but goes on wrapping what's being typed as it was when
/// the keyboard came to it, and hides the words that no longer fit. Behind the field, this has them wrap again when
/// Back to Answers comes or goes beside it, or the window is resized. It also puts the keyboard in the field when Ask was
/// pressed, as `focused` is dropped when the field comes in place of the one that had it. A draft then comes back with
/// the caret at its end: the system selects all of it, and the next key would replace it.
private struct DraftWrap: NSViewRepresentable {
    /// The field's, to find it by: the one it takes the place of can still be there too.
    let prompt: String
    /// Ask was pressed, and the field hasn't had the keyboard since.
    let starts: Bool
    let started: @MainActor () -> Void

    final class Room: NSView {
        var prompt = ""
        var start: (@MainActor () -> Void)? {
            didSet {
                guard start != nil else { return }
                needsLayout = true
                DispatchQueue.main.async { [weak self] in self?.takeKeyboard() }
            }
        }

        override func setFrameSize(_ size: NSSize) {
            let changed = size.width != frame.width
            super.setFrameSize(size)
            // The field gets its own new size in this pass too.
            if changed { DispatchQueue.main.async { [weak self] in self?.wrap() } }
        }

        // It's laid out once on its own before it's put in the window.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if start != nil { needsLayout = true }
        }

        override func layout() {
            super.layout()
            takeKeyboard()
        }

        private func takeKeyboard() {
            guard let start, let window, let field else { return }
            self.start = nil
            // Already typing there: the caret stays where it is.
            if editor == nil, window.makeFirstResponder(field) { editor?.moveToEndOfDocument(nil) }
            // A meeting's transcript that was over the field is gone by then.
            DispatchQueue.main.async(execute: start)
        }

        private var field: NSTextField? {
            func find(_ view: NSView) -> NSTextField? {
                if let field = view as? NSTextField, field.isEditable, field.placeholderString == prompt { return field }
                return view.subviews.lazy.compactMap(find).first
            }
            return sequence(first: self, next: \.superview).lazy.compactMap(find).first
        }

        /// What's typing in the field, while it has the keyboard.
        private var editor: NSTextView? { field?.currentEditor() as? NSTextView }

        private func wrap() {
            guard let editor else { return }
            editor.textContainer?.size.width = editor.bounds.width
        }
    }

    func makeNSView(context: Context) -> Room { Room() }

    func updateNSView(_ room: Room, context: Context) {
        room.prompt = prompt
        room.start = starts ? started : nil
    }
}

/// Ask in a page's toolbar, in words: the way in, and the way back from wherever a citation led.
struct AskButton: View {
    let kind: AskEvidence.Kind
    let action: () -> Void

    var body: some View {
        Button("Ask", systemImage: "text.bubble", action: action)
            .labelStyle(.titleAndIcon)
            .keyboardShortcut("a", modifiers: [.command, .option])
            .help("Ask about this \(kind.rawValue) (⌥⌘A)")
    }
}

/// The way back from the lines an answer put in the summary. It lies over the page while the field, which has its own beside
/// it, isn't there.
struct AskWayBack: View {
    let thread: AskThread

    var body: some View {
        if thread.isAway, !thread.isOpen {
            Button("Back to Answers", systemImage: "arrow.down") { thread.back() }
                .buttonStyle(.bordered).buttonBorderShape(.capsule).font(.status)
                .background(GoblinBrand.plate, in: Capsule())
                .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
                .help("Go back to the answer these lines came from")
        }
    }
}

extension View {
    /// A line of the notes or summary as stored: lit for a moment when Show in Summary leads to it.
    func askLine(_ text: String, _ at: Double? = nil) -> some View { modifier(AskLine(text: text, at: at)) }
    /// Its words, for VoiceOver to go to.
    func askWords(_ text: String, _ at: Double? = nil) -> some View { modifier(AskWords(text: text, at: at)) }
}

private struct AskLine: ViewModifier {
    let text: String
    let at: Double?
    @Environment(AskThread.self) private var thread: AskThread?

    func body(content: Content) -> some View {
        let place = thread?.shown.firstIndex { $0.text == text && $0.at == at }
        content.background {
            // The bar points it out. The whole selection tint would leave the small moss times under 4.5:1 in light.
            RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(GoblinBrand.selection.opacity(0.35))
                .overlay(alignment: .leading) { Capsule().fill(GoblinBrand.mossText).frame(width: 3) }
                // Two in a row stay two.
                .padding(.horizontal, -8).padding(.vertical, 1).opacity(place == nil ? 0 : 1).animation(.easeOut(duration: 0.5), value: place == nil)
            if place == 0 { Color.clear.id(AskScroller.shown) }
        }
    }
}

private struct AskWords: ViewModifier {
    let text: String
    let at: Double?
    @Environment(AskThread.self) private var thread: AskThread?
    @AccessibilityFocusState private var heard: Bool

    func body(content: Content) -> some View {
        content.accessibilityFocused($heard)
            .onChange(of: thread?.shows) { if let first = thread?.shown.first, first.text == text, first.at == at { heard = true } }
    }
}

/// Brings the latest question into view when it's asked, and when Ask is pressed. An answer that arrives doesn't move the
/// page: someone can be reading elsewhere by then. One that goes into the summary makes it longer above, so its line with
/// Undo is kept in view, as Apply is when Add shows what it would do. Show in Summary goes to the lines themselves, and
/// back to the answer they came from.
struct AskScroller: View {
    let source: AskSource
    let thread: AskThread
    let proxy: ScrollViewProxy
    /// It's about to scroll the page, so nothing else there should scroll it on.
    var onScroll: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let shown = "ask-shown"

    var body: some View {
        Color.clear.onChange(of: thread.returns) {
            guard !thread.isEmpty else { return }
            if let origin = thread.origin { go(to: AskSection<EmptyView>.end(origin)) } else { go(to: AskSection<EmptyView>.latest, .top) }
        }
        // Not at the very top, so what they were added after shows too.
        .onChange(of: thread.shows) { go(to: Self.shown, UnitPoint(x: 0.5, y: 0.25)) }
        .onChange(of: confirmed) { _, place in
            guard let place else { return }
            thread.confirming = nil
            onScroll()
            DispatchQueue.main.async { proxy.scrollTo(place) }
        }
    }

    /// A question just sent, or a line just lit, is on the page after this pass.
    private func go(to place: String, _ anchor: UnitPoint? = nil) {
        onScroll()
        DispatchQueue.main.async { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { proxy.scrollTo(place, anchor: anchor) } }
    }

    /// Set once there's something to confirm: the preview, or, when the page's summary has the change, its line.
    private var confirmed: String? {
        guard let answer = thread.answers.first(where: { $0.id == thread.confirming }) else { return nil }
        if thread.preview?.answer == answer.id { return AskSection<EmptyView>.apply(answer.id) }
        return thread.applied(answer, source) == nil ? nil : AskSection<EmptyView>.end(answer.id)
    }
}
