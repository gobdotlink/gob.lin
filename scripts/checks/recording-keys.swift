import AppKit
import AVFoundation
import GoblinMeetings
@testable import GoblinApp
import SwiftUI

/// A recording's page and its popovers, with real key events sent to them: what's typed stays in the field that has the
/// keyboard, and Space and the arrows play and move from the page itself. Nothing shows on screen or takes the keyboard.
@main
struct RecordingKeyChecks {
    @MainActor static var failures: [String] = []
    /// Not swallowed by one of the page's monitors.
    @MainActor static var passedOn = false

    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        PageWindow.keepOthersOut()
        Task {
            do { try await check() } catch { failures.append("\(error)") }
            print(failures.isEmpty ? "Recording keys: fields, popovers and player keys passed." : failures.map { "FAIL: " + $0 }.joined(separator: "\n"))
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
        let page = RecordingPage(recording, controller: recordings)
        await page.load(recording)
        page.player.av.isMuted = true
        let window = PageWindow(contentRect: NSRect(x: -20_000, y: 0, width: 640, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.alphaValue = 0
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RecordingDetailView(recording: recording, controller: recordings, previewPage: page))
        window.orderBack(nil)
        try await settle(1)
        guard page.player.isLoaded else { return failures.append("The sample didn't open") }
        // After the page's own, so it hears only what they let through.
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { passedOn = true; return $0 }
        defer { monitor.map(NSEvent.removeMonitor) }

        // With nothing focused, then with the page reached by Tab.
        window.makeFirstResponder(nil)
        try await plays("Nothing focused", page, window)
        window.makeFirstResponder(field("Find in this recording", in: window))
        for _ in 0..<4 where window.firstResponder is NSTextView { try await press(.tab, in: window) }
        if window.firstResponder is NSTextView { failures.append("Tab never got to the page") }
        try await plays("Tabbed to", page, window)

        for prompt in ["Title", "Find in this recording", "Tell me what to change…"] { try await types(prompt, page, window) }
        recordings.notes.ask.thread(recordings.store.directory(recording.id)).open()
        try await settle(0.5)
        try await types("Ask about this recording…", page, window)

        // SwiftUI describes its views only while something like VoiceOver is about.
        NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true, with: "AXEnhancedUserInterface")
        _ = element("", in: window.contentView!)
        try await settle(0.5)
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

    /// Typing, moving, selecting and replacing work as in any field, and the player stays where it is.
    @MainActor static func types(_ prompt: String, _ page: RecordingPage, _ window: NSWindow) async throws {
        guard let field = field(prompt, in: window) else { return failures.append("No field “\(prompt)”") }
        window.makeFirstResponder(field)
        try await settle()
        guard let editor = window.firstResponder as? NSTextView else { return failures.append("“\(prompt)” didn't take the keyboard") }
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
        static let space = Key(" ", 49), tab = Key("\t", 48)
        static let left = Key("\u{F702}", 123, [.function, .numericPad]), right = Key("\u{F703}", 124, [.function, .numericPad])
    }

    /// As the app hands on a key: to the monitors, then as a shortcut, then to what has the keyboard. It does only the
    /// first by itself here, as none of its windows is really key.
    @MainActor static func press(_ key: Key, in window: NSWindow) async throws {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: key.modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: window.windowNumber, context: nil, characters: key.characters, charactersIgnoringModifiers: key.characters,
                                     isARepeat: false, keyCode: key.code)!
        passedOn = false
        NSApp.sendEvent(event)
        if passedOn, !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
        try await settle()
    }

    // MARK: Finding things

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
    @MainActor static func sample(in store: RecordingStore, media: URL) async throws -> Recording {
        do {
            let file = try AVAudioFile(forWriting: media, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1])
            let second = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000)!
            second.frameLength = 16_000
            for _ in 0..<200 { try file.write(from: second) }
        }
        var recording = Recording(title: "Memo", source: RecordingSource(name: "Memo.m4a", file: try RecordingStore.reference(media)))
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

/// Clear and far from every display, and key as far as its views can tell.
private final class PageWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// A popover would be moved onto a display, so no other window is ever shown.
    static func keepOthersOut() {
        method_exchangeImplementations(class_getInstanceMethod(NSWindow.self, #selector(NSWindow.order(_:relativeTo:)))!,
                                       class_getInstanceMethod(NSWindow.self, #selector(NSWindow.orderPage(_:relativeTo:)))!)
    }
}

private extension NSWindow {
    @objc func orderPage(_ place: NSWindow.OrderingMode, relativeTo other: Int) { if self is PageWindow { orderPage(place, relativeTo: other) } }
}
