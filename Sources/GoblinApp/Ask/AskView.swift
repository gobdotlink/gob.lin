import GoblinMeetings
import SwiftUI

/// The questions asked about a meeting or recording, under its notes or summary: each with its answer, and by every
/// point the moments it rests on. An answer can go into the notes, once the person has seen what would change. The
/// field to ask in is in the bar under the page (`AskComposer`), so it stays put while a time leads somewhere else.
struct AskSection<Times: View>: View {
    let source: AskSource
    let thread: AskThread
    @ObservedObject var notes: MeetingNotesModel
    /// A time as the page's own summary shows it.
    @ViewBuilder let time: (Double) -> Times
    @Environment(\.undoManager) private var undoManager
    @State private var clearing = false

    /// The question to come back to.
    static var latest: String { "ask-latest" }
    /// The line under an answer that says it's in the summary.
    static func change(_ answer: UUID) -> String { "ask-change-\(answer.uuidString)" }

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
                    VStack(alignment: .leading, spacing: 6) {
                        Button("Ask a Follow-Up") { thread.open() }.font(.status)
                        // Rewriting from here sends something too.
                        if let settings = notes.settings { Text(Self.sharing(source, notes.describe(settings), settings.tool)).font(.meta).foregroundStyle(.secondary) }
                    }
                    .padding(.top, 16)
                }
            }
            .padding(.top, 26)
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

    private func question(_ text: String) -> some View {
        Text(verbatim: text).font(.row.weight(.semibold)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            .padding(.top, 16).padding(.bottom, 4)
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
                    if failure.work != nil { Button("Try Again") { thread.tryAgain(source) }.disabled(notes.settings == nil) }
                    else { Button("Dismiss") { thread.failure = nil } }
                }
            }
            .padding(.top, 6)
        }
    }

    private func row(_ answer: SourceAnswer) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            question(answer.question)
            if answer.points.isEmpty {
                Text(answer.partial ? "I couldn't find that in the parts I read. This one is too long to read at once, so naming the topic or who said it helps."
                     : "I couldn't find that in this \(source.kind.rawValue).")
                    .font(.transcript).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(Array(answer.points.enumerated()), id: \.offset) { _, point in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if answer.points.count > 1 { Text("•").foregroundStyle(.secondary).frame(width: 16).accessibilityHidden(true) }
                        // Plain text, so nothing said or shown can turn into a link.
                        Text(verbatim: text(point, answer)).lineSpacing(2).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        VStack(alignment: .trailing, spacing: 0) { ForEach(point.times, id: \.self) { time($0) } }
                    }
                    .font(.transcript).padding(.vertical, 3)
                }
                if answer.partial {
                    Text("From the parts about this. It's too long to read at once.").font(.meta).foregroundStyle(.secondary).padding(.top, 2)
                }
                after(answer).padding(.top, 6)
            }
        }
        .accessibilityElement(children: .contain)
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
            MeetingChangeLine(message: (edit.changes.contains { $0.before != nil } ? "Reworded the " : "Added to the ") + source.summaryName + ".", onUndo: { thread.undo(answer.id, source) },
                              undoDisabled: source.summaryIsBusy)
                // What's scrolled to: the line and some room under it, clear of the bar.
                .background { Color.clear.id(Self.change(answer.id)).padding(.bottom, -16) }
        } else {
            HStack(spacing: 14) {
                Group {
                    if thread.canChangeSummary(answer, source) {
                        let name = source.summaryName.capitalized
                        Button { thread.add(answer, source) } label: { AskLabel("Add to \(name)…") }
                            .help("See this answer as lines in the \(source.summaryName) before adding them")
                        // An older summary's voices can't be matched to these, and it's due to be written again anyway.
                        if !source.summaryIsStale {
                            Button { thread.rewrite(answer, source) } label: { AskLabel("Rewrite \(name)…") }.disabled(notes.settings == nil)
                                .help("See which lines of the \(source.summaryName) this answer changes before changing them")
                        }
                    } else if thread.revision != nil, answer.evidence != thread.revision {
                        Text("The transcript changed after I answered this.").font(.meta).foregroundStyle(.secondary)
                        Button { thread.ask(answer.question, source) } label: { AskLabel("Ask Again") }.disabled(notes.settings == nil)
                    }
                }
                .disabled(thread.work != nil || source.summaryIsBusy)
                CopyIconButton(title: "Copy answer") {
                    answer.points.map { text($0, answer) }.joined(separator: "\n")
                }
                Spacer(minLength: 0)
            }
            .buttonStyle(.plain)
        }
        if thread.failure?.work == .rewriting(answer.id) { failure }
    }
}

/// A quiet action in moss, with room around the words to press.
private struct AskLabel: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View { Text(title).font(.status).foregroundStyle(GoblinBrand.mossText).frame(minHeight: 22).contentShape(.rect) }
}

/// What an answer would change in the notes or summary: new lines as they'd read, and reworded ones with what goes and
/// what comes marked. Each can be left out. Nothing changes before Apply.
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
                part("New lines", preview.edit.changes.filter { $0.before == nil })
                part("Reworded", preview.edit.changes.filter { $0.before != nil })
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
        }
        .padding(14)
        .overlay(RoundedRectangle(cornerRadius: Radius.plate, style: .continuous).strokeBorder(.primary.opacity(0.12), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("What changes in the \(source.summaryName)")
    }

    @ViewBuilder private func part(_ title: String, _ changes: [SummaryEdit.Change]) -> some View {
        if !changes.isEmpty {
            CapsHeader(title)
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
                    if let at = change.after?.at { time(at) }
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
    /// Times Ask called the keyboard here.
    @State private var calls = 0

    private var suggestions: [String] {
        source.kind == .meeting ? ["What was decided, and why?", "What's still open?", "Who does what next?"]
            : ["What's the main point?", "What do they recommend?", "What are the steps?"]
    }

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
                if !thread.isEmpty, !thread.isInView {
                    Button("Back to Answers", systemImage: "arrow.up") { thread.open() }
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
        // Only when Ask was pressed: opening a page where it was left open leaves the keyboard alone.
        .onChange(of: thread.startsTyping, initial: true) { _, starts in
            guard starts else { return }
            thread.startsTyping = false
            focused = true
            calls += 1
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
            TextField(thread.answers.isEmpty ? "Ask about this \(source.kind.rawValue)…" : "Ask a follow-up…", text: $thread.draft, axis: .vertical)
                .textFieldStyle(.plain).font(.row).lineLimit(1...5).focused($focused)
                .onSubmit { send() }
                .background { DraftWrap(calls: calls) }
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
/// Back to Answers comes or goes beside it, or the window is resized. It also has a draft come back with the caret at its
/// end: the system selects all of it, and the next key would replace it.
private struct DraftWrap: NSViewRepresentable {
    let calls: Int

    final class Room: NSView {
        var calls = 0

        override func setFrameSize(_ size: NSSize) {
            let changed = size.width != frame.width
            super.setFrameSize(size)
            // The field gets its own new size in this pass too.
            if changed { DispatchQueue.main.async { [weak self] in self?.wrap() } }
        }

        /// What's typing in the field, while it has the keyboard.
        private var editor: NSTextView? {
            guard let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor,
                  editor.convert(editor.bounds, to: nil).intersects(convert(bounds, to: nil)) else { return nil }
            return editor
        }

        private func wrap() {
            guard let editor else { return }
            editor.textContainer?.size.width = editor.bounds.width
        }

        func caretToEnd() {
            guard let editor, editor.selectedRange().length == (editor.string as NSString).length else { return }
            editor.moveToEndOfDocument(nil)
        }
    }

    func makeNSView(context: Context) -> Room { Room() }

    func updateNSView(_ room: Room, context: Context) {
        guard room.calls != calls else { return }
        room.calls = calls
        DispatchQueue.main.async { room.caretToEnd() }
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

/// Brings the latest question into view when it's asked, and when Ask is pressed. An answer that arrives doesn't move the
/// page: someone can be reading elsewhere by then. One that goes into the summary makes it longer above, so its line with
/// Undo is kept in view.
struct AskScroller: View {
    let source: AskSource
    let thread: AskThread
    let proxy: ScrollViewProxy
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Color.clear.onChange(of: thread.returns) {
            guard !thread.isEmpty else { return }
            // A question just sent is on the page after this pass.
            DispatchQueue.main.async {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { proxy.scrollTo(AskSection<EmptyView>.latest, anchor: .top) }
            }
        }
        .onChange(of: confirmed) { _, answer in
            guard let answer else { return }
            thread.confirming = nil
            DispatchQueue.main.async { proxy.scrollTo(AskSection<EmptyView>.change(answer)) }
        }
    }

    /// Set once the page's summary has the change, which is when its line is there.
    private var confirmed: UUID? {
        thread.answers.first { $0.id == thread.confirming && thread.applied($0, source) != nil }?.id
    }
}
