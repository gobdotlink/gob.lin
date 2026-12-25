import AppKit
import AVFoundation
import GoblinMeetings
@testable import GoblinApp
import SwiftUI

/// A recording's page and its popovers, with real clicks and keys sent to them: what's typed stays in the field that has
/// the keyboard, the title is typed in only once it's being renamed, Space and the arrows play and move from the page
/// itself, and ⌘Z never reaches a page that's gone. Nothing shows on screen or takes the keyboard.
@main
struct RecordingKeyChecks {
    /// Said at once: a crash would take the rest along.
    @MainActor static var failures: [String] = [] { didSet { print("FAIL:", failures.last ?? ""); fflush(stdout) } }
    /// Not swallowed by one of the page's monitors.
    @MainActor static var passedOn = false

    @MainActor static func main() {
        PageApp.shared.setActivationPolicy(.prohibited)
        PageWindow.keepOthersOut()
        Task {
            do { try await check() } catch { failures.append("\(error)") }
            if failures.isEmpty { print("Recording keys: fields, title, undo, popovers and player keys passed.") }
            exit(failures.isEmpty ? 0 : 1)
        }
        NSApplication.shared.run()
    }

    @MainActor static func check() async throws {
        let suite = "app.goblin.recording-keys.\(UUID())", defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let notes = MeetingNotesModel(defaults: defaults, store: MeetingStore(root: folder.appendingPathComponent("Meetings")), discovers: false) { [] }
        notes.usePreview(tools: [.codex: .ready(NotesToolInstall(tool: .codex, executable: folder, version: "1", signedIn: true, signIn: "Sample"))],
                         models: [.codex: [NotesModelOption(id: "sample", title: "Sample", efforts: ["low"], defaultEffort: "low", isDefault: true)]])
        let recordings = RecordingsController(defaults: defaults, servicesEnabled: false,
                                              store: RecordingStore(root: folder.appendingPathComponent("Recordings")), notes: notes)
        let recording = try await sample(in: recordings.store, media: folder.appendingPathComponent("Memo.m4a"))
        await recordings.reload()
        let other = try await sample(in: recordings.store, media: folder.appendingPathComponent("Other.m4a"), title: "Other")
        await recordings.reload()
        let undo = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"), edit = NSMenuItem(), menu = NSMenu()
        (edit.submenu, menu.items) = (NSMenu(title: "Edit"), [edit])
        edit.submenu?.addItem(undo)
        NSApp.mainMenu = menu
        let window = PageWindow(contentRect: NSRect(x: -20_000, y: 0, width: 640, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        undo.target = window
        window.alphaValue = 0
        window.isReleasedWhenClosed = false
        let shown = Shown(other.id)
        window.contentView = NSHostingView(rootView: ShownRecording(shown: shown, recordings: recordings))
        window.orderBack(nil)
        try await settle(1)
        var monitor: Any?
        func show(_ id: UUID) async throws {
            shown.id = id
            try await settle(0.7)
            // After the page's own, so it hears only what they let through.
            monitor.map(NSEvent.removeMonitor)
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { passedOn = true; return $0 }
            page(in: window)?.player.av.isMuted = true
        }
        try await show(recording.id)
        try await renames(recording.id, other.id, recordings, window, show: show)

        guard let page = page(in: window) else { return failures.append("No page") }
        guard page.player.isLoaded else { return failures.append("The sample didn't open") }
        // With nothing focused, then with the page reached by Tab.
        window.makeFirstResponder(nil)
        try await plays("Nothing focused", page, window)
        window.makeFirstResponder(field("Find in this recording", in: window))
        if holder(in: window) != "Find in this recording" { failures.append("Find didn't take the keyboard, so Tab has nowhere to start") }
        for _ in 0..<4 where window.firstResponder is NSTextView { try await press(.tab, in: window) }
        if window.firstResponder is NSTextView { failures.append("Tab never got to the page") }
        try await plays("Tabbed to", page, window)

        try await click(title, in: window)
        for prompt in ["Title", "Find in this recording", "Tell me what to change…"] { try await types(prompt, page, window) }
        recordings.notes.ask.thread(recordings.store.directory(recording.id)).open()
        try await settle(0.5)
        try await types("Ask about this recording…", page, window)

        // SwiftUI describes its views only while something like VoiceOver is about.
        NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true, with: "AXEnhancedUserInterface")
        _ = element("", in: window.contentView!)
        try await settle(0.5)
        try await renamesAloud(recording.id, recordings, window)
        for (button, prompt) in [("Speaker 1", "Someone else…"), ("Add Categories", "Another topic")] {
            guard let button = element(button, in: window.contentView!) else { failures.append("No button “\(button)”"); continue }
            _ = button.accessibilityPerformPress?()
            try await settle(1)
            guard let popover = NSApp.windows.first(where: { field(prompt, in: $0) != nil }) else { failures.append("No popover with “\(prompt)”"); continue }
            try await types(prompt, page, popover)
            popover.close()
            try await settle(0.5)
        }
    }

    /// The title's words, at the top of the page.
    static let title = NSPoint(x: 50, y: 831)
    static let blank = NSPoint(x: 600, y: 300)

    /// The title is there to read until it's renamed, and what was typed or done on one page stays off the next.
    @MainActor static func renames(_ recording: UUID, _ other: UUID, _ recordings: RecordingsController, _ window: NSWindow,
                                   show: (UUID) async throws -> Void) async throws {
        func titled(_ id: UUID, _ expected: String, _ when: String) async throws {
            try await settle(0.3)
            let now = recordings[id]?.title ?? ""
            if now != expected { failures.append("\(when): the title is “\(now)” instead of “\(expected)”") }
        }
        func type(_ text: String) async throws { for letter in text { try await press(Key(String(letter)), in: window) } }
        func reads(_ when: String) {
            if field("Title", in: window) != nil { failures.append("\(when): the title can be typed in") }
            if window.firstResponder is NSTextView { failures.append("\(when): a field has the keyboard") }
        }
        /// Starts renaming, with all of the title selected.
        func rename(_ when: String) async throws {
            try await click(title, in: window)
            if (window.firstResponder as? NSTextView).map({ $0.selectedRange().length == ($0.string as NSString).length && !$0.string.isEmpty }) != true {
                failures.append("\(when): a click on the title didn't start renaming it")
            }
        }

        reads("Opened")
        try await type("x")
        try await click(blank, in: window)
        reads("Empty page clicked")
        try await type("x")
        try await titled(recording, "Memo", "Typed with nothing focused")

        try await rename("Esc")
        try await type("no")
        try await press(.escape, in: window)
        reads("Esc")
        try await titled(recording, "Memo", "Esc")

        try await rename("Return")
        try await type("one")
        try await press(.undo, in: window)
        if (window.firstResponder as? NSTextView)?.string != "Memo" { failures.append("⌘Z didn't take back what was typed in the title") }
        try await type(" 1")
        try await press(.enter, in: window)
        reads("Return")
        try await titled(recording, "Memo 1", "Return")
        if let page = page(in: window) { try await plays("Renamed", page, window) } else { failures.append("Renamed: no page") }

        try await rename("Click beside")
        try await type("two")
        try await click(blank, in: window)
        reads("Click beside")
        try await type("x")
        try await titled(recording, "two", "Click beside")

        // To Ask with the title half typed, and ⌘Z there with nothing of its own to take back.
        try await rename("Ask")
        try await type("three")
        let ask = recordings.notes.ask.thread(recordings.store.directory(recording))
        ask.open()
        try await settle(0.5)
        for _ in 0..<2 { try await press(.undo, in: window) }
        try await type("q")
        if ask.draft != "q" { failures.append("Ask: typed “\(ask.draft)” instead of “q”") }
        try await titled(recording, "three", "Ask")
        ask.draft = ""
        ask.close()

        // To another recording with the title half typed.
        try await rename("Another recording")
        try await type("Memo")
        try await show(other)
        reads("Another recording")
        try await type("x")
        try await titled(recording, "Memo", "Another recording")
        try await titled(other, "Other", "Another recording")

        // Something ⌘Z can take back, then another recording. ⌘Z there has nothing to do, whether the page before is still
        // about, when it would change a recording that isn't showing, or gone, when calling it would crash.
        var gone = 0
        let asks = recordings.notes.ask.thread(recordings.store.directory(other))
        for (focus, start) in [("nothing", {}), ("the title", { try await rename("Undo") }), ("Ask", { asks.open(); try await settle(0.5) })] as [(String, () async throws -> Void)] {
            for keeps in [true, false] {
                try await show(recording)
                let before = nameVoice(keeps: keeps, in: window)
                try await settle(0.7)
                if window.undoManager?.canUndo != true { failures.append("Naming a voice can't be undone") }
                try await show(other)
                if before.page == nil { gone += 1 }
                try await start()
                for _ in 0..<2 { try await press(.undo, in: window) }
                if await recordings.store.speakerNames(recording)["Speaker 1"] != "Maya" { failures.append("⌘Z in \(focus) changed the recording that isn't showing") }
                try await recordings.store.nameSpeakers(recording, ["Speaker 1": ""])
                before.kept = nil
            }
        }
        // SwiftUI's toolbar can hold on to it for a while, so not every time.
        if gone == 0 { failures.append("The page before never went, so a crash wouldn't show") }
        asks.close()
        // On its own page it still does.
        try await show(recording)
        page(in: window)?.rename("Speaker 1", to: "Maya")
        try await settle(0.7)
        if await recordings.store.speakerNames(recording)["Speaker 1"] != "Maya" { failures.append("The voice wasn't named, so there's nothing to undo") }
        try await press(.undo, in: window)
        try await settle(0.5)
        if let name = await recordings.store.speakerNames(recording)["Speaker 1"] { failures.append("⌘Z on its own page left the voice as “\(name)”") }
    }

    /// Pressed as VoiceOver presses it, the title still gets the keyboard, but not from a field that took it right after.
    @MainActor static func renamesAloud(_ recording: UUID, _ recordings: RecordingsController, _ window: NSWindow) async throws {
        PageApp.page = window
        defer { PageApp.page = nil }
        let ask = recordings.notes.ask.thread(recordings.store.directory(recording))
        func rename(_ from: String) {
            guard let button = element(recordings[recording]?.title ?? "", in: window.contentView!) else { return failures.append("VoiceOver, from \(from): no title to press") }
            if button.accessibilityPerformPress?() != true { failures.append("VoiceOver, from \(from): the title can't be pressed") }
        }
        func holder() -> String? { Self.holder(in: window) }
        for from in ["Ask", "the page"] {
            if from == "the page" { ask.close(); window.makeFirstResponder(nil) }
            try await settle(0.5)
            rename(from)
            try await settle(0.5)
            if holder() != "Title" { failures.append("VoiceOver, from \(from): the title was pressed, and the keyboard is with \(holder() ?? "no field")") }
            page(in: window)?.renaming = nil
            try await settle(0.3)
        }
        ask.open()
        try await settle(0.5)
        rename("Ask")
        window.makeFirstResponder(field("Ask about this recording…", in: window))
        try await settle(0.5)
        if holder() != "Ask about this recording…" { failures.append("VoiceOver: the title took the keyboard back from Ask; it's with \(holder() ?? "no field")") }
        page(in: window)?.renaming = nil
        try await settle(0.3)

        // Ask's shortcut right after, with keys already waiting behind it, before, while and after the title becomes a
        // field: they all go to Ask, on from its draft, and the title stays.
        guard let page = page(in: window), let title = recordings[recording]?.title else { return failures.append("No page") }
        for opened in [false, true] {
            for wait in [nil, 0, 1, 2, 4, 8, 50] as [Int?] {
                if opened { ask.open() } else { ask.close() }
                ask.draft = "so "
                try await rest(page)
                rename("Ask at once")
                if let wait { try await Task.sleep(for: .milliseconds(wait)) }
                for key in [.ask, Key("a"), .space, Key("b"), .left, Key("c")] as [Key] { send(key, in: window) }
                try await settle(0.4)
                let now = recordings[recording]?.title ?? "", when = "Ask \(wait.map { "\($0) ms" } ?? "at once") after Rename, \(opened ? "open" : "closed")"
                if ask.draft != "so a cb" || holder() != "Ask about this recording…" { failures.append("\(when): Ask has “\(ask.draft)”, and the keyboard is with \(holder() ?? "no field")") }
                if now != title || field("Title", in: window) != nil { failures.append("\(when): the title is “\(now)”\(field("Title", in: window) == nil ? "" : ", still a field")") }
                if page.player.playing || page.player.time != 100 { failures.append("\(when): typing moved the player") }
            }
        }
        // What an input method has half typed is kept too.
        rename("Ask, half typed")
        try await settle(0.5)
        (window.firstResponder as? NSTextView)?.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        send(.ask, in: window)
        try await settle(0.4)
        if recordings[recording]?.title != "にほ" { failures.append("Ask: a title half typed was saved as “\(recordings[recording]?.title ?? "")”") }
        ask.draft = ""
    }

    private final class Before {
        weak var page: RecordingPage?
        var kept: RecordingPage?
    }

    /// Apart from what waits, which would hold on to the page.
    @MainActor private static func nameVoice(keeps: Bool, in window: NSWindow) -> Before {
        let before = Before()
        before.page = page(in: window)
        if keeps { before.kept = before.page }
        before.page?.rename("Speaker 1", to: "Maya")
        return before
    }

    /// Typing, moving, selecting and replacing work as in any field, and the player stays where it is.
    @MainActor static func types(_ prompt: String, _ page: RecordingPage, _ window: NSWindow) async throws {
        guard let field = field(prompt, in: window) else { return failures.append("No field “\(prompt)”") }
        window.makeFirstResponder(field)
        try await settle()
        guard let editor = window.firstResponder as? NSTextView, holder(in: window) == prompt else { return failures.append("“\(prompt)” didn't take the keyboard") }
        editor.selectAll(nil)
        try await rest(page)
        // "a b", the space selected and replaced: "acb". Then a space at the end, and a letter a word back.
        for key in [Key("a"), .space, Key("b"), .left, .left.with(.shift), Key("c"), .right, .space, .left.with(.option), Key("d")] {
            try await press(key, in: window)
        }
        if editor.string != "dacb " { failures.append("“\(prompt)” has “\(editor.string)” instead of “dacb ”") }
        if page.player.playing || page.player.time != 100 { failures.append("Typing in “\(prompt)” moved the player") }
        guard window is PageWindow else { return }
        // The shortcuts meant for while typing still reach it.
        let typed = editor.string
        try await rest(page)
        try await press(.right.with([.option, .command]), in: window)
        if page.player.time != 105 { failures.append("⌥⌘→ didn't skip from “\(prompt)”") }
        try await press(.space.with(.option), in: window)
        if !page.player.playing { failures.append("⌥Space didn't play from “\(prompt)”") }
        if editor.string != typed { failures.append("A player shortcut changed “\(prompt)”") }
        page.player.pause()
    }

    @MainActor static func plays(_ focus: String, _ page: RecordingPage, _ window: NSWindow) async throws {
        try await rest(page)
        try await press(.left, in: window)
        if page.player.time != 95 { failures.append("\(focus): ← went to \(page.player.time)") }
        try await press(.right, in: window)
        if page.player.time != 100 { failures.append("\(focus): → went to \(page.player.time)") }
        try await press(.space, in: window)
        if !page.player.playing { failures.append("\(focus): Space didn't play") }
        try await press(.space, in: window)
        if page.player.playing { failures.append("\(focus): Space didn't pause") }
    }

    @MainActor static func rest(_ page: RecordingPage) async throws {
        page.player.pause()
        page.player.seek(100)
        try await settle(0.3)
    }

    @MainActor static func settle(_ seconds: Double = 0.1) async throws { try await Task.sleep(for: .seconds(seconds)) }

    // MARK: Keys

    struct Key {
        var characters: String, code: UInt16 = 0, modifiers: NSEvent.ModifierFlags = []
        init(_ characters: String, _ code: UInt16 = 0, _ modifiers: NSEvent.ModifierFlags = []) {
            (self.characters, self.code, self.modifiers) = (characters, code, modifiers)
        }
        func with(_ more: NSEvent.ModifierFlags) -> Key { Key(characters, code, modifiers.union(more)) }
        static let space = Key(" ", 49), tab = Key("\t", 48), enter = Key("\r", 36), escape = Key("\u{1B}", 53), undo = Key("z", 6, .command), ask = Key("a", 0, [.command, .option])
        static let left = Key("\u{F702}", 123, [.function, .numericPad]), right = Key("\u{F703}", 124, [.function, .numericPad])
    }

    /// As the app hands on a key: to the monitors, then as a shortcut to the window and the menus, then to what has the
    /// keyboard. Its own way there leaves out the shortcuts while the window isn't really key, so only its monitors count.
    @MainActor static func press(_ key: Key, in window: NSWindow) async throws {
        send(key, in: window)
        try await settle()
    }

    /// Without waiting, as keys come that were typed while the app was busy.
    @MainActor static func send(_ key: Key, in window: NSWindow) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: key.modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: window.windowNumber, context: nil, characters: key.characters, charactersIgnoringModifiers: key.characters,
                                     isARepeat: false, keyCode: key.code)!
        (passedOn, PageWindow.holdsKeys) = (false, true)
        NSApp.sendEvent(event)
        PageWindow.holdsKeys = false
        if passedOn, !window.performKeyEquivalent(with: event), NSApp.mainMenu?.performKeyEquivalent(with: event) != true { window.sendEvent(event) }
    }

    /// Through the app's queue, as the mouse's own clicks come.
    @MainActor static func click(_ point: NSPoint, in window: NSWindow) async throws {
        for (type, wait) in [(NSEvent.EventType.leftMouseDown, 0.05), (.leftMouseUp, 0.4)] {
            NSApp.postEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!, atStart: false)
            try await settle(wait)
        }
    }

    // MARK: Finding things

    /// The page on show, held by nothing here: another recording has to be able to let go of it.
    @MainActor static func page(in window: NSWindow) -> RecordingPage? {
        func find(_ view: NSView) -> RecordingPage? {
            if view is RecordingInput.Watcher { return Mirror(reflecting: view).descendant("page") as? RecordingPage }
            for child in view.subviews { if let page = find(child) { return page } }
            return nil
        }
        return window.contentView.flatMap(find)
    }

    /// The field with the keyboard, by its prompt.
    @MainActor static func holder(in window: NSWindow) -> String? { ((window.firstResponder as? NSTextView)?.delegate as? NSTextField)?.placeholderString }

    @MainActor static func field(_ prompt: String, in window: NSWindow) -> NSTextField? {
        func find(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable, field.placeholderString == prompt { return field }
            for child in view.subviews { if let field = find(child) { return field } }
            return nil
        }
        return window.contentView.flatMap(find)
    }

    /// SwiftUI draws its plain buttons itself, so they're found as VoiceOver finds them.
    @MainActor static func element(_ label: String, in parent: NSObject) -> AnyObject? {
        for case let child as NSObject in (parent as? NSAccessibilityProtocol)?.accessibilityChildren() ?? [] {
            if child.value(forKey: "accessibilityLabel") as? String == label { return child }
            if let found = element(label, in: child) { return found }
        }
        return nil
    }

    // MARK: The sample

    /// Synthetic: 200 silent seconds with two voices and a summary.
    @MainActor static func sample(in store: RecordingStore, media: URL, title: String = "Memo") async throws -> Recording {
        do {
            let file = try AVAudioFile(forWriting: media, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1])
            let second = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000)!
            second.frameLength = 16_000
            for _ in 0..<200 { try file.write(from: second) }
        }
        var recording = Recording(title: title, source: RecordingSource(name: "Memo.m4a", file: try RecordingStore.reference(media)))
        recording.media = RecordingMediaFacts(duration: 200, hasAudio: true, hasVideo: false)
        for stage in [RecordingStage.transcript, .pictures, .summary] { recording[stage] = RecordingWork(.done) }
        try await store.add(recording)
        let turns = ["Speaker 1", "Speaker 2"].enumerated().map { index, voice in
            TranscriptTurn(speaker: voice, label: voice, track: .system, start: Double(index) * 20, end: Double(index) * 20 + 15,
                           text: "The handrail stops short of the door.", words: [])
        }
        try await store.save(RecordingTranscript(turns: turns, engine: "sample", hasWordTimes: false), for: recording.id)
        let evidence = await store.evidenceRevision(recording.id)
        try await store.save(RecordingSummary(title: "Memo", overview: "The handrail has to be longer.", keyPoints: [], chapters: [], written: .init(
            tool: "codex", model: "sample", effort: "low", style: .concise, ask: nil, createdAt: Date(), seconds: 1, requests: 1, images: 0,
            evidence: evidence, speakers: [:], gaps: [], promptVersion: 1)), for: recording.id)
        return recording
    }
}

@MainActor private final class Shown: ObservableObject {
    @Published var id: UUID
    init(_ id: UUID) { self.id = id }
}

/// The recording picked, as the list beside it has it, clear of the toolbar.
private struct ShownRecording: View {
    @ObservedObject var shown: Shown
    @ObservedObject var recordings: RecordingsController

    var body: some View { if let recording = recordings[shown.id] { RecordingDetailView(recording: recording, controller: recordings).padding(.top, 60) } }
}

/// Its key window is the page's, as far as the page can tell.
private final class PageApp: NSApplication {
    static weak var page: NSWindow?
    override var keyWindow: NSWindow? { Self.page }
}

/// Clear and far from every display, and key as far as its views can tell.
private final class PageWindow: NSWindow {
    /// Keys stop at the windows.
    static var holdsKeys = false
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// A popover would be moved onto a display, so no other window is ever shown.
    static func keepOthersOut() {
        method_exchangeImplementations(class_getInstanceMethod(NSWindow.self, #selector(NSWindow.sendEvent(_:)))!,
                                       class_getInstanceMethod(NSWindow.self, #selector(NSWindow.sendUnlessHeld(_:)))!)
        method_exchangeImplementations(class_getInstanceMethod(NSWindow.self, #selector(NSWindow.order(_:relativeTo:)))!,
                                       class_getInstanceMethod(NSWindow.self, #selector(NSWindow.orderPage(_:relativeTo:)))!)
    }
}

private extension NSWindow {
    @objc func sendUnlessHeld(_ event: NSEvent) { if event.type != .keyDown || !PageWindow.holdsKeys { sendUnlessHeld(event) } }
    @objc func orderPage(_ place: NSWindow.OrderingMode, relativeTo other: Int) { if self is PageWindow { orderPage(place, relativeTo: other) } }
}
