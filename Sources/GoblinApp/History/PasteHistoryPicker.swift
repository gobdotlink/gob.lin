import AppKit
import GoblinCore
import SwiftUI

/// Takes keyboard input without activating gob.lin or switching away from the destination app.
final class PasteHistoryPanel: NSPanel {
    private var finish: ((String?) -> Void)?
    private let results = PasteHistoryResults()

    init(history: HistoryModel, finish: @escaping (String?) -> Void) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 700, height: 420),
                   styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: true)
        self.finish = finish
        title = "Paste a Dictation"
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

    func dismiss(_ text: String? = nil) {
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
        if event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
           let key = event.charactersIgnoringModifiers, key == "1" || key == "2" {
            results.raw = key == "2"
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        // Keep typing in the search field as the selection moves. Leave IME composition alone.
        if event.type == .keyDown, (firstResponder as? NSTextView)?.hasMarkedText() != true,
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            if event.keyCode == 53 { dismiss(); return }
            if (firstResponder as? NSTextView)?.isFieldEditor == true, event.keyCode == 125 || event.keyCode == 126 {
                results.move(event.keyCode == 125 ? 1 : -1)
                return
            }
        }
        super.sendEvent(event)
    }
}

@MainActor @Observable
final class PasteHistoryResults {
    var entries: [HistoryEntry] = []
    var selection: UUID?
    var raw = false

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
    let paste: (String) -> Void
    let cancel: () -> Void

    @FocusState private var searching: Bool
    @State private var query = ""
    @State private var loaded: Request?
    @State private var failed = false
    @State private var hasMore = false

    private struct Request: Equatable {
        let text: String
        let revision: Int
    }

    private var request: Request { Request(text: query, revision: history.revision) }
    private var selected: HistoryEntry? {
        guard loaded == request else { return nil }
        return results.entries.first { $0.id == results.selection }
    }

    private var selectedText: String? {
        guard let entry = selected else { return nil }
        return results.raw ? entry.rawText : entry.finalText
    }

    private func submit() {
        if let text = selectedText, !text.isEmpty { paste(text) }
    }

    var body: some View {
        VStack(spacing: 12) {
            SearchField(prompt: "Search dictations or apps", text: $query)
                .focused($searching).onSubmit(submit)
            Plate(padding: 0) {
                if loaded != request {
                    ProgressView().controlSize(.small)
                } else if failed {
                    Text("I couldn’t read History. Try again.").foregroundStyle(.secondary)
                } else if results.entries.isEmpty {
                    Text(query.isEmpty ? "I haven’t saved any dictations yet." : "I couldn’t find a matching dictation.")
                        .foregroundStyle(.secondary)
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
                            Text("Choose a dictation.").foregroundStyle(.secondary).frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            HStack {
                Picker("Version", selection: $results.raw) {
                    Text("Final").tag(false)
                    Text("Raw").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().tint(GoblinBrand.moss)
                .disabled(selected == nil)
                .help("Press ⌘1 for final text or ⌘2 for raw text.")
                if let entry = selected {
                    Text(entry.createdAt, format: .dateTime.day().month().year().hour().minute())
                        .font(.status).monospacedDigit().foregroundStyle(.secondary)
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
        .onAppear { searching = true }
        .task(id: request) { [request] in await load(request) }
    }

    private var list: some View {
        ScrollViewReader { scroll in
            List(selection: $results.selection) {
                ForEach(results.entries) { entry in
                    EntryRow(entry: entry)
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
            .accessibilityLabel("Dictations")
            .onChange(of: results.selection, initial: true) { _, id in
                if let id { scroll.scrollTo(id) }
            }
        }
    }

    private func load(_ search: Request, offset: Int = 0) async {
        do {
            guard let store = history.store else { throw HistoryError.database("History is unavailable") }
            let refreshing = offset == 0 && loaded?.text == search.text
            let index = refreshing ? results.entries.firstIndex { $0.id == results.selection } : nil
            let page = try await store.pastePage(matching: search.text, offset: offset, through: index)
            guard !Task.isCancelled, request == search else { return }
            failed = false
            hasMore = page.hasMore
            if offset == 0 {
                results.entries = page.entries
                // A sync or deletion must not silently change what Return would paste.
                if loaded?.text != search.text {
                    results.selection = results.entries.first?.id
                } else if !results.entries.contains(where: { $0.id == results.selection }) {
                    results.selection = nil
                }
            } else {
                results.entries.append(contentsOf: page.entries)
            }
        } catch {
            guard !Task.isCancelled, request == search else { return }
            hasMore = false
            results.entries = []
            results.selection = nil
            failed = true
        }
        loaded = search
    }
}

extension HistoryStore {
    /// Refresh through the old selection in one actor turn, leaving room for new rows above it.
    func pastePage(matching query: String, offset: Int, through index: Int?) throws -> (entries: [HistoryEntry], hasMore: Bool) {
        let pageSize = 50
        let count = (index ?? 0) + pageSize
        var rows: [HistoryEntry] = []
        while rows.count < count {
            // A superseded query may have waited behind another search on the store.
            try Task.checkCancellation()
            // The store caps each query at 2,000 rows. Leave one for the pagination sentinel.
            let limit = min(count - rows.count, 1_999)
            let page = try entries(matching: query, limit: limit + 1, offset: offset + rows.count)
            rows.append(contentsOf: page.prefix(limit))
            if page.count <= limit { return (rows, false) }
        }
        return (rows, true)
    }
}
