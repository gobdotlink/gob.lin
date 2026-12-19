import AppKit
import GoblinCore
import SwiftUI

/// Takes keyboard input without activating gob.lin or switching away from the destination app.
final class PasteHistoryPanel: NSPanel {
    private var finish: ((HistoryPaste?) -> Void)?
    private let results = PasteHistoryResults()

    init(history: HistoryModel, finish: @escaping (HistoryPaste?) -> Void) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 700, height: 420),
                   styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: true)
        self.finish = finish
        title = "Paste from History"
        level = .floating
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        contentView = NSHostingView(rootView: PasteHistoryPicker(history: history, results: results,
            paste: { [weak self] text in self?.dismiss(text) }, cancel: { [weak self] in self?.dismiss() }))
        center()
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(leave(_:)), name: name, object: nil)
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    @objc private func leave(_ notification: Notification) { dismiss() }

    func dismiss(_ text: HistoryPaste? = nil) {
        guard let finish else { return }
        self.finish = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        let chosen = isKeyWindow ? text : nil
        orderOut(nil)
        finish(chosen)
    }

    override func resignKey() {
        super.resignKey()
        dismiss()
    }

    override func cancelOperation(_ sender: Any?) { dismiss() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if results.section == .dictations,
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
           let key = event.charactersIgnoringModifiers, key == "1" || key == "2" {
            results.raw = key == "2"
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        // Keep typing in the search field as the selection moves. Leave IME composition alone.
        if event.type == .keyDown, (firstResponder as? NSTextView)?.hasMarkedText() != true {
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 48, modifiers == .control || modifiers == [.control, .shift] {
                results.section = results.section == .dictations ? .commands : .dictations
                return
            }
            if modifiers.isEmpty, event.keyCode == 53 { dismiss(); return }
            if modifiers.isEmpty, (firstResponder as? NSTextView)?.isFieldEditor == true,
               event.keyCode == 125 || event.keyCode == 126 {
                results.move(event.keyCode == 125 ? 1 : -1)
                return
            }
        }
        super.sendEvent(event)
    }
}

struct HistoryPaste {
    let text: String
    let verbatim: Bool
}

enum PasteHistoryItem: Identifiable, Sendable {
    case dictation(HistoryEntry)
    case command(CommandResult)

    var id: UUID {
        switch self {
        case .dictation(let entry): entry.id
        case .command(let result): result.id
        }
    }

    var createdAt: Date {
        switch self {
        case .dictation(let entry): entry.createdAt
        case .command(let result): result.createdAt
        }
    }

    func text(raw: Bool) -> String {
        switch self {
        case .dictation(let entry): raw ? entry.rawText : entry.finalText
        case .command(let result): result.text
        }
    }
}

@MainActor @Observable
final class PasteHistoryResults {
    var section: HistoryModel.Section = .dictations
    var entries: [PasteHistoryItem] = []
    var selection: UUID?
    var raw = false

    func replace(_ items: [PasteHistoryItem], preservingSelection: Bool) {
        entries = items
        // A sync or deletion must not silently change what Return would paste.
        if !preservingSelection {
            selection = items.first?.id
        } else if !items.contains(where: { $0.id == selection }) {
            selection = nil
        }
    }

    func move(_ direction: Int) {
        guard !entries.isEmpty else { return }
        let index = entries.firstIndex { $0.id == selection } ?? (direction > 0 ? -1 : entries.count)
        selection = entries[min(max(0, index + direction), entries.count - 1)].id
    }
}

/// Independent of the filters, selection and loaded pages in the History window.
struct PasteHistoryPicker: View {
    @ObservedObject var history: HistoryModel
    @Bindable var results: PasteHistoryResults = PasteHistoryResults()
    let paste: (HistoryPaste) -> Void
    let cancel: () -> Void

    @FocusState private var searching: Bool
    @State private var query = ""
    @State private var loaded: Request?
    @State private var failed = false
    @State private var hasMore = false

    private struct Request: Equatable {
        let section: HistoryModel.Section
        let text: String
        let revision: Int
    }

    private var showingCommands: Bool { results.section == .commands }
    private var request: Request { Request(section: results.section, text: query, revision: history.revision) }
    private var selected: PasteHistoryItem? {
        guard loaded == request else { return nil }
        return results.entries.first { $0.id == results.selection }
    }

    private var selectedText: String? { selected?.text(raw: results.raw) }

    private func submit() {
        if let text = selectedText, !text.isEmpty {
            paste(HistoryPaste(text: text, verbatim: showingCommands))
        }
    }

    private var emptyMessage: String {
        if showingCommands {
            return query.isEmpty ? "I haven’t saved any command results yet." : "I couldn’t find a matching result."
        }
        return query.isEmpty ? "I haven’t saved any dictations yet." : "I couldn’t find a matching dictation."
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Picker("History", selection: $results.section) {
                    Text("Dictations").tag(HistoryModel.Section.dictations)
                    Text("Commands").tag(HistoryModel.Section.commands)
                }
                .pickerStyle(.segmented).labelsHidden().tint(GoblinBrand.moss)
                .frame(width: 280)
                .help("Press Control-Tab to switch between dictations and commands.")
                SearchField(prompt: showingCommands ? "Search results or apps" : "Search dictations or apps", text: $query)
                    .focused($searching).onSubmit(submit)
            }
            Plate(padding: 0) {
                if loaded != request {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if failed {
                    Text("I couldn’t read History. Try again.").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if results.entries.isEmpty {
                    Text(emptyMessage).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    HStack(spacing: 0) {
                        list.frame(width: 280)
                        Divider()
                        if let entry = selected {
                            ScrollView {
                                Group {
                                    if let text = selectedText, !text.isEmpty {
                                        Text(verbatim: text).textSelection(.enabled)
                                    } else {
                                        Text("No text").foregroundStyle(.secondary)
                                    }
                                }
                                .font(.reading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(16)
                            }
                            .id(entry.id)
                        } else {
                            Text(showingCommands ? "Choose a command result." : "Choose a dictation.")
                                .foregroundStyle(.secondary).frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            HStack {
                if !showingCommands {
                    Picker("Version", selection: $results.raw) {
                        Text("Final").tag(false)
                        Text("Raw").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize().tint(GoblinBrand.moss)
                    .disabled(selected == nil)
                    .help("Press ⌘1 for final text or ⌘2 for raw text.")
                }
                if let entry = selected {
                    Text(entry.createdAt, format: .dateTime.day().month().year().hour().minute())
                        .font(.status).monospacedDigit().foregroundStyle(GoblinBrand.plateDetail)
                }
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Paste", action: submit).keyboardShortcut(.defaultAction).prominent()
                    .disabled(selectedText?.isEmpty != false)
            }
            .closingActions()
        }
        .font(.row)
        .padding(16)
        .frame(width: 700, height: 420)
        .background(GoblinBrand.caseBackground)
        .onChange(of: results.section, initial: true) { searching = true }
        .task(id: request) { [request] in await load(request) }
    }

    private var list: some View {
        ScrollViewReader { scroll in
            List(selection: $results.selection) {
                ForEach(results.entries) { entry in
                    row(entry)
                        .listRowInsets(EdgeInsets())
                        .tag(entry.id)
                }
                if hasMore {
                    let offset = results.entries.count
                    ProgressView().controlSize(.small)
                        .task(id: offset) { [request] in await load(request, offset: offset) }
                }
            }
            .listStyle(.plain).scrollContentBackground(.hidden).tint(GoblinBrand.moss)
            .accessibilityLabel(showingCommands ? "Command results" : "Dictations")
            .onChange(of: results.selection, initial: true) { _, id in
                if let id { scroll.scrollTo(id) }
            }
        }
    }

    @ViewBuilder private func row(_ item: PasteHistoryItem) -> some View {
        switch item {
        case .dictation(let entry): EntryRow(entry: entry)
        case .command(let result):
            CommandResultRow(result: result)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .contentShape(Rectangle())
        }
    }

    private func load(_ search: Request, offset: Int = 0) async {
        do {
            guard let store = history.store else { throw HistoryError.database("History is unavailable") }
            let sameSearch = loaded?.section == search.section && loaded?.text == search.text
            let index = offset == 0 && sameSearch ? results.entries.firstIndex { $0.id == results.selection } : nil
            let page = try await store.pastePage(in: search.section, matching: search.text, offset: offset, through: index)
            guard !Task.isCancelled, request == search, offset == 0 || results.entries.count == offset else { return }
            failed = false
            hasMore = page.hasMore
            if offset == 0 {
                results.replace(page.entries, preservingSelection: sameSearch)
            } else {
                results.entries.append(contentsOf: page.entries)
            }
        } catch {
            guard !Task.isCancelled, request == search else { return }
            hasMore = false
            results.replace([], preservingSelection: false)
            failed = true
        }
        loaded = search
    }
}

extension HistoryStore {
    /// Refresh through the old selection in one actor turn, leaving room for new rows above it.
    func pastePage(in section: HistoryModel.Section, matching query: String, offset: Int, through index: Int?) throws
        -> (entries: [PasteHistoryItem], hasMore: Bool) {
        let pageSize = 50
        let count = (index ?? 0) + pageSize
        var rows: [PasteHistoryItem] = []
        while rows.count < count {
            // A superseded query may have waited behind another search on the store.
            try Task.checkCancellation()
            // The store caps each query at 2,000 rows. Leave one for the pagination sentinel.
            let limit = min(count - rows.count, 1_999)
            let page: [PasteHistoryItem]
            switch section {
            case .dictations:
                page = try entries(matching: query, limit: limit + 1, offset: offset + rows.count).map(PasteHistoryItem.dictation)
            case .commands:
                page = try commands(matching: query, limit: limit + 1, offset: offset + rows.count).map(PasteHistoryItem.command)
            }
            rows.append(contentsOf: page.prefix(limit))
            if page.count <= limit { return (rows, false) }
        }
        return (rows, true)
    }
}
