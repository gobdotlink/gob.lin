import AppKit
import AVFoundation
import GoblinCore
import GoblinEngines
import GoblinMeetings
@testable import GoblinApp
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Production views with isolated synthetic data and no system services: Settings, History, the
/// popover, first run and every overlay phase, in light and dark.
@main
struct SettingsCapture {
    @MainActor static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        GoblinBrand.registerFonts()
        let suite = "app.goblin.settings-capture." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try DictionaryRepository(url: directory.appendingPathComponent("dictionary.json")).save([
            DictionaryEntry(spelling: "Dev review", aliases: ["day review"]),
            DictionaryEntry(spelling: "gob.lin", aliases: ["goblin"]),
            DictionaryEntry(spelling: "Postgres", aliases: ["post grass"]),
            DictionaryEntry(spelling: "Sol", aliases: ["soul", "sole"], context: ["GPT", "6.1"]),
        ])
        defaults.set(try JSONEncoder().encode(HistoryRetention(maximumUnstarredCount: 500, maximumAgeDays: 30)), forKey: "history.retention")
        defaults.set(OverlayPosition.top.rawValue, forKey: "overlayPosition")
        // Meetings on, so the popover and the menu-bar mark have something to show; nothing records.
        defaults.set(true, forKey: MeetingsController.enabledKey)
        try RewriteSettingsStore.save(RewriteSettings(enabled: false, baseURL: "https://provider.invalid/v1", model: "example-model", cleanup: .light), defaults: defaults)
        // The starters with a few apps each, one of them sorted by gob.lin, and a profile with its own prompt.
        var profiles = CleanupProfiles(sortsApps: true, sorter: .openRouter)
        for (app, profile, automatic) in [("com.apple.Terminal", "code", false), ("com.apple.dt.Xcode", "code", true), ("com.apple.MobileSMS", "chat", false),
                                          ("com.apple.mail", "email", false), ("com.apple.Notes", "email", true)] {
            profiles.apps[app] = AppPlacement(profile: profile, automatic: automatic)
        }
        profiles.put(CleanupProfile(id: "tweets", name: "Posts", purpose: "Short public posts.", tone: .veryCasual,
                                    customPrompt: "Clean a speech-to-text transcript into one short post under 280 characters. Keep the speaker's words and voice."))
        try CleanupProfileStore.save(profiles, defaults: defaults)
        defaults.set(true, forKey: MeetingsController.enabledKey)
        defaults.set(true, forKey: MeetingsController.setupFinishedKey)
        defaults.set(["com.apple.FaceTime": "always"], forKey: MeetingsController.appPoliciesKey)
        defaults.set(["com.hnc.Discord"], forKey: MeetingsController.neverAskKey)
        defaults.set(true, forKey: MeetingsController.rememberVoicesKey)
        defaults.set(true, forKey: RecordingsController.rememberVoicesKey)
        defaults.set(true, forKey: RecordingsController.coversNamedKey)
        defaults.set(true, forKey: MeetingsController.keepScreensKey)
        try seedHoard(defaults)
        SystemAudioAccess.shared.override = .granted
        ScreenRecordingAccess.shared.override = true
        let sampleMeetings = try SampleMeetings.write(in: directory.appendingPathComponent("Meetings", isDirectory: true))
        // Notes were said yes to once, so the weekly sync has them; the design crit shows what writing them looks like.
        defaults.set(true, forKey: MeetingNotesModel.consentKey)
        let diagnostics = DiagnosticEnvironment(microphonePermission: .notRequested,
                accessibilityPermission: .denied, inputMonitoringPermission: .denied,
                microphoneNames: ["Preview microphone"], defaultMicrophoneName: "Preview microphone")
        let model = AppModel(dataDirectory: directory, defaults: defaults, servicesEnabled: false, diagnosticEnvironment: diagnostics)
        precondition(model.overlay.position == .top, "Saved overlay position must apply before Settings or Preview opens")
        model.meetings.notes.usePreview(tools: SampleMeetings.notesTools, models: SampleMeetings.notesModels)
        model.meetings.aiApps.usePreview([.claudeCode: .connected, .codex: .notConnected, .claudeDesktop: .notInstalled])
        let emptyDirectory = directory.appendingPathComponent("empty", isDirectory: true)
        let empty = AppModel(dataDirectory: emptyDirectory, defaults: defaults, servicesEnabled: false, diagnosticEnvironment: diagnostics)
        let lifecycle = GoblinApplicationDelegate()
        lifecycle.model = model
        app.delegate = lifecycle
        let destination = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "docs/screenshots", isDirectory: true)
        let only = CommandLine.arguments.dropFirst(2).first { !$0.hasPrefix("--") }
        let compactSize = CommandLine.arguments.contains("--compact") ? NSSize(width: 970, height: 620) : nil
        var captureFailed = false
        let capture = Task { @MainActor in
            do {
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                try await seedHistory(model.history)
                precondition(model.dictionary.entries.count == 4 && model.dictionary.available)
                // Two fixes of one word, so the Dictionary page offers it with the context they share.
                for (heard, after) in [("rock", "review"), ("rock", "agent")] {
                    model.dictionary.offerCorrection(dictated: "ask the Claude 5 \(heard) \(after) for this",
                                                     edited: "ask the Claude 5 Rook \(after) for this",
                                                     scope: DictionaryScope(application: "com.t3tools.t3code", project: "gob.lin"))
                }
                var last: NSWindow?
                @MainActor func shoot(_ name: String, _ view: some View, size: NSSize, dark: Bool = false,
                                      settle: Duration = .milliseconds(700)) async throws {
                    // A fresh window per shot, so one view's toolbar never leaks into the next capture.
                    last?.orderOut(nil)
                    let window = CaptureWindow(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
                    last = window
                    window.isReleasedWhenClosed = false
                    window.title = name.hasPrefix("paste-") ? "Paste from History" : "gob.lin — \(name)"
                    window.setContentSize(size)
                    install(view, in: window, dark: dark)
                    window.park()
                    window.orderBack(nil)
                    window.becomeMain()
                    window.becomeKey()
                    try await Task.sleep(for: settle)
                    // A toolbar resizes the window once it is shown.
                    window.park()
                    try snapshot(window, to: destination.appendingPathComponent("design-\(name).png"))
                    print("Captured \(name)")
                }
                func wanted(_ group: String) -> Bool { only == nil || only == group }

                if only == "long-shortcut" {
                    model.hotkeys.setShortcut(HotkeyShortcut(modifierKeys: [59, 62, 58, 61, 56, 60, 55, 54]))
                    model.settingsSelection = .general
                    for dark in [false, true] {
                        let suffix = dark ? "-dark" : ""
                        try await shoot("long-shortcut" + suffix, SettingsView(model: model, speechModels: model.speechModels),
                                        size: NSSize(width: 970, height: 620), dark: dark)
                        try await shoot("long-setup" + suffix, OnboardingView(model: model, startAt: .firstTake),
                                        size: NSSize(width: 660, height: 516), dark: dark)
                    }
                }
                if only == "command" {
                    model.settingsSelection = .general
                    for dark in [false, true] {
                        try await shoot("settings-command-setup" + (dark ? "-dark" : ""), SettingsView(model: model, speechModels: model.speechModels),
                                        size: NSSize(width: 970, height: 720), dark: dark)
                    }
                    var cleanup = RewriteSettingsStore.load(defaults: defaults)
                    cleanup.selectProvider(.cerebras)
                    cleanup.enabled = true
                    try RewriteSettingsStore.save(cleanup, defaults: defaults)
                    for dark in [false, true] {
                        try await shoot("settings-command-off" + (dark ? "-dark" : ""), SettingsView(model: model, speechModels: model.speechModels),
                                        size: NSSize(width: 970, height: 620), dark: dark)
                    }
                    let option = CGEventFlags.maskAlternate.rawValue
                    model.hotkeys.setShortcut(HotkeyShortcut(keyCode: 30, modifiers: option, keyLabel: "]"))
                    model.hotkeys.setCommandShortcut(HotkeyShortcut(keyCode: 33, modifiers: option, keyLabel: "["))
                    for dark in [false, true] {
                        let suffix = dark ? "-dark" : ""
                        try await shoot("settings-command" + suffix, SettingsView(model: model, speechModels: model.speechModels),
                                        size: NSSize(width: 970, height: 620), dark: dark)
                        for (name, overlay) in overlayPhases() where name.hasPrefix("command-") {
                            try await shoot("overlay-" + name + suffix, ZStack { AppBackdrop(); DictationOverlay(model: overlay) },
                                            size: DictationOverlay.panelSize, dark: dark)
                        }
                    }
                    model.settingsSelection = .history
                    model.history.section = .commands
                    let size = NSSize(width: 970, height: 620)
                    try await shoot("commands-empty", SettingsView(model: model, speechModels: model.speechModels), size: size)
                    let sample = CommandResult(text: "Could we move the design review to Thursday? That gives us time to try the new shortcuts.",
                                               applicationName: "Mail", bundleIdentifier: "com.apple.mail")
                    let older = CommandResult(createdAt: Date().addingTimeInterval(-7200), text: "The meeting starts at noon.",
                                              applicationName: "Safari", bundleIdentifier: "com.apple.Safari")
                    guard await model.history.saveCommand(older), await model.history.saveCommand(sample) else { throw CaptureError.seed }
                    model.history.commandFocus = sample.id
                    model.keepUnsavedCommand(CommandResult(text: "A result available until copied or discarded."))
                    for dark in [false, true] {
                        let suffix = dark ? "-dark" : ""
                        try await shoot("commands" + suffix, SettingsView(model: model, speechModels: model.speechModels),
                                        size: size, dark: dark)
                        for section in [HistoryModel.Section.dictations, .commands] {
                            let results = PasteHistoryResults()
                            results.section = section
                            let name = section == .commands ? "paste-commands" : "paste-dictations"
                            try await shoot(name + suffix, PasteHistoryPicker(history: model.history, results: results,
                                            paste: { _ in }, cancel: {}), size: NSSize(width: 700, height: 420), dark: dark)
                        }
                        try await shoot("popover-command" + suffix, popover(model), size: NSSize(width: 420, height: 900), dark: dark)
                    }
                    model.settingsSelection = .general
                    model.hotkeys.setShortcut(.fn)
                    model.hotkeys.setCommandShortcut(.optionSpace)
                    model.hotkeys.setShortcut(.optionSpace)
                    for dark in [false, true] {
                        try await shoot("onboarding-command-conflict" + (dark ? "-dark" : ""), OnboardingView(model: model, startAt: .firstTake),
                                        size: NSSize(width: 660, height: 516), dark: dark)
                    }
                    cleanup.selectProvider(.local)
                    cleanup.baseURL = "https://models.example.com/v1"
                    try RewriteSettingsStore.save(cleanup, defaults: defaults)
                    model.hotkeys.setCommandShortcut(HotkeyShortcut(modifierKeys: [62, 61]))
                    model.hotkeys.setCommandShortcut(.fn)
                    for dark in [false, true] {
                        try await shoot("settings-command-conflict" + (dark ? "-dark" : ""), SettingsView(model: model, speechModels: model.speechModels),
                                        size: NSSize(width: 970, height: 620), dark: dark)
                    }
                }
                if wanted("settings") {
                    let size = compactSize ?? NSSize(width: 1040, height: 1080)
                    for page in SettingsSection.allCases where page != .meetings {
                        model.settingsSelection = page
                        if page == .diagnostics { model.diagnostics.report(.modelUnavailable) }
                        try await shoot("settings-\(page.rawValue.lowercased().replacingOccurrences(of: " ", with: "-"))", SettingsView(model: model, speechModels: model.speechModels), size: size)
                    }
                    // Every page in dark too: DESIGN.md asks for both appearances of whatever a change touches.
                    for page in SettingsSection.allCases where page != .history && page != .insights && page != .meetings {
                        model.settingsSelection = page
                        try await shoot("settings-\(page.rawValue.lowercased().replacingOccurrences(of: " ", with: "-"))-dark", SettingsView(model: model, speechModels: model.speechModels), size: size, dark: true)
                    }
                    // A starter profile, and one with its own prompt.
                    let original = RewriteSettingsStore.load(defaults: defaults)
                    var enabled = original
                    enabled.enabled = true
                    try RewriteSettingsStore.save(enabled, defaults: defaults)
                    model.settingsSelection = .cleanup
                    for profile in ["code", "tweets"] {
                        model.cleanupProfileFocus = profile
                        for dark in [false, true] {
                            try await shoot("settings-cleanup-\(profile)\(dark ? "-dark" : "")", SettingsView(model: model, speechModels: model.speechModels),
                                            size: compactSize ?? NSSize(width: 1040, height: 2200), dark: dark)
                        }
                    }
                    model.cleanupProfileFocus = nil
                    try RewriteSettingsStore.save(original, defaults: defaults)
                    defaults.set(false, forKey: MeetingsController.enabledKey)
                    defaults.set(false, forKey: MeetingsController.setupFinishedKey)
                    model.settingsSelection = .meetingRecording
                    for dark in [false, true] {
                        try await shoot("settings-recording-off" + (dark ? "-dark" : ""), SettingsView(model: model), size: size, dark: dark)
                    }
                    defaults.set(true, forKey: MeetingsController.enabledKey)
                    defaults.set(true, forKey: MeetingsController.setupFinishedKey)
                    empty.settingsSelection = .dictionary
                    try await shoot("settings-dictionary-empty-dark", SettingsView(model: empty, speechModels: empty.speechModels), size: compactSize ?? NSSize(width: 1040, height: 1080), dark: true)
                    model.diagnostics.resolve(.model)
                    let provider = CleanupProviderSheet(settings: RewriteSettingsStore.load(defaults: defaults), defaults: defaults,
                                                        inspectCredentials: false, turnOn: false, onSave: { _ in }, onFailure: { _ in })
                    try await shoot("settings-cleanup-provider", provider, size: NSSize(width: 680, height: 520))
                    try await shoot("settings-cleanup-provider-dark", provider, size: NSSize(width: 680, height: 520), dark: true)
                    // OpenAI's own API adds the Speed row.
                    var openAI = RewriteSettings(enabled: true, cleanup: .light, provider: .openAI)
                    openAI.configuration = RewriteProvider.openAI.configuration
                    openAI.model = "gpt-6-astra"
                    openAI.reasoning = .automatic // Astra can't turn reasoning off.
                    openAI.serviceTier = .ultrafast
                    let openAIProvider = CleanupProviderSheet(settings: openAI, defaults: defaults, inspectCredentials: false, turnOn: false,
                                                              onSave: { _ in }, onFailure: { _ in })
                    try await shoot("settings-cleanup-provider-openai", openAIProvider, size: NSSize(width: 680, height: 520))
                    try await shoot("settings-cleanup-provider-openai-dark", openAIProvider, size: NSSize(width: 680, height: 520), dark: true)
                    let sol = model.dictionary.entries.first { $0.spelling == "Sol" }!
                    for dark in [false, true] {
                        try await shoot("settings-dictionary-entry\(dark ? "-dark" : "")", DictionaryEntryEditor(entry: sol, model: model.dictionary).background(Color(nsColor: .windowBackgroundColor)),
                                        size: NSSize(width: 460, height: 740), dark: dark)
                    }
                }
                if wanted("icloud") {
                    // Privacy's iCloud group with its switches, once for each sync status.
                    model.settingsSelection = .privacy
                    model.dictionary.canSync = true
                    let statuses: [(String, HistorySyncStatus)] = [("syncing", .syncing), ("waiting", .waitingForAccount), ("full", .iCloudFull),
                                                                   ("update", .needsUpdate), ("purged", .purged), ("account", .differentAccount), ("off", .off)]
                    for (name, status) in statuses {
                        model.historySync.preview(status)
                        model.meetingsSync.preview(status)
                        for dark in [false, true] {
                            let privacy = SettingsView(model: model, speechModels: model.speechModels)
                                .defaultScrollAnchor(compactSize == nil ? nil : .bottom, for: .initialOffset)
                            try await shoot("settings-icloud-\(name)\(dark ? "-dark" : "")", privacy,
                                            size: compactSize ?? NSSize(width: 1040, height: 1080), dark: dark)
                        }
                    }
                }
                if wanted("history") {
                    model.settingsSelection = .history
                    try await shoot("history", SettingsView(model: model, speechModels: model.speechModels), size: NSSize(width: 1100, height: 720))
                    try await shoot("history-dark", SettingsView(model: model, speechModels: model.speechModels), size: NSSize(width: 1100, height: 720), dark: true)
                    model.settingsSelection = .insights
                    try await shoot("history-insights", SettingsView(model: model, speechModels: model.speechModels), size: NSSize(width: 1100, height: 720))
                    model.settingsSelection = .history
                    empty.settingsSelection = .history
                    try await shoot("history-empty", SettingsView(model: empty), size: NSSize(width: 970, height: 620))
                    try await shoot("history-narrow", SettingsView(model: model, speechModels: model.speechModels), size: NSSize(width: 970, height: 620))
                    // The whole Insights page with this Mac alone, then with an iPhone's dictations too.
                    let devices = AppModel(dataDirectory: directory.appendingPathComponent("devices", isDirectory: true), defaults: defaults, servicesEnabled: false)
                    try await seedHistory(devices.history)
                    try await seedPhone(devices.history)
                    model.settingsSelection = .insights
                    devices.settingsSelection = .insights
                    for dark in [false, true] {
                        try await shoot("history-insights-full\(dark ? "-dark" : "")", SettingsView(model: model, speechModels: model.speechModels), size: NSSize(width: 1100, height: 1500), dark: dark)
                        try await shoot("history-insights-devices\(dark ? "-dark" : "")", SettingsView(model: devices, speechModels: devices.speechModels), size: NSSize(width: 1100, height: 1500), dark: dark)
                    }
                    model.settingsSelection = .history
                }
                if wanted("hoard") {
                    // The whole Hoard, then the sidebar's new-treasure count from another page.
                    await model.hoard.refresh(meetings: true)
                    model.settingsSelection = .general
                    try await shoot("settings-hoard-badge", SettingsView(model: model, speechModels: model.speechModels), size: NSSize(width: 1040, height: 400))
                    model.settingsSelection = .hoard
                    for dark in [false, true] {
                        try seedHoard(defaults)
                        let overview = AppModel(dataDirectory: directory, defaults: defaults, servicesEnabled: false,
                                                diagnosticEnvironment: diagnostics)
                        overview.settingsSelection = .hoard
                        await overview.hoard.refresh(meetings: true)
                        checkHoardOrdering(overview.hoard.ledger)
                        try await shoot("hoard-overview\(dark ? "-dark" : "")",
                                        SettingsView(model: overview, speechModels: overview.speechModels),
                                        size: NSSize(width: 970, height: 620), dark: dark, settle: .seconds(1))
                        try await shoot("hoard-full\(dark ? "-dark" : "")", SettingsView(model: model, speechModels: model.speechModels),
                                        size: NSSize(width: 1100, height: 3600), dark: dark, settle: .seconds(1))
                        // A wide window, where the shelves should use the room.
                        try await shoot("hoard-wide\(dark ? "-dark" : "")", SettingsView(model: model, speechModels: model.speechModels),
                                        size: NSSize(width: 1600, height: 1400), dark: dark, settle: .seconds(1))
                    }
                    for dark in [false, true] {
                        let suffix = dark ? "-dark" : ""
                        let previews: [(String, Bool, String?, HoardShelf?)] = [
                            ("finds", true, "secret-freezeframe", nil),
                            ("recordings", false, nil, .recordings),
                        ]
                        for (name, finds, treasure, shelf) in previews {
                            try seedHoard(defaults)
                            let hoard = HoardModel(defaults: defaults, history: model.history, meetings: model.meetings,
                                                   dictionary: model.dictionary, recordings: model.recordings)
                            await hoard.refresh(meetings: true)
                            checkHoardOrdering(hoard.ledger)
                            try await shoot("hoard-\(name)\(suffix)",
                                HoardView(hoard: hoard, meetings: model.meetings, eyes: GoblinEyes(),
                                          initialFinds: finds, initialTreasureID: treasure, initialShelf: shelf)
                                    .caseBackground().toolbar(removing: .title),
                                size: NSSize(width: 900, height: 780), dark: dark, settle: .seconds(1))
                            precondition(hoard.ledger.unseen.contains("secret-freezeframe"), "Opening the page preserves NEW")
                        }
                    }
                    // One treasure up close: found, next on its shelf, and a secret not found yet.
                    for (name, id) in [("found", "words-100000"), ("next", "words-250000"), ("secret", "secret-lurker"), ("recording-secret", "secret-freezeframe")] {
                        for dark in [false, true] {
                            try await shoot("hoard-treasure-\(name)\(dark ? "-dark" : "")",
                                            TreasureSheet(treasure: Hoard.treasure(id)!, hoard: model.hoard).background(GoblinBrand.caseBackground),
                                            size: NSSize(width: 380, height: 470), dark: dark)
                        }
                    }
                }
                if wanted("meetings") {
                    model.meetings.refreshList()
                    let meetingsSize = NSSize(width: 1180, height: 860)
                    for (name, id, transcript) in [("meetings", sampleMeetings.weekly, false), ("meetings-transcript", sampleMeetings.weekly, true),
                                                   ("meetings-in-person", sampleMeetings.inPerson, true), ("meetings-stopped", sampleMeetings.stopped, false)] {
                        for dark in [false, true] {
                            defaults.set(transcript, forKey: MeetingsView.showsTranscriptKey)
                            model.settingsSelection = .meetings
                            model.meetings.focusedMeetingID = id
                            try await shoot(name + (dark ? "-dark" : ""), SettingsView(model: model, speechModels: model.speechModels),
                                            size: meetingsSize, dark: dark, settle: .milliseconds(1_200))
                        }
                    }
                    defaults.set(false, forKey: MeetingsView.showsTranscriptKey)
                    let store = model.meetings.library.store
                    for (name, id, voice) in [("meetings-who", sampleMeetings.weekly, "Speaker 3"),
                                              ("meetings-who-in-person", sampleMeetings.inPerson, "Speaker 2")] {
                        let detail = try await store.detail(id)
                        let lanes = MeetingTimeline.lanes(detail.turns, kind: detail.summary.kind)
                        let player = MeetingPlayer()
                        player.load(microphone: detail.microphoneAudio, system: detail.systemAudio)
                        let unnamed = lanes.filter(\.needsName)
                        let sheet = WhoIsThisView(meeting: detail.summary, lane: lanes.first { $0.name == voice }!, lanes: lanes, turns: detail.turns,
                                                  participants: detail.participants, voiceSuggestions: detail.voiceSuggestions[voice] ?? [],
                                                  people: ["Ana Ruiz", "Mira Sol"], remembersVoices: true,
                                                  position: unnamed.count > 1 ? (unnamed.firstIndex { $0.name == voice } ?? 0, unnamed.count) : nil,
                                                  player: player, onName: { _ in }, onSkip: {}, onClose: {})
                            .background(Color(nsColor: .windowBackgroundColor))
                        for dark in [false, true] {
                            try await shoot(name + (dark ? "-dark" : ""), sheet, size: NSSize(width: 400, height: name == "meetings-who" ? 520 : 440), dark: dark)
                        }
                    }
                    // Someone heard beside you on the call's own mic: no participant list, no laptop card.
                    do {
                        let detail = try await store.detail(sampleMeetings.weekly)
                        let beside = TranscriptTurn(speaker: "Speaker 4", label: "Speaker 4", track: .microphone, start: 500, end: 512,
                                                    text: "I can take the lending bug, I was in that code last week anyway.")
                        let turns = (detail.turns + [beside]).sorted { $0.start < $1.start }
                        let lanes = MeetingTimeline.lanes(turns, kind: .call)
                        let player = MeetingPlayer()
                        player.load(microphone: detail.microphoneAudio, system: detail.systemAudio)
                        let sheet = WhoIsThisView(meeting: detail.summary, lane: lanes.first { $0.name == "Speaker 4" }!, lanes: lanes, turns: turns,
                                                  participants: detail.participants, remembersVoices: true, player: player, onName: { _ in }, onClose: {})
                            .background(Color(nsColor: .windowBackgroundColor))
                        for dark in [false, true] {
                            try await shoot("meetings-who-beside-you" + (dark ? "-dark" : ""), sheet, size: NSSize(width: 400, height: 330), dark: dark)
                        }
                        // Correcting a word by hand, from a transcript line's context menu.
                        let line = detail.turns.first { $0.text.contains("Okafur") } ?? detail.turns[0]
                        let correct = CorrectSpellingView(turn: line, turns: detail.turns, onCorrect: { _, _, _ in true }, onDone: {})
                            .background(Color(nsColor: .windowBackgroundColor))
                        for dark in [false, true] {
                            try await shoot("meetings-correct" + (dark ? "-dark" : ""), correct, size: NSSize(width: 340, height: 300), dark: dark)
                        }
                    }
                    // Settings › Meeting Recording › Notes when Codex adds the person's own instructions: before they've
                    // said it may, and after. Then with Codex set to another provider, and when it couldn't be checked.
                    let notes: MeetingNotesModel = model.meetings.notes
                    for (name, provider, included) in [("asks", "openai", false), ("included", "openai", true), ("provider", "acme", false), ("unchecked", nil, false)] {
                        guard case .ready(var codex) = SampleMeetings.notesTools[.codex] else { break }
                        codex.route = provider.map { CodexRoute(provider: $0, addsInstructions: true) }
                        notes.usePreview(tools: SampleMeetings.notesTools.merging([.codex: .ready(codex)]) { $1 }, models: SampleMeetings.notesModels)
                        notes.includesCodexInstructions = included
                        let section = Form { MeetingNotesSettingsSection(model: notes) }.formStyle(PlateFormStyle())
                            .frame(width: 760).background(GoblinBrand.caseBackground)
                        for dark in [false, true] {
                            try await shoot("settings-notes-codex-\(name)" + (dark ? "-dark" : ""), section, size: NSSize(width: 760, height: 560), dark: dark)
                        }
                    }
                    notes.includesCodexInstructions = false
                    notes.usePreview(tools: SampleMeetings.notesTools, models: SampleMeetings.notesModels)
                    // The notes on their own, and a meeting without them, as the Notes tab shows them.
                    for (name, id) in [("meetings-notes", sampleMeetings.weekly), ("meetings-notes-offer", sampleMeetings.design)] {
                        let detail = try await store.detail(id)
                        let notes = try await store.notes(id)
                        let player = MeetingPlayer()
                        player.load(microphone: detail.microphoneAudio, system: detail.systemAudio)
                        if name == "meetings-notes-offer" { defaults.set(false, forKey: MeetingNotesModel.consentKey) }
                        let section = MeetingNotesSection(meeting: detail.summary, notes: notes, stale: false, names: detail.speakerNames,
                                                          typedNotes: detail.typedNotes, unnamed: Set(detail.turns.map(\.speaker).filter(MeetingTimeline.isUnnamed)),
                                                          model: model.meetings.notes, player: player,
                                                          screens: SampleMeetings.sampleScreens(detail, notes))
                            .padding(28).frame(width: 820, alignment: .topLeading).background(GoblinBrand.plate)
                        for dark in [false, true] {
                            try await shoot(name + (dark ? "-dark" : ""), section, size: NSSize(width: 820, height: name == "meetings-notes" ? 1_560 : 200),
                                            dark: dark, settle: .milliseconds(1_200))
                        }
                        defaults.set(true, forKey: MeetingNotesModel.consentKey)
                    }
                    let mergeLine = MeetingChangeLine(message: "Speaker 3 is now part of Priya Shah.",
                                                      warning: "Sam Okafor doesn't have a voice yet.",
                                                      action: "Name Speaker 3 Sam Okafor Instead", onAction: {}, onUndo: {})
                        .padding(20).frame(width: 760, alignment: .leading).background(Color(nsColor: .windowBackgroundColor))
                    for dark in [false, true] {
                        try await shoot("meetings-merge" + (dark ? "-dark" : ""), mergeLine, size: NSSize(width: 760, height: 100), dark: dark)
                    }
                    for dark in [false, true] {
                        SystemAudioAccess.shared.override = .unknown
                        try await shoot("meetings-setup" + (dark ? "-dark" : ""), MeetingsSetupSheet(meetings: model.meetings, speechModels: model.speechModels, notifications: .notDetermined) {},
                                        size: NSSize(width: 620, height: 640), dark: dark)
                        // Back from System Settings and still without access: the switch may be on already.
                        SystemAudioAccess.shared.override = .denied
                        SystemAudioAccess.shared.needsReopen = true
                        try await shoot("meetings-setup-reopen" + (dark ? "-dark" : ""), MeetingsSetupSheet(meetings: model.meetings, speechModels: model.speechModels, notifications: .notDetermined) {},
                                        size: NSSize(width: 620, height: 660), dark: dark)
                        SystemAudioAccess.shared.override = .granted
                        try await shoot("meetings-setup-allowed" + (dark ? "-dark" : ""), MeetingsSetupSheet(meetings: model.meetings, speechModels: model.speechModels, notifications: .notDetermined) {},
                                        size: NSSize(width: 620, height: 640), dark: dark)
                    }
                    for dark in [false, true] {
                        model.settingsSelection = .meetingRecording
                        ScreenRecordingAccess.shared.override = true
                        try await shoot("meeting-recording" + (dark ? "-dark" : ""), SettingsView(model: model, speechModels: model.speechModels),
                                        size: NSSize(width: 1040, height: 1340), dark: dark, settle: .milliseconds(1_000))
                        // Shared screens: switched off, then each step of turning it on without Screen Recording.
                        let screens = ScreenRecordingAccess.shared
                        model.meetings.keepScreens = false
                        try await shoot("meeting-recording-screens-off" + (dark ? "-dark" : ""), SettingsView(model: model, speechModels: model.speechModels),
                                        size: NSSize(width: 1040, height: 820), dark: dark)
                        screens.override = false
                        model.meetings.keepScreensPending = true
                        for step in [ScreenRecordingAccess.Step.ask, .waiting, .reopen] {
                            screens.step = step
                            try await shoot("meeting-recording-screens-\(step)" + (dark ? "-dark" : ""), SettingsView(model: model, speechModels: model.speechModels),
                                            size: NSSize(width: 1040, height: 820), dark: dark)
                        }
                        screens.step = .ask
                        screens.override = true
                        model.meetings.keepScreensPending = false
                        model.meetings.keepScreens = true
                        SystemAudioAccess.shared.override = .denied
                        try await shoot("meeting-recording-permission-off" + (dark ? "-dark" : ""), SettingsView(model: model, speechModels: model.speechModels),
                                        size: NSSize(width: 1040, height: 560), dark: dark)
                        SystemAudioAccess.shared.override = .granted
                    }
                }
                if wanted("meetings") || only == "meeting-audio" {
                    let store = model.meetings.library.store
                    // Keep Audio Forever off, then on: on the page, in the list and in the transcript's line.
                    for (name, kept) in [("meetings-not-kept", false), ("meetings-kept", true)] {
                        for id in [sampleMeetings.stopped, sampleMeetings.weekly] { try await store.setStarred(id, kept) }
                        model.meetings.refreshList()
                        defaults.set(kept, forKey: MeetingsView.showsTranscriptKey)
                        for dark in [false, true] {
                            model.settingsSelection = .meetings
                            model.meetings.focusedMeetingID = sampleMeetings.stopped
                            try await shoot(name + (dark ? "-dark" : ""), SettingsView(model: model, speechModels: model.speechModels),
                                            size: NSSize(width: 1180, height: 860), dark: dark, settle: .milliseconds(1_200))
                        }
                    }
                    for id in [sampleMeetings.stopped, sampleMeetings.weekly] { try await store.setStarred(id, false) }
                    defaults.set(false, forKey: MeetingsView.showsTranscriptKey)
                    // Settings › Meeting Recording › Storage, below the fold of the page shot.
                    for retention in [MeetingAudioRetention.week, .forever] {
                        model.meetings.setAudioRetention(retention)
                        for dark in [false, true] {
                            let section = Form { MeetingStorageSection(meetings: model.meetings) }.formStyle(PlateFormStyle())
                            try await shoot("meeting-storage-\(retention.rawValue)" + (dark ? "-dark" : ""), section, size: NSSize(width: 760, height: 190), dark: dark)
                        }
                    }
                    model.meetings.setAudioRetention(.week)
                    model.meetings.refreshList()
                    // Record meetings and Sync Meetings off: the page stays for what's saved, and with nothing saved it isn't there.
                    defaults.set(false, forKey: MeetingsController.enabledKey)
                    for dark in [false, true] {
                        model.settingsSelection = .meetings
                        model.meetings.focusedMeetingID = sampleMeetings.stopped
                        try await shoot("meetings-recording-off" + (dark ? "-dark" : ""), SettingsView(model: model, speechModels: model.speechModels),
                                        size: NSSize(width: 1180, height: 860), dark: dark, settle: .milliseconds(1_200))
                        empty.settingsSelection = .meetingRecording
                        try await shoot("meetings-recording-off-none" + (dark ? "-dark" : ""), SettingsView(model: empty, speechModels: empty.speechModels),
                                        size: NSSize(width: 1040, height: 900), dark: dark)
                        // By itself too: a locked display leaves the window's sidebar blank.
                        for (name, shown) in [("", model), ("-none", empty)] {
                            let sidebar = SettingsSidebar(model: shown, section: shown.settingsSelection ?? .general).background(GoblinBrand.caseBackground)
                            try await shoot("meetings-recording-off\(name)-sidebar" + (dark ? "-dark" : ""), sidebar, size: NSSize(width: 200, height: 500), dark: dark)
                        }
                    }
                    defaults.set(true, forKey: MeetingsController.enabledKey)
                }
                // Settings › Meeting Recording › AI apps, below the fold of the page shot: what a connected app may read and
                // add, with Meetings on and off, then a failure.
                if wanted("meetings") || only == "ai-apps" {
                    let aiApps = model.meetings.aiApps
                    let usual: [AIApp: AIAppConnectionState] = [.claudeCode: .connected, .codex: .notConnected, .claudeDesktop: .notInstalled]
                    // Nobody gets synced meetings or recordings without saying so, and a yes to adding never outlives the yes to reading.
                    precondition(!aiApps.readsSyncedMeetings && !aiApps.readsRecordings && !aiApps.addsRecordings,
                                 "An app connected earlier must not get synced meetings or recordings")
                    aiApps.addsRecordings = true
                    precondition(!defaults.bool(forKey: MCPLibraryAccess.importsKey), "Adding needs reading")
                    aiApps.readsRecordings = true
                    aiApps.addsRecordings = true
                    precondition(defaults.bool(forKey: MCPLibraryAccess.recordingsKey) && defaults.bool(forKey: MCPLibraryAccess.importsKey))
                    aiApps.readsRecordings = false
                    aiApps.readsRecordings = true
                    precondition(!aiApps.addsRecordings, "Turning reading back on must not bring adding back")
                    aiApps.readsRecordings = false
                    for (name, recordOn, syncOn, readsSynced, reads, adds) in [
                        ("", true, false, false, false, false),
                        ("-recordings", true, false, false, true, false),
                        ("-adding", true, false, false, true, true),
                        ("-meetings-off", false, false, false, false, false),
                        ("-meetings-off-recordings", false, false, false, true, false),
                        ("-sync-only-off", false, true, false, false, false),
                        ("-sync-only-on", false, true, true, false, false),
                        ("-none", false, false, false, false, false),
                        ("-failed", true, false, false, true, false),
                    ] {
                        aiApps.readsSyncedMeetings = readsSynced
                        aiApps.readsRecordings = reads
                        aiApps.addsRecordings = adds
                        switch name {
                        case "-none": aiApps.usePreview([.claudeCode: .notConnected, .codex: .notConnected, .claudeDesktop: .notConnected])
                        case "-failed": aiApps.usePreview([.claudeCode: .connected, .codex: .disabled, .claudeDesktop: .connectedElsewhere("/old/GoblinApp")],
                                                          failure: .init(app: .claudeDesktop, connecting: true, message: "claude_desktop_config.json isn't valid JSON, so I left it alone."))
                        default: aiApps.usePreview(usual)
                        }
                        let height: CGFloat = (!recordOn && syncOn) ? 430 : 372
                        let section = Form {
                            AIAppsSettingsSection(model: aiApps, recordMeetings: recordOn, syncMeetings: syncOn)
                        }.formStyle(PlateFormStyle())
                            .frame(width: 760).background(GoblinBrand.caseBackground)
                        for dark in [false, true] {
                            try await shoot("settings-ai-apps" + name + (dark ? "-dark" : ""), section, size: NSSize(width: 760, height: height), dark: dark)
                        }
                    }
                    // Back to the ordinary fixture for the captures after this.
                    aiApps.readsSyncedMeetings = false
                    aiApps.readsRecordings = false
                    aiApps.usePreview(usual)
                    // The page with Meetings off, where the section still shows (without and with Sync Meetings on).
                    defaults.set(false, forKey: MeetingsController.enabledKey)
                    model.settingsSelection = .meetingRecording
                    for dark in [false, true] {
                        try await shoot("meeting-recording-off-ai-apps" + (dark ? "-dark" : ""), SettingsView(model: model, speechModels: model.speechModels),
                                        size: compactSize ?? NSSize(width: 1040, height: 900), dark: dark)
                    }
                    model.meetingsSync.preview(.syncing)
                    for dark in [false, true] {
                        try await shoot("meeting-recording-sync-only-off" + (dark ? "-dark" : ""), SettingsView(model: model, speechModels: model.speechModels),
                                        size: compactSize ?? NSSize(width: 1040, height: 960), dark: dark)
                    }
                    aiApps.readsSyncedMeetings = true
                    for dark in [false, true] {
                        try await shoot("meeting-recording-sync-only-on" + (dark ? "-dark" : ""), SettingsView(model: model, speechModels: model.speechModels),
                                        size: compactSize ?? NSSize(width: 1040, height: 960), dark: dark)
                    }
                    aiApps.readsSyncedMeetings = false
                    model.meetingsSync.preview(.off)
                    defaults.set(true, forKey: MeetingsController.enabledKey)
                }
                if wanted("meetings") || only == "meetings-empty" {
                    for dark in [false, true] {
                        empty.settingsSelection = .meetings
                        try await shoot("meetings-empty" + (dark ? "-dark" : ""), SettingsView(model: empty), size: compactSize ?? NSSize(width: 1100, height: 720),
                                        dark: dark, settle: .milliseconds(1_000))
                    }
                }
                if wanted("popover") {
                    // Recent meetings join the popover once the list has loaded.
                    model.meetings.refreshList()
                    try await Task.sleep(for: .milliseconds(600))
                    model.meetings.previewUnopened(nil)
                    let tallest = PopoverRows.header + PopoverRows.rest + PopoverRows.meetingsPlate + PopoverRows.row * 7
                    let height = NSHostingView(rootView: MenuPopover(model: model)).fittingSize.height
                    precondition(height <= tallest, "The popover is \(height) pt tall, over the \(tallest) that PopoverRows counts on")
                    try await shoot("popover", popover(model), size: NSSize(width: 420, height: 900))
                    try await shoot("popover-dark", popover(model), size: NSSize(width: 420, height: 900), dark: true)
                    // A call just finished: the ready card, with a voice still to name.
                    model.meetings.previewUnopened(sampleMeetings.weekly)
                    try await shoot("popover-meeting-ready", popover(model), size: NSSize(width: 420, height: 1040))
                    try await shoot("popover-meeting-ready-dark", popover(model), size: NSSize(width: 420, height: 1040), dark: true)
                    model.meetings.previewUnopened(nil)
                    // An import on its way, then one that didn't work, then a file held over the popover.
                    for (name, download, progress) in [
                        ("importing", RecordingWork(.running), RecordingProgress(stage: .download, fraction: 0.42)),
                        ("import-failed", RecordingWork(.failed, message: "That video is private, so I can't fetch it."), nil),
                    ] {
                        let link = RecordingSource.Link(identity: "youtube:\(name)", page: URL(string: "https://www.youtube.com/watch?v=northwind07")!)
                        var recording = Recording(title: "Sharing a folder with Northwind Sync", source: RecordingSource(name: "YouTube", link: link))
                        recording.download = download
                        if progress == nil { (recording.transcript, recording.pictures) = (RecordingWork(.cancelled), RecordingWork(.cancelled)) }
                        try await model.recordings.store.add(recording)
                        await model.recordings.reload()
                        model.recordings.usePreview(progress: progress.map { [recording.id: $0] } ?? [:])
                        for dark in [false, true] {
                            try await shoot("popover-\(name)" + (dark ? "-dark" : ""), popover(model), size: NSSize(width: 420, height: 900), dark: dark)
                        }
                        try await model.recordings.store.delete(recording.id)
                    }
                    model.recordings.usePreview(progress: [:])
                    await model.recordings.reload()
                    for dark in [false, true] {
                        try await shoot("popover-drop" + (dark ? "-dark" : ""), popover(model, dropping: true), size: NSSize(width: 420, height: 900), dark: dark)
                    }
                    model.diagnostics.report(.requiredPermissionsMissing)
                    model.diagnostics.report(.rewriteConfiguration)
                    try await shoot("popover-attention-dark", popover(model), size: NSSize(width: 420, height: 720), dark: true)
                    model.diagnostics.resolve(.permissions)
                    model.diagnostics.resolve(.rewrite)
                }
                if wanted("onboarding") {
                    let size = NSSize(width: 660, height: 516)
                    let sample = "The goblin types faster than I do."
                    let long = Array(repeating: sample, count: 12).joined(separator: " ")
                    let downloading = SpeechModelState.preparing(.init(phase: .downloading, fractionCompleted: 0.45))
                    let loading = SpeechModelState.preparing(.init(phase: .compiling, component: "Core ML"))
                    // Advance grants once. Resetting them between appearances simulates a revocation.
                    for dark in [false, true] {
                        let suffix = dark ? "-dark" : ""
                        try await shoot("onboarding-1" + suffix, OnboardingView(model: model, previewState: downloading), size: size, dark: dark)
                        try await shoot("onboarding-1-loading" + suffix, OnboardingView(model: model, previewState: loading), size: size, dark: dark)
                        try await shoot("onboarding-repair" + suffix, OnboardingView(model: model, repair: true), size: size, dark: dark)
                    }
                    empty.permissions.updateSnapshot(.init(microphone: .authorized, accessibility: false, inputMonitoring: false))
                    for dark in [false, true] {
                        let suffix = dark ? "-dark" : ""
                        try await shoot("onboarding-accessibility" + suffix, OnboardingView(model: empty, previewState: .cancelled), size: size, dark: dark)
                    }
                    empty.permissions.updateSnapshot(.init(microphone: .authorized, accessibility: true, inputMonitoring: false))
                    for dark in [false, true] {
                        let suffix = dark ? "-dark" : ""
                        try await shoot("onboarding-ready" + suffix, OnboardingView(model: empty, previewState: .ready), size: size, dark: dark)
                        for step in [OnboardingView.Step.firstTake, .hired] {
                            let view = OnboardingView(model: empty, startAt: step, take: step == .hired ? sample : nil, previewState: .ready)
                            try await shoot("onboarding-\(step.rawValue + 1)" + suffix, view, size: size, dark: dark)
                            try await shoot("onboarding-\(step.rawValue + 1)-long" + suffix,
                                            OnboardingView(model: empty, startAt: step, take: long, previewState: .ready), size: size, dark: dark)
                        }
                        for (name, state) in [("downloading", downloading), ("loading", loading)] {
                            try await shoot("onboarding-2-\(name)" + suffix, OnboardingView(model: empty, startAt: .firstTake, previewState: state), size: size, dark: dark)
                        }
                        try await shoot("onboarding-failed" + suffix, OnboardingView(model: empty, startAt: .firstTake, previewState: .failed("Offline")), size: size, dark: dark)
                    }
                }
                if wanted("meetings") {
                    try await captureMeetings(model, to: destination) { name, view, size, dark in try await shoot(name, view, size: size, dark: dark) }
                }
                if wanted("recordings") {
                    try await captureRecordings(model, empty: empty, defaults: defaults, files: directory, compactSize: compactSize) { name, view, size, dark in
                        try await shoot(name, view, size: size, dark: dark, settle: .milliseconds(1_200))
                    }
                }
                if wanted("recording-model") {
                    try await captureRecordingModel(model, compactSize: compactSize) { name, view, size, dark in
                        try await shoot(name, view, size: size, dark: dark)
                    }
                }
                if wanted("search") {
                    try await captureSearch(model, files: directory, size: compactSize ?? NSSize(width: 1180, height: 860)) { name, view, size, dark in
                        try await shoot(name, view, size: size, dark: dark, settle: .milliseconds(1_200))
                    }
                }
                if wanted("ask") {
                    try await captureAsk(model, weekly: sampleMeetings.weekly, files: directory.appendingPathComponent("ask", isDirectory: true),
                                         size: compactSize ?? NSSize(width: 1180, height: 860), defaults: defaults) { name, view, size, dark in
                        // Long enough for the page to load and then scroll to the question.
                        try await shoot(name, view, size: size, dark: dark, settle: .milliseconds(1_900))
                    }
                }
                if wanted("overlay") {
                    for (name, overlay) in overlayPhases() {
                        try await shoot("overlay-\(name)", ZStack { Wallpaper(); DictationOverlay(model: overlay) },
                                        size: DictationOverlay.panelSize, dark: name.hasSuffix("dark"))
                    }
                }
                if wanted("synced") {
                    // A Mac that records nothing and reads what another device recorded: Meetings off, Sync Meetings on,
                    // and the conversation as it arrives, without its recording. Last, as it changes the samples.
                    // First the empty page while this Mac records too: what stays here and what syncs.
                    empty.meetingsSync.preview(.syncing)
                    empty.settingsSelection = .meetings
                    for dark in [false, true] {
                        try await shoot("meetings-empty-syncing" + (dark ? "-dark" : ""), SettingsView(model: empty), size: compactSize ?? NSSize(width: 1100, height: 720),
                                        dark: dark, settle: .milliseconds(1_000))
                    }
                    defaults.set(false, forKey: MeetingsController.enabledKey)
                    let folder = model.meetings.library.store.root.appendingPathComponent(sampleMeetings.inPerson)
                    for file in [MeetingStorage.segmentsFile] + MeetingTrack.allCases.map(MeetingStorage.audioFile) {
                        try? FileManager.default.removeItem(at: folder.appendingPathComponent(file))
                    }
                    model.meetings.refreshList()
                    for (name, shown) in [("meetings-synced", model), ("meetings-synced-empty", empty)] {
                        shown.meetingsSync.preview(.syncing)
                        shown.settingsSelection = .meetings
                        for dark in [false, true] {
                            shown.meetings.focusedMeetingID = sampleMeetings.inPerson
                            try await shoot(name + (dark ? "-dark" : ""), SettingsView(model: shown, speechModels: shown.speechModels),
                                            size: NSSize(width: 1180, height: 860), dark: dark, settle: .milliseconds(1_200))
                        }
                    }
                    // People, where Remember voices turns off while Meeting Recording is hidden.
                    model.settingsSelection = .people
                    for dark in [false, true] {
                        try await shoot("people-synced" + (dark ? "-dark" : ""), SettingsView(model: model, speechModels: model.speechModels),
                                        size: NSSize(width: 1040, height: 1080), dark: dark)
                    }
                }
            } catch { captureFailed = true; print("Capture failed: \(error)") }
            await model.shutdown()
            await empty.shutdown()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
            _ = Timer.scheduledTimer(withTimeInterval: 0, repeats: false) { _ in
                MainActor.assumeIsolated { app.terminate(nil) }
            }
        }
        // Run-loop delivery lets the real delegate's MainActor shutdown finish during terminateLater.
        let timeout = Timer(timeInterval: only == nil ? 360 : 180, repeats: false) { _ in
            MainActor.assumeIsolated {
                UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
                exit(1)
            }
        }
        RunLoop.main.add(timeout, forMode: .common)
        withExtendedLifetime((lifecycle, model, empty)) { app.run() }
        capture.cancel()
        timeout.invalidate()
        if captureFailed { exit(1) }
    }

    @MainActor private static func seedHistory(_ history: HistoryModel) async throws {
        let now = Date()
        var settings = RewriteSettings(enabled: true, model: "example-model")
        settings.usesScreenContext = true
        settings.keepsScreenContext = true
        let mail = DictationContext(application: "Mail", windowTitle: "Re: Design review",
                                    fieldText: "Hi Maya, ", selection: NSRange(location: 9, length: 0), nearbyText: "Can we meet this week?")
        let screenContext = HistoryScreenContext(mail, settings: settings, delivery: .sent)
        let entries: [(String, String, String, String, Double, Double, Bool, String?)] = [
            ("Mail", "com.apple.mail", "um so can we push the design review to thursday like i want the overlay sorted before anyone sees it and uh and the menu still needs a pass on the copy",
             "Can we push the design review to Thursday? I want the overlay sorted before anyone sees it, and the menu still needs a pass on the copy.", 9, 60, true, nil),
            ("Slack", "com.tinyspeck.slackmacgap", "looks good to me ship it once notarisation passes", "Looks good to me. Ship it once notarisation passes.", 5, 600, false, nil),
            ("Xcode", "com.apple.dt.Xcode", "mirror the overlay when the caret sits in the bottom right corner", "Mirror the overlay when the caret sits in the bottom-right corner.", 6, 1500, false, nil),
            ("Messages", "com.apple.MobileSMS", "on my way grab me a flat white", "On my way. Grab me a flat white?", 3, 3600, true, nil),
            ("Terminal", "com.apple.Terminal", "fix the clipboard restore race when secure input is on", "fix the clipboard restore race when secure input is on", 4, 90_000, false,
             DiagnosticFailure.insertionTargetChanged.message),
            ("Safari", "com.apple.Safari", "best low profile mechanical keyboard", "best low profile mechanical keyboard", 2, 100_000, false, nil),
        ]
        for (name, bundle, raw, final, duration, age, starred, warning) in entries.reversed() {
            let entry = HistoryEntry(rawText: raw, finalText: final, tone: "formal", polished: raw != final,
                                     targetBundleIdentifier: bundle, targetApplicationName: name,
                                     createdAt: now.addingTimeInterval(-age), audioDuration: duration, model: "parakeet-tdt-v3",
                                     latencies: DictationTimings(captureMilliseconds: duration * 1000, asrMilliseconds: 142, rewriteMilliseconds: raw != final ? 386 : 0, insertionMilliseconds: 9),
                                     starred: starred, processingWarning: warning)
            guard await history.record(entry, screenContext: name == "Mail" ? screenContext : nil) else { throw CaptureError.seed }
        }
    }

    /// Dictations from an iPhone, whose keyboard can't name the app it types into.
    @MainActor private static func seedPhone(_ history: HistoryModel) async throws {
        guard let store = history.store else { throw CaptureError.seed }
        let phone = UUID().uuidString, now = Date()
        // A fixed name for this Mac, so the picture never shows the real computer's.
        try await store.saveDevice(id: store.deviceID, kind: HistoryDevice.mac, name: "MacBook Pro")
        try await store.saveDevice(id: phone, kind: HistoryDevice.iPhone, name: "iPhone")
        for (text, duration, age) in [("Running ten minutes late, start without me and I'll catch up on the notes.", 5.0, 900.0),
                                      ("Remind me to book the train for Friday morning.", 3, 5400),
                                      ("The overlay copy reads well on the phone too, ship it.", 0, 30_000)] {
            var entry = HistoryEntry(rawText: text, finalText: text, createdAt: now.addingTimeInterval(-age), audioDuration: duration)
            entry.device = phone
            guard await history.record(entry) else { throw CaptureError.seed }
        }
    }

    @MainActor private static func popover(_ model: AppModel, dropping: Bool = false) -> some View {
        ZStack(alignment: .top) {
            Wallpaper()
            MenuPopover(model: model)
                .overlay { if dropping { RecordingDropPrompt(corner: 22) } }
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
                .padding(.top, 24)
        }
    }

    /// The in-call surfaces from synthetic meetings: the popover module, the Sidekick, the pill and the menu-bar mark.
    @MainActor private static func captureMeetings(_ model: AppModel, to destination: URL,
                                                   shoot: @MainActor (String, AnyView, NSSize, Bool) async throws -> Void) async throws {
        let meetings = model.meetings
        let start = Date().addingTimeInterval(-(12 * 60 + 48))
        func line(_ t: Double, _ speaker: String, _ text: String) -> MeetingLine { MeetingLine(id: UUID(), speaker: speaker, start: t, text: text) }
        var call = MeetingsController.Recording(title: "Weekly sync", app: "Zoom", bundleID: "us.zoom.xos", startedAt: start)
        call.meetingID = "2026-11-16 140100 Weekly sync"
        call.microphone = MeetingMicrophone(device: AudioInputDevice(id: 0, uid: "preview-usb", name: "Lav Receiver", kind: .usb), reason: .call)
        // Cut the way the chunker cuts live speech: at short pauses, so mostly pieces of sentences.
        call.lines = [line(245, "You", "Then let's hold the next batch"),
                      line(248, "You", "until Thursday."),
                      line(370, "Them", "On pricing, I'd keep the free tier"),
                      line(373, "Them", "at three borrowed tools a month."),
                      line(412, "You", "Three feels right."),
                      line(414, "You", "We can raise it once lending is steady."),
                      line(580, "Them", "The offline mode still drops edits"),
                      line(583, "Them", "if you close the app too fast."),
                      line(615, "You", "Is that the same bug from the sync rewrite?"),
                      line(648, "Them", "Same family."),
                      line(650, "Them", "I'd rather fix it properly"),
                      line(653, "Them", "than patch it again."),
                      line(672, "You", "Yeah."),
                      line(690, "Them", "Can we write down which bugs block the launch"),
                      line(694, "Them", "and which don't?"),
                      line(750, "You", "Yes. I'll start the list"),
                      line(753, "You", "after this call.")]
        call.marks = [.init(id: UUID(), t: 372, label: "Pricing: free tier stays at three"), .init(id: UUID(), t: 760, label: "")]
        // With names live: voices I know by name, a new one as Speaker 3, and a last line whose voice isn't placed yet.
        var named = call
        named.namesLive = true
        named.lines = [line(648, "Priya Shah", "Export first. Is it still on for this sprint?"),
                       line(655, "You", "It's close. The CSV path works,"),
                       line(658, "You", "but the PDF one still drops page breaks."),
                       line(667, "Sam Okafor", "I'd ship CSV on its own and move PDF to next sprint."),
                       line(675, "Priya Shah", "Agreed."),
                       line(722, "Speaker 3", "I can pick up the page-break fix."),
                       line(725, "Speaker 3", "I'm next to Sam today, same laptop."),
                       line(740, "You", "Perfect, thanks."),
                       line(750, "Them", "Good. Then the release notes say CSV now.")]
        named.lines[named.lines.count - 1].placing = true
        named.marks = [.init(id: UUID(), t: 700, label: "Ship CSV first")]
        var muted = call
        muted.muted = true
        var silent = call
        silent.microphoneSilence = .silent
        var ending = call
        ending.releasedSince = Date().addingTimeInterval(-13)
        var room = MeetingsController.Recording(title: "Conversation", app: "In person", bundleID: nil, startedAt: start)
        room.inPerson = true
        room.meetingID = "2026-11-16 140100 Conversation"
        room.microphone = MeetingMicrophone(device: AudioInputDevice(id: 0, uid: "preview-builtin", name: "MacBook Pro Microphone", kind: .builtIn),
                                            reason: .ranking)
        room.lines = [line(402, "", "So the library said yes for the twelfth,"),
                      line(405, "", "and they'll let us in an hour early."),
                      line(409, "", "Is that the room with the projector?"),
                      line(414, "", "It is. I'll bring the adapter."),
                      line(470, "", "Then the twelfth it is."),
                      line(473, "", "Can someone put it on the calendar?")]
        let quietRoom = room
        // Sam shares: one screen kept between his lines, then two within a minute that share a row. The pictures are the
        // weekly sync's own.
        let shown = await meetings.library.store.list().first { ($0.screens ?? 0) >= 3 }
        let pictures = shown.map { MeetingScreens.load(from: $0.directory) } ?? []
        func kept(_ index: Int, at t: Double) -> [MeetingScreen] {
            guard index < pictures.count else { return [] }
            var screen = pictures[index]
            screen.spans = [.init(start: t, end: t + 20)]
            return [screen]
        }
        var sharing = named
        sharing.folder = shown?.directory
        sharing.watching = "Sam Okafor"
        sharing.lines = [line(500, "Sam Okafor", "Okay, here's the new one."),
                         line(503, "Sam Okafor", "Export lives on one page now."),
                         line(530, "Sam Okafor", "CSV is on, PDF says next sprint."),
                         line(538, "You", "Nice. Can you show the release notes?")]
        sharing.screens = kept(0, at: 520)
        sharing.marks = []
        var sharingMore = sharing
        sharingMore.lines = [line(600, "Priya Shah", "Do the docs say CSV is the only format?"),
                             line(612, "Sam Okafor", "They will. Here's the draft, and the API page."),
                             line(700, "You", "And the promo for PDF? Where does that go?")]
        sharingMore.screens = kept(0, at: 520) + kept(1, at: 640) + kept(2, at: 670)
        sharingMore.marks = call.marks
        let zoom = MeetingCandidate(app: AudioClientApp(bundleID: "us.zoom.xos", name: "Zoom", pid: nil, processes: [],
                                                        callApp: CallApp.matching(bundleID: "us.zoom.xos")),
                                    since: Date(), meetingTitle: "Weekly sync", isLikelyMeeting: true)

        let popovers: [(String, () -> Void)] = [
            ("recording", { meetings.preview(.recording(call)) }),
            ("muted", { meetings.preview(.recording(muted), sidekickVisible: false) }),
            ("mic-silent", { meetings.preview(.recording(silent)) }),
            ("ending", { meetings.preview(.recording(ending)) }),
            ("screens", { meetings.preview(.recording(sharingMore)) }),
            ("in-person", { meetings.preview(.recording(room)) }),
            ("in-person-quiet", { meetings.preview(.recording(quietRoom), quiet: true) }),
            ("processing", { meetings.preview(.processing(title: "Weekly sync", meetingID: "preview")) }),
            ("not-recording", { meetings.preview(.idle, unrecordedCall: zoom) }),
            ("system-audio-off", { meetings.preview(.idle, systemAudio: .denied) }),
        ]
        for (name, setUp) in popovers {
            setUp()
            for dark in [false, true] {
                try await shoot("popover-meeting-\(name)\(dark ? "-dark" : "")", AnyView(popover(model)), NSSize(width: 420, height: 760), dark)
            }
        }

        // The Sidekick in its own window, chrome and all: always dark, so one appearance.
        let sidekicks: [(String, () -> Void)] = [
            ("call", { meetings.preview(.recording(call)) }),
            ("names", { meetings.preview(.recording(named)) }),
            ("screens", { meetings.preview(.recording(sharing)) }),
            ("screens-grouped", { meetings.preview(.recording(sharingMore)) }),
            ("scrolled-back", { meetings.preview(.recording(call)) }),
            ("marking", { meetings.preview(.recording(call), markedAt: Date().addingTimeInterval(600)) }),
            ("muted", { meetings.preview(.recording(muted)) }),
            ("mic-silent", { meetings.preview(.recording(silent)) }),
            ("ending", { meetings.preview(.recording(ending)) }),
            ("system-audio-off", { meetings.preview(.recording(call), systemAudio: .denied) }),
            ("in-person", { meetings.preview(.recording(room)) }),
            ("in-person-quiet", { meetings.preview(.recording(quietRoom), quiet: true) }),
            ("expanded", { meetings.preview(.recording(call)) }),
            ("expanded-empty", { meetings.preview(.recording(call)) }),
            ("pill", { meetings.preview(.recording(call)) }),
            ("pill-left", { meetings.preview(.recording(call)) }),
        ]
        for (name, setUp) in sidekicks {
            setUp()
            let pill = name.hasPrefix("pill")
            let sidekick = SidekickModel(collapsed: pill, expanded: name.hasPrefix("expanded"))
            sidekick.onRight = name != "pill-left"
            for (microphone, system) in [(-30, -14), (-18, -40), (-26, -12), (-14, -30), (-22, -18)] as [(Float, Float)] {
                sidekick.levels.push(microphone: name.contains("muted") || name.contains("silent") || name.contains("ending") || name.contains("quiet") ? -100 : microphone,
                                     system: name.contains("in-person") || name.contains("ending") ? -100 : system)
            }
            if ["call", "names", "expanded", "screens", "screens-grouped"].contains(name) { sidekick.showsConsent = false }
            if name == "scrolled-back" { sidekick.previewScrolledBack = true }
            meetings.setTypedNotes(name == "expanded" ? """
                Pricing: free tier stays at three tools a month. Revisit once lending is steady.

                Offline edits still drop on a fast close. Sam wants a proper fix, not another patch.

                After the call: start the launch-blocker list.
                """ : "")
            if pill {
                for dark in [false, true] {
                    let view = ZStack { AppBackdrop(); SidekickPill(meetings: meetings, model: sidekick) }
                    try await shoot("sidekick-\(name)\(dark ? "-dark" : "")", AnyView(view), SidekickPill.windowSize, dark)
                }
                continue
            }
            let size = name.hasPrefix("expanded") ? SidekickController.expandedSize : SidekickController.compactSize
            let window = SidekickCaptureWindow(contentRect: NSRect(origin: .zero, size: size))
            // The real window is kept out of screen captures; this one has to be captured.
            window.sharingType = .readOnly
            install(SidekickView(meetings: meetings, model: sidekick), in: window, dark: true)
            window.park()
            window.orderBack(nil)
            try await Task.sleep(for: .milliseconds(700))
            window.park()
            try snapshot(window, to: destination.appendingPathComponent("design-sidekick-\(name).png"))
            window.orderOut(nil)
            print("Captured sidekick-\(name)")
        }
        meetings.setTypedNotes("")
        meetings.preview(.idle)

        // The menu-bar goblin at 4×: idle, recording a meeting, and dictating during one.
        for dark in [false, true] {
            let icons = HStack(spacing: 28) {
                ForEach(Array([(MascotState.idle, false), (.idle, true), (.recording, true), (.transcribing, true)].enumerated()), id: \.offset) { _, icon in
                    Image(nsImage: GoblinBrand.menuImage(icon.0, headset: icon.1)).resizable().interpolation(.none).frame(width: 88, height: 88)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(dark ? Color(white: 0.16) : Color(white: 0.93))
            try await shoot("menu-bar-headset\(dark ? "-dark" : "")", AnyView(icons), NSSize(width: 520, height: 140), dark)
        }
    }

    /// The choice of model for new recordings in every state, opened the way Recordings › Add opens it.
    @MainActor private static func captureRecordingModel(_ model: AppModel, compactSize: NSSize?,
                                                         shoot: (String, AnyView, NSSize, Bool) async throws -> Void) async throws {
        let size = compactSize ?? NSSize(width: 1040, height: 1080), small = NSSize(width: 970, height: 620)
        let speech = model.recordings.speechModel
        // Dictation on a model recordings can't share, and on the one they can choose too.
        let suites = [SpeechModelCatalog.whisperTurbo, SpeechModelCatalog.cohereNano].map { ("app.goblin.settings-capture.\($0.id)." + UUID().uuidString, $0.id) }
        defer { for (suite, _) in suites { UserDefaults.standard.removePersistentDomain(forName: suite) } }
        let services = suites.map { suite, id in
            let defaults = UserDefaults(suiteName: suite)!
            defaults.set(id, forKey: "speechModelID")
            return SpeechModelService(defaults: defaults)
        }
        let (whisper, nano) = (services[0], services[1])
        typealias States = [RecordingSpeechModel.Choice: RecordingSpeechModel.State]
        typealias Kept = [RecordingSpeechModel.Choice: Int64]
        @MainActor func page(_ name: String, _ states: States = [:], active: RecordingSpeechModel.Choice = .parakeet, pending: RecordingSpeechModel.Choice? = nil,
                             kept: Kept = [:], dictation: SpeechModelService? = nil, size: NSSize, dark: Bool) async throws {
            speech.usePreview(active: active, pending: pending, states: states, keptBytes: kept)
            model.settingsSelection = .recordings
            model.showsRecordingModel = true
            model.settingsSelection = .advanced
            try await shoot("recording-model-" + name + (dark ? "-dark" : ""), AnyView(SettingsView(model: model, speechModels: dictation ?? model.speechModels)), size, dark)
            precondition(!model.showsRecordingModel, "Speech Models opened without going to the choice for recordings.")
        }
        let partly: Kept = [.nano: 190_000_000, .cohere: 1_240_000_000]
        for dark in [false, true] {
            try await page("default", size: size, dark: dark)
            try await page("small-window", size: small, dark: dark)
            try await page("dictation-differs", dictation: whisper, size: size, dark: dark)
            try await page("shared-nano", [.nano: .ready], dictation: nano, size: size, dark: dark)
            try await page("small-window-shared-nano", [.nano: .ready], dictation: nano, size: small, dark: dark)
            try await page("starts-with-nano", [.nano: .ready], active: .nano, dictation: nano, size: size, dark: dark)
            try await page("downloading-nano", [.nano: .downloading(0.41)], pending: .nano, size: size, dark: dark)
            // From one downloaded model to the other: the first goes on until the second is ready.
            try await page("downloading-full", [.nano: .ready, .cohere: .downloading(0.41)], active: .nano, pending: .cohere, size: size, dark: dark)
            try await page("partly-here", kept: partly, size: size, dark: dark)
            // The longest lines under a name, where they have the least room.
            try await page("small-window-partly-here", kept: partly, size: small, dark: dark)
            try await page("checking-nano", [.nano: .preparing], pending: .nano, size: size, dark: dark)
            try await page("checking-full", [.nano: .ready, .cohere: .preparing], active: .nano, pending: .cohere, size: size, dark: dark)
            try await page("small-window-failed", [.nano: .failed("The download stopped. Check your connection and try again. What's here so far is kept."),
                                                   .cohere: .failed("It didn't work on this Mac, so recordings use the model marked Current.")],
                           kept: [.nano: 190_000_000, .cohere: speech[.cohere].downloadBytes], size: small, dark: dark)
            // The full one worked before and stopped later.
            try await page("failed-full", [.nano: .ready, .cohere: .failed("It didn't work on this Mac, so recordings use the model marked Current.")],
                           kept: [.cohere: speech[.cohere].downloadBytes], size: size, dark: dark)
            try await page("nano-in-use", [.nano: .ready, .cohere: .ready], active: .nano, size: size, dark: dark)
            try await page("full-in-use", [.nano: .ready, .cohere: .ready], active: .cohere, size: size, dark: dark)
            try await page("both-downloaded", [.nano: .ready, .cohere: .ready], size: size, dark: dark)
            let missing = RecordingSpeechModel.State.unavailable("This build of gob.lin doesn't include it.")
            try await page("unavailable", [.nano: missing, .cohere: missing], kept: [.nano: 190_000_000], size: size, dark: dark)
            for (name, choice) in [("languages-nano", RecordingSpeechModel.Choice.nano), ("languages-full", .cohere)] {
                let languages = RecordingModelSection.languages(speech, choice, parakeet: SpeechModelCatalog.parakeet).background(Color(nsColor: .windowBackgroundColor))
                try await shoot("recording-model-" + name + (dark ? "-dark" : ""), AnyView(languages), NSSize(width: 320, height: 420), dark)
            }
        }
    }

    /// Recordings in the Library, then a recording's page in every state, at the width it gets in the window, whole where
    /// it runs longer than one; and wide, with the transcript beside it.
    @MainActor private static func captureRecordings(_ model: AppModel, empty: AppModel, defaults: UserDefaults, files: URL, compactSize: NSSize?,
                                                     shoot: (String, AnyView, NSSize, Bool) async throws -> Void) async throws {
        let recordings = model.recordings
        let samples = try await SampleRecordings.write(in: recordings.store, files: files)
        await recordings.reload()
        let work = [samples.working.id: RecordingProgress(stage: .transcript, fraction: 0.42),
                    samples.writing.id: RecordingProgress(stage: .summary, fraction: 0.4, detail: "Choosing pictures")]
        let alongside = [samples.working.id: RecordingProgress(stage: .pictures, fraction: 0.07)]
        for dark in [false, true] {
            let suffix = dark ? "-dark" : "", window = compactSize ?? NSSize(width: 1180, height: 860)
            recordings.usePreview(progress: work, alongside: alongside)
            for (name, shown) in [("", samples.tutorial), ("-list-working", samples.working)] {
                model.settingsSelection = .recordings
                recordings.focusedID = shown.id
                try await shoot("recordings" + name + suffix, AnyView(SettingsView(model: model, speechModels: model.speechModels)), window, dark)
            }
            // What an AI app wants added, over the list; and gone once adding is turned off.
            for key in [MCPLibraryAccess.recordingsKey, MCPLibraryAccess.importsKey] { defaults.set(true, forKey: key) }
            recordings.importDesk.answer(.link("https://media.example.com/northwind/launch-talk.mp4?signature=sample"))
            recordings.importDesk.answer(.file("/Users/sam/Movies/Northwind/Launch talk.mp4"))
            for _ in 0..<200 where recordings.importDesk.asked.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
            precondition(recordings.importDesk.asked.count == 2, "What an AI app asks for isn't on the page.")
            precondition(NSHostingView(rootView: SettingsView(model: model, speechModels: model.speechModels)).fittingSize.height <= window.height,
                         "What an AI app asks for makes the page taller than its window, so nothing on it shows.")
            try await shoot("recordings-ai-app-asks" + suffix, AnyView(SettingsView(model: model, speechModels: model.speechModels)), window, dark)
            for key in [MCPLibraryAccess.recordingsKey, MCPLibraryAccess.importsKey] { defaults.removeObject(forKey: key) }
            recordings.importDesk.recheck()
            precondition(recordings.importDesk.asked.isEmpty, "An AI app's import still waits after adding was turned off.")
            empty.settingsSelection = .recordings
            try await shoot("recordings-empty" + suffix, AnyView(SettingsView(model: empty)), window, dark)
            let sheet = RecordingLinkSheet(recordings: recordings, request: .new, text: "https://www.youtube.com/watch?v=northwind09", canFetchPages: false)
            try await shoot("recordings-link" + suffix, AnyView(sheet.background(Color(nsColor: .windowBackgroundColor)).frame(maxHeight: .infinity, alignment: .top)),
                            NSSize(width: 460, height: 300), dark)

            func page(_ name: String, _ recording: Recording, height: CGFloat = 860, width: CGFloat = compactSize == nil ? 649 : 439,
                      prepare: (RecordingPage) async throws -> Void = { _ in }) async throws {
                let page = RecordingPage(recording, controller: recordings)
                await page.load(recording)
                try await prepare(page)
                let view = RecordingDetailView(recording: recording, controller: recordings, previewPage: page).background(GoblinBrand.plate)
                try await shoot("recordings-" + name + suffix, AnyView(view), NSSize(width: width, height: height), dark)
                page.player.close()
            }
            try await page("link-gone", samples.gone) { page in
                precondition(page.playsYouTube && page.player.youTube == nil && !page.moments.isEmpty)
            }
            let local = try await recordings.store.mediaURL(samples.tutorial.id)
            try await page("link-blocked", samples.gone) { page in
                // Exercise the player before mounting any view, so the check stays offline.
                let player = page.player, link = samples.gone.source.link!
                precondition(link.youTubeID == "northwind01")
                var wrong = link
                wrong.identity = "youtube:northwind02"
                precondition(wrong.youTubeID == nil)
                // The arrow keys move where it will start, all the way to the beginning.
                player.skip(-60)
                precondition(player.youTube == nil && player.time == 0 && player.started, "The start wasn't kept as a chosen place")
                player.skip(42)
                page.playPreview()
                precondition(player.time == 42 && player.playing && page.goesToVideo)
                page.transcriptBeside = true
                page.play(from: page.turns[1].start, lead: 0, inScript: true)
                let playback = player.youTube
                precondition(playback != nil && page.goesToVideo && page.following && player.time == 21)
                page.transcriptBeside = false
                precondition(!page.following, "The transcript would scroll YouTube away")
                page.togglePlay()
                precondition(!player.playing && player.youTube === playback)
                player.skip(5)
                precondition(!player.playing && player.time == 26)
                page.play(from: 118)
                precondition(player.playing && player.time == 118 && player.youTube === playback)
                // YouTube can still say where it was, and a second skip mustn't count from there.
                player.skip(5)
                player.updateYouTube(118.2, playing: true)
                player.skip(5)
                player.updateYouTube(123.1, playing: true)
                precondition(player.playing && player.time == 128, "A quick second skip was lost")
                player.updateYouTube(128.3, playing: true)
                precondition(player.time == 128.3)
                // Sent past the end it stops there, and says so only once.
                player.play(from: 900)
                player.updateYouTube(872, playing: false, ended: true)
                precondition(player.time == 900)
                try await Task.sleep(for: .seconds(1.3))
                precondition(!player.playing && player.time == 872 && player.youTubeEnded, "Where YouTube stopped was lost")
                // Only YouTube says when it's over. Its video can be longer or shorter than the saved length.
                player.updateYouTube(page.length, playing: false)
                page.togglePlay()
                precondition(player.playing && player.time == page.length, "Play started over before the end")
                player.updateYouTube(page.length - 1, playing: false, ended: true)
                page.togglePlay()
                precondition(player.playing && player.time == 0 && !player.youTubeEnded, "Play didn't start over at the end")
                player.updateYouTube(0.2, playing: true)
                player.updateYouTube(284.5, playing: false)
                precondition(!player.playing && player.line == page.turns[11].id && player.picture == 5)
                let store = recordings.store
                try FileManager.default.copyItem(at: local, to: store.directory(page.id).appendingPathComponent("media.mov"))
                let restored = try await store.update(page.id) { $0.source.link?.mediaFile = "media.mov" }
                await page.load(restored)
                precondition(page.original == .here && player.isLoaded && player.youTube == nil)
                precondition(player.time == 284.5 && player.started && player.picture == 5, "Fetching again lost the place")
                try await store.deleteFetchedMedia(page.id)
                await page.load(samples.gone)
                precondition(page.playsYouTube && player.youTube == nil)
                precondition(player.time == 284.5 && player.started && player.picture == 5, "Deleting the media lost the place")
                page.show(at: 118, picture: nil, source: nil)
                precondition(player.youTube == nil && !player.playing && player.time == 118 && page.reveal != nil)
                page.reveal = nil
                page.play(from: 284.5)
                player.failYouTube()
                precondition(!page.playsYouTube && player.youTube == nil && !page.moments.isEmpty)
                precondition(page.playTitle(player.time) == "Open on YouTube at 4:44")
                precondition(link.page(at: player.time).absoluteString == "https://www.youtube.com/watch?v=northwind01&t=284s")
            }
            var portrait = samples.silent
            portrait.id = UUID()
            let site = try RecordingLink("https://video.example/watch")
            portrait.source = RecordingSource(name: site.site, link: site.saved)
            try await recordings.store.add(portrait)
            try await SampleRecordings.add(SampleRecordings.phoneScreens(), to: portrait.id, in: recordings.store)
            try await page("link-portrait", portrait) { page in
                precondition(!page.playsHere && page.canPlay && !page.moments.isEmpty)
            }
            try await recordings.store.delete(portrait.id)
            try await page("tutorial", samples.tutorial, height: 4_200) { $0.player.seek(246) }
            try await page("tutorial-window", samples.tutorial)
            try await page("voices", samples.voices, height: 700)
            // Who's This? for a voice People knows from another recording, for one that has a name, while it still asks
            // whether to remember voices in recordings, and while a yes from before leaves out the ones already named.
            for (name, recording, voice, height) in [("who", samples.voices, "Speaker 1", 440.0), ("who-rename", samples.tutorial, "Maya", 380),
                                                     ("who-ask", samples.voices, "Speaker 1", 490), ("who-include", samples.voices, "Speaker 1", 520)] {
                let unanswered = ["who-ask": RecordingsController.rememberVoicesKey, "who-include": RecordingsController.coversNamedKey][name]
                if let unanswered { defaults.removeObject(forKey: unanswered) }
                defer { if let unanswered { defaults.set(true, forKey: unanswered) } }
                let page = RecordingPage(recording, controller: recordings)
                await page.load(recording)
                page.listen()
                let who = RecordingWhoIsThis(voice: voice, page: page) {}.background(Color(nsColor: .windowBackgroundColor))
                try await shoot("recordings-" + name + suffix, AnyView(who), NSSize(width: 400, height: height), dark)
                page.player.close()
            }
            // An outro's music taken for a voice: asked about, then marked, on the page and in Who's This? opened again.
            let outro = try await SampleRecordings.outro(samples.memo.source, in: recordings.store)
            @MainActor func saved(_ marked: Bool) async throws {
                for _ in 0..<200 where await recordings.store.notVoices(outro.id).isEmpty == marked { try await Task.sleep(for: .milliseconds(10)) }
                let now = await recordings.store.notVoices(outro.id)
                precondition(now == (marked ? ["Speaker 3"] : []), "Not a Voice, This Is a Voice and Undo must be saved")
            }
            for (name, voice, marked, height) in [("music", "Speaker 3", false, 440.0), ("not-voice", "Speaker 3 (not a voice)", true, 280)] {
                try await page(name, outro, height: 700) { page in
                    guard marked else { return }
                    page.markNotVoice("Speaker 3", true)
                    try? await saved(true)
                    await page.load(outro)
                }
                let page = RecordingPage(outro, controller: recordings)
                await page.load(outro)
                precondition(page.voices.map(\.needsName) == [false, false, !marked] && page.voices.last?.name == voice, "Music must stop waiting for a name once marked")
                page.listen()
                let who = RecordingWhoIsThis(voice: voice, page: page) {}.background(Color(nsColor: .windowBackgroundColor))
                try await shoot("recordings-who-" + name + suffix, AnyView(who), NSSize(width: 400, height: height), dark)
                if marked {
                    page.markNotVoice(voice, false)
                    try await saved(false)
                    page.undoChange()
                    try await saved(true)
                }
                page.player.close()
            }
            try await recordings.store.delete(outro.id)
            await recordings.reload()
            // Voices People knows well are named without a tap, one that's only close asks, and a stranger waits. Then a name
            // that's wrong: corrected, removed for good, put back by Undo, and confirmed.
            let (known, teacher) = try await SampleRecordings.recognized(samples.memo.source, in: recordings.store)
            @MainActor func opened() async -> RecordingPage {
                let page = RecordingPage(known, controller: recordings)
                await page.load(known)
                return page
            }
            @MainActor func decided(_ names: [String: String]) async throws {
                for _ in 0..<200 where await recordings.store.givenNames(known.id) != names { try await Task.sleep(for: .milliseconds(10)) }
                let now = await recordings.store.givenNames(known.id)
                precondition(now == names, "What a person decided about a name I gave must be saved, and nothing else: \(now)")
            }
            let fresh = await opened()
            precondition(Set(fresh.voices.map(\.name)) == ["Tom", "Leo", "Speaker 4", "Speaker 5"], "Clear matches must be named as it opens: \(fresh.voices.map(\.name))")
            precondition(fresh.hints.likely == ["Speaker 4": "Priya"] && fresh.reason("Tom") != nil, "Only a close match asks, and a name I gave says why")
            try await decided([:])
            try await page("recognized", known, height: 700)
            for (name, voice, height) in [("recognized", "Tom", 380.0), ("maybe", "Speaker 4", 460)] {
                let page = await opened()
                page.listen()
                let who = RecordingWhoIsThis(voice: voice, page: page) {}.background(Color(nsColor: .windowBackgroundColor))
                try await shoot("recordings-who-" + name + suffix, AnyView(who), NSSize(width: 400, height: height), dark)
                page.player.close()
            }
            fresh.rename("Tom", to: "Ana")
            try await decided(["Speaker 1": "Ana"])
            fresh.undoChange()
            try await decided([:])
            fresh.rename("Tom", to: "Tom")
            try await decided(["Speaker 1": "Tom"])
            fresh.undoChange()
            try await decided([:])
            // Two voices I both called Leo read as one, and each is still changed by itself: first with both mine, then with one confirmed.
            @MainActor func same(_ labels: [String]) -> Bool { fresh.heard("Leo").map(\.labels) == labels.map { [$0] } }
            @MainActor func eachAlone(beside kept: [String: String]) async throws {
                precondition(same(["Speaker 2", "Speaker 3"]), "Voices I gave one name must be told apart")
                let wrong = fresh.heard("Leo")[1]
                for (name, saved) in [("Ana", "Ana"), ("", "Speaker 3"), ("Leo", "Leo")] {
                    fresh.rename("Leo", wrong, to: name)
                    try await decided(kept.merging(["Speaker 3": saved]) { $1 })
                    if name != "Leo" {
                        let after = await opened()
                        precondition(after.voices.contains { $0.name == "Leo" } && after.voices.contains { $0.name == saved } && after.heard("Leo").count == 1,
                                     "Changing one Leo must leave the other")
                        after.player.close()
                    }
                    fresh.undoChange()
                    try await decided(kept)
                }
            }
            try await eachAlone(beside: [:])
            fresh.rename("Leo", fresh.heard("Leo")[0], to: "Leo")
            try await decided(["Speaker 2": "Leo"])
            await fresh.load(known)
            try await eachAlone(beside: ["Speaker 2": "Leo"])
            let shared = await opened()
            shared.listen()
            let which = RecordingWhoIsThis(voice: "Leo", page: shared) {}.background(Color(nsColor: .windowBackgroundColor))
            try await shoot("recordings-who-shared" + suffix, AnyView(which), NSSize(width: 400, height: 440), dark)
            shared.player.close()
            // A name taken back while Who's This? is open waits for it to close, and can't be confirmed meanwhile.
            let open = await opened(), tom = open.heard("Tom")[0]
            open.asking = .init(voice: "Tom", labels: tom.labels)
            try await recordings.store.nameSpeakers(known.id, ["Speaker 1": "Speaker 1"])
            await open.load(known)
            precondition(open.heard("Tom").map(\.labels) == [tom.labels] && !open.isGuess("Tom", tom.labels), "Who's This? must keep the voice it opened for")
            open.rename("Tom", tom, to: "Tom")
            try await decided(["Speaker 1": "Speaker 1", "Speaker 2": "Leo"])
            open.asking = nil
            await open.load(known)
            precondition(open.heard("Tom").isEmpty && open.voices.contains { $0.name == "Speaker 1" }, "What waited must show once it closes")
            open.player.close()
            try await recordings.store.nameSpeakers(known.id, ["Speaker 1": ""])
            try await decided(["Speaker 2": "Leo"])
            // Names a person gave both are one again, as before.
            fresh.rename("Leo", fresh.heard("Leo")[1], to: "Leo")
            try await decided(["Speaker 2": "Leo", "Speaker 3": "Leo"])
            await fresh.load(known)
            precondition(fresh.heard("Leo").map(\.labels) == [["Speaker 2", "Speaker 3"]], "Voices a person gave one name are changed together")
            recordings.nameSpeakers(known.id, ["Speaker 2": "", "Speaker 3": ""])
            try await decided([:])
            try await page("recognized-removed", known, height: 700) { page in
                page.rename("Tom", to: "")
                try? await decided(["Speaker 1": "Speaker 1"])
                await page.load(known)
            }
            let reopened = await opened()
            precondition(reopened.voices.contains { $0.name == "Speaker 1" && $0.needsName } && reopened.hints.likely["Speaker 1"] == nil, "A removed name must stay off")
            reopened.markNotVoice("Speaker 1", true)
            for _ in 0..<200 where await recordings.store.notVoices(known.id).isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            let marked = await recordings.store.notVoices(known.id)
            precondition(marked == ["Speaker 1"], "A voice whose name was removed can still be marked as not one")
            for page in [fresh, reopened] { page.player.close() }
            for recording in [known, teacher] { try await recordings.store.delete(recording.id) }
            await recordings.reload()
            try await page("tutorial-wide", samples.tutorial, width: 1_000) { $0.player.seek(246) }
            try await page("find", samples.tutorial, width: 1_000) {
                $0.query = "unavailable"
                $0.step(1)
                precondition($0.matches.count == 3 && $0.player.picture == 5, "Find must land on what was only on screen")
            }
            let editor = RecordingCategoriesEditor(recording: samples.tutorial, controller: recordings)
            try await shoot("recordings-categories" + suffix, AnyView(editor.background(Color(nsColor: .windowBackgroundColor)).frame(maxHeight: .infinity, alignment: .top)),
                            NSSize(width: 320, height: 480), dark)
            try await page("out-of-date", samples.stale, height: 1_900)
            var paused = samples.stale
            paused.summary = RecordingWork(.failed, message: MeetingNotesError.codexAddsInstructions.localizedDescription)
            try await page("paused", paused, height: 2_150)
            try await page("silent", samples.silent, height: 1_900)
            try await page("short", samples.short, height: 1_500)
            try await page("memo", samples.memo, height: 1_100)
            try await page("working", samples.working)
            recordings.usePreview(progress: work, yielding: true)
            try await page("yielding", samples.working)
            recordings.usePreview(progress: work, alongside: alongside)
            var stopped = samples.working
            (stopped.transcript, stopped.pictures) = (RecordingWork(.cancelled), RecordingWork(.cancelled))
            recordings.usePreview(progress: [:])
            try await page("stopped", stopped)
            recordings.usePreview(progress: work, alongside: alongside)
            try await page("waiting", samples.waiting, height: 420)
            try await page("missing", samples.missing, height: 1_100)
            try await page("failed", samples.failed, height: 420)
            try await page("writing", samples.writing, height: 1_100)
            recordings.notes.usePreview(tools: [.codex: .notInstalled, .claudeCode: .notInstalled], models: [:])
            try await page("no-notes-model", samples.memo, height: 560)
            recordings.notes.usePreview(tools: SampleMeetings.notesTools, models: SampleMeetings.notesModels)
        }
    }

    /// Search: nothing asked yet, words found in both kinds, what a picture looks like, found by meaning, and nothing found
    /// with and without a notes model. The model's answers are written here and nothing is sent.
    @MainActor private static func captureSearch(_ model: AppModel, files: URL, size: NSSize,
                                                 shoot: (String, AnyView, NSSize, Bool) async throws -> Void) async throws {
        let recordings = model.recordings, search = model.librarySearch
        let notes: MeetingNotesModel = model.meetings.notes
        if recordings.recordings.isEmpty { _ = try await SampleRecordings.write(in: recordings.store, files: files) }
        try await SampleRecordings.writeCar(in: recordings.store)
        await recordings.reload()
        model.meetings.refreshList()
        try await Task.sleep(for: .milliseconds(600))
        model.settingsSelection = .search
        for dark in [false, true] {
            func page(_ name: String) async throws {
                try await shoot("search" + name + (dark ? "-dark" : ""), AnyView(SettingsView(model: model, speechModels: model.speechModels)), size, dark)
            }
            await search.usePreview("", meetings: true)
            try await page("-empty")
            await search.usePreview("thursday", meetings: true)
            precondition(Set(search.results.map { if case .meeting = $0.id { "meeting" } else { "recording" } }).count == 2, "Search must find both kinds")
            // As it is on coming back from a moment.
            search.selection = search.results.first.map { .init(item: $0.id, place: 0) }
            try await page("")
            await search.usePreview("technology", meetings: true)
            precondition(search.results.contains { $0.matched == ["Technology"] }, "Search must find a recording by its category")
            try await page("-category")
            await search.usePreview("red car", meetings: true)
            precondition(search.results.map { $0.places.map(\.unchecked) } == [[["red"]]], "Nobody checked what colour the car is")
            try await page("-picture")
            await search.usePreview("disabled visitors", meetings: true) { library in
                let found = try? await LibraryMeaning.find("disabled visitors", in: library, settings: NotesSettings(tool: .codex, model: "gpt-6.2-sol")) { request in
                    Data((request.input.contains("<excerpts>") ? #"{"matches":[1,2,3,4]}"# : #"{"wordings":["someone in a wheelchair","handrail stops short"]}"#).utf8)
                }
                return .found(found ?? [], by: "GPT-6.2-Sol")
            }
            if case .found(let found, _) = search.meaning { precondition(!found.isEmpty && search.results.isEmpty, "Only the meaning is in there, not the words") }
            try await page("-meaning")
            await search.usePreview("zeppelin", meetings: true)
            try await page("-nothing")
            notes.usePreview(tools: [.codex: .notInstalled, .claudeCode: .notInstalled], models: [:])
            try await page("-no-notes-model")
            notes.usePreview(tools: SampleMeetings.notesTools, models: SampleMeetings.notesModels)
        }
        await search.usePreview("", meetings: true)
    }

    /// Ask on a meeting and on a recording, in the window as it's used: before the first question, answered, what an answer
    /// would change, changed, written again since, and back from a citation with a draft still in the field; then what stops it.
    @MainActor private static func captureAsk(_ model: AppModel, weekly: String, files: URL, size: NSSize, defaults: UserDefaults,
                                              shoot: (String, AnyView, NSSize, Bool) async throws -> Void) async throws {
        guard let notes = model.meetings.notes else { return }
        let meetings = model.meetings.library.store, recordings = model.recordings
        let settings = NotesSettings(tool: .codex, model: "gpt-6.2-sol", effort: "medium")
        model.meetings.refreshList()
        // Written already when the Recordings shots came first.
        var tutorial = await recordings.store.list().first { $0.title == "Sharing a folder with Northwind Sync" && $0.source.link == nil }
        if tutorial == nil {
            try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
            tutorial = try await SampleRecordings.write(in: recordings.store, files: files).tutorial
            await recordings.reload()
        }
        let recording = tutorial!.id

        /// Asks through the real code with a made-up model, so every time shown is one it looked up.
        func answers(_ evidence: AskEvidence, _ questions: [(String, [SampleAsk.Point])]) async throws -> [SourceAnswer] {
            var answers: [SourceAnswer] = []
            for (question, points) in questions {
                answers.append(try await SourceAsk.answer(question, from: evidence, after: answers, settings: settings, runner: SampleAsk.answering(points)))
            }
            return answers
        }
        // As the page has it: listing the meetings follows links in the path, and a conversation is found by its path.
        let folder = await meetings.list().first { $0.id == weekly }!.directory, evidence = try await meetings.askEvidence(weekly)
        let asked = try await answers(evidence, SampleAsk.meeting)
        let source = AskSource(kind: .meeting, directory: folder, notes: notes, summary: try await meetings.notes(weekly), names: evidence.names,
                               evidence: { evidence }, edit: { try await meetings.editNotes(weekly, $0, of: $1) })
        let rewrite = try await SourceAsk.rewrite(source.summary!, with: asked[0], from: evidence, settings: settings, runner: SampleAsk.rewriting)
        precondition(rewrite.changes.count == 2, "The sample rewrite must reword a line and add one")
        let video = recordings.store.directory(recording), videoEvidence = try await recordings.store.askEvidence(recording)
        let videoAsked = try await answers(videoEvidence, SampleAsk.recording), several = try await answers(videoEvidence, [SampleAsk.several])[0]

        /// The page with these questions already asked. `before` is how it was left, and `then` is what the person does once
        /// it's showing. `then` has no default, or a closure after the call would be taken for `before`.
        func window(_ name: String, _ page: SettingsSection, _ folder: URL, _ answers: [SourceAnswer], transcript: Bool = false, dark: Bool,
                    before: @MainActor (AskThread) -> Void = { _ in }, then: @escaping @MainActor (AskThread) -> Void) async throws {
            notes.ask.forget(folder)
            try SourceChat.write(answers, to: folder)
            defaults.set(transcript, forKey: MeetingsView.showsTranscriptKey)
            model.settingsSelection = page
            if page == .meetings { model.meetings.focusedMeetingID = weekly } else { recordings.focusedID = recording }
            let thread = notes.ask.thread(folder)
            before(thread)
            let doing = Task { try await Task.sleep(for: .milliseconds(900)); then(thread) }
            try await shoot(name + (dark ? "-dark" : ""), AnyView(SettingsView(model: model, speechModels: model.speechModels)), size, dark)
            try await doing.value
        }
        for dark in [false, true] {
            try await window("ask-meeting-first", .meetings, folder, [], dark: dark) { $0.open() }
            try await window("ask-meeting", .meetings, folder, asked, dark: dark) { $0.open() }
            try await window("ask-meeting-closed", .meetings, folder, asked, dark: dark) { $0.open(); $0.close() }
            try await window("ask-meeting-back", .meetings, folder, asked, transcript: true, dark: dark) { thread in
                thread.draft = "Could support get the wording before"
                thread.open()
            }
            // Away from the answers, at the top of the page: the draft stays, next to the way back.
            try await window("ask-meeting-citation", .meetings, folder, Array(asked.prefix(1)), dark: dark, before: { thread in
                thread.draft = "Could support get the wording before"
                thread.open()
            }) { _ in }
            // The transcript over the page: the field waits under it, and the way back is at its foot.
            try await window("ask-meeting-transcript", .meetings, folder, asked, transcript: true, dark: dark, before: { thread in
                thread.draft = "Could support get the wording before"
                thread.open()
            }) { _ in }
            try await window("ask-meeting-rewrite", .meetings, folder, Array(asked.prefix(1)), dark: dark) { thread in
                thread.open()
                thread.preview = .init(answer: asked[0].id, version: source.summary!.writtenAt, edit: rewrite)
            }
            try await window("ask-meeting-changed", .meetings, folder, Array(asked.prefix(1)), dark: dark) { thread in
                thread.open()
                thread.preview = .init(answer: asked[0].id, version: source.summary!.writtenAt, edit: rewrite)
                thread.apply(source)
                Task { try? await Task.sleep(for: .milliseconds(300)); NotificationCenter.default.post(name: .meetingsEdited, object: nil) }
            }
            let changed = SourceChat.read(folder).first?.applied.last
            precondition(changed?.changes.count == 2, "Applying must change the notes")
            var edited = source
            edited.summary = try await meetings.notes(weekly)
            let applied = SourceChat.read(folder)
            try await window("ask-meeting-shown", .meetings, folder, applied, dark: dark) { [edited] thread in
                thread.draft = "Could support get the wording before"
                thread.open()
                thread.show(applied[0], edited)
            }
            // A meeting's page says this after a real write only, so the line is shown by itself, at the page's width.
            let line = MeetingChangeLine(message: "Rewrote the notes: “Only the action items”.", warning: notes.ask.thread(folder).left(in: try await meetings.notes(weekly)!),
                                         action: "Save as Template…", onAction: {}, onUndo: {})
            try await shoot("ask-meeting-rewritten" + (dark ? "-dark" : ""), AnyView(line.padding(24).frame(maxHeight: .infinity).background(GoblinBrand.plate)),
                            NSSize(width: 649, height: 130), dark)
            // Out again, or the next shots would start with it.
            _ = try await meetings.editNotes(weekly, changed!.reversed)

            try await window("ask-recording", .recordings, video, videoAsked, dark: dark) { $0.open() }
            let summary = await recordings.store.summary(recording)!
            try await window("ask-recording-add", .recordings, video, Array(videoAsked.prefix(1)), dark: dark) { thread in
                thread.open()
                thread.preview = .init(answer: videoAsked[0].id, version: summary.writtenAt, edit: .adding(videoAsked[0], to: summary, names: videoEvidence.names, sameVoices: true))
            }
            // Five points from one question, as plain text with a question in each, under a summary that already has eight key
            // points: what an answer adds then lands far from where it's asked, between those and the first chapter.
            try await recordings.store.editSummary(recording) { $0.keyPoints += SampleAsk.keyPoints.map { .init(text: $0.text, at: $0.at) } }
            let long = await recordings.store.summary(recording)!
            precondition(long.keyPoints.count == 8 && several.points.map(\.times.count) == [2, 3, 1, 2, 3], "The sample must have eight key points and one to three times a point")
            var page = AskSource(kind: .recording, directory: video, notes: notes, summary: long, names: videoEvidence.names,
                                 evidence: { videoEvidence }, edit: { try await recordings.editSummary(recording, $0, of: $1) })
            try await window("ask-recording-points", .recordings, video, [videoAsked[1], several], dark: dark) { $0.open() }
            try await window("ask-recording-points-add", .recordings, video, [videoAsked[1], several], dark: dark) { [page] in $0.open(); $0.close(); $0.add(several, page) }
            // Added before, and opened again later with another question asked since: where the lines went, and back to that answer.
            var kept = several
            kept.applied = [try await recordings.store.editSummary(recording, .adding(several, to: long, names: videoEvidence.names, sameVoices: true))]
            page.summary = await recordings.store.summary(recording)
            try await window("ask-recording-points-added", .recordings, video, [videoAsked[1], kept], dark: dark) { $0.open(); $0.close() }
            try await window("ask-recording-points-shown", .recordings, video, [kept, videoAsked[1]], dark: dark) { [page, kept] in $0.show(kept, page) }
            precondition(notes.ask.thread(video).shown.map(\.text) == kept.applied[0].changes.map { $0.after!.text } && notes.ask.thread(video).isAway,
                         "Show must light the five lines and leave a way back")
            try await window("ask-recording-points-back", .recordings, video, [kept, videoAsked[1]], dark: dark) { [page, kept] thread in
                thread.show(kept, page)
                Task { try? await Task.sleep(for: .milliseconds(400)); thread.back() }
            }
            precondition(!notes.ask.thread(video).isAway && notes.ask.thread(video).origin == nil, "Back must lead to the answer it left from")
            try await recordings.store.editSummary(recording) { $0 = summary }

            // Written again over what an answer put in: the page sees the new version arrive, and offers the one it replaced.
            var added = videoAsked[0], again = summary
            let made = try await recordings.store.editSummary(recording, .adding(added, to: summary, names: videoEvidence.names, sameVoices: true))
            added.applied = [made]
            (again.written.ask, again.written.createdAt) = ("Make it shorter", Date())
            try await window("ask-recording-rewritten", .recordings, video, [added], dark: dark) { [again] _ in
                Task {
                    try? await recordings.store.save(again, for: recording)
                    // Changes nothing, and has the page read the store again.
                    _ = try? await recordings.editSummary(recording, SummaryEdit(changes: []))
                }
            }
            let replaced = await recordings.store.earlierSummaries(recording).first { made.isIn($0.summary) }
            precondition(replaced != nil, "The version a rewrite replaced must keep what an answer put in")
            try await recordings.store.restoreSummary(replaced!.id, for: recording)
            _ = try await recordings.store.editSummary(recording, made.reversed)

            let next = "What happens to a folder while it's grey?"
            try await window("ask-recording-working", .recordings, video, Array(videoAsked.prefix(1)), dark: dark) { thread in
                thread.work = .asking(next)
                thread.open()
            }
            try await window("ask-recording-failed", .recordings, video, Array(videoAsked.prefix(1)), dark: dark) { thread in
                thread.failure = .init(work: .asking(next), message: AskThread.message(MeetingNotesError.failed(.codex, "You've hit your usage limit.")))
                thread.open()
            }
            notes.usePreview(tools: [.codex: .notInstalled, .claudeCode: .notInstalled], models: [:])
            try await window("ask-recording-no-model", .recordings, video, [], dark: dark) { $0.open() }
            notes.usePreview(tools: SampleMeetings.notesTools, models: SampleMeetings.notesModels)
        }
        for folder in [folder, video] {
            notes.ask.forget(folder)
            try SourceChat.write([], to: folder)
        }
    }

    /// A Hoard some weeks in: most of it found before the Hoard, the rest found lately, two of them still new.
    @MainActor private static func seedHoard(_ defaults: UserDefaults) throws {
        var ledger = HoardLedger()
        let now = Date()
        let before = ["words-100", "words-1000", "words-5000", "words-10000", "dictations-1", "dictations-10", "dictations-50",
                      "dictations-100", "dictations-250", "talk-10", "talk-30", "talk-60", "saved-1", "streak-3", "streak-7",
                      "bigDay-1000", "apps-3", "apps-5", "phone-100", "dictionary-1", "dictionary-10", "people-1", "people-5", "marks-1",
                      "meetings-1", "meetings-5", "meetingTime-1", "meetingTime-5", "secret-night", "secret-early", "secret-weekend",
                      "secret-newyear", "secret-halloween", "secret-pocket"]
        ledger.record(Set(before), now: now.addingTimeInterval(-40 * 86_400))
        var found = Set(before)
        for (id, daysAgo) in [("words-25000", 20.0), ("dictations-500", 14), ("talk-180", 12), ("saved-4", 9), ("meetings-10", 6),
                              ("streak-14", 5), ("bigDay-2500", 3), ("words-50000", 2), ("secret-cackle", 1), ("words-100000", 0.2)] {
            found.insert(id)
            ledger.record(found, now: now.addingTimeInterval(-daysAgo * 86_400))
        }
        for index in 0..<48 {
            ledger.recordings.add(key: "preview-recording-\(index)", usable: true, link: index.isMultiple(of: 2),
                                  format: "podcast", silentText: index == 0, keptPicture: index == 1)
        }
        ledger.recordings.started = true
        for (id, daysAgo) in [("recordings-1", 35.0), ("recordings-5", 28), ("recordings-10", 20),
                              ("secret-tapewire", 18), ("secret-silentfilm", 14), ("recordings-25", 2),
                              ("secret-freezeframe", 0), ("secret-ispy", 0)] {
            found.insert(id)
            ledger.record(found, now: now.addingTimeInterval(-daysAgo * 86_400))
        }
        precondition(ledger.recordings.count == 48 && ledger.found["recordings-50"] == nil)
        ledger.unseen = ["secret-freezeframe", "words-100000"]
        ledger.pending = []
        checkHoardOrdering(ledger)
        defaults.set(try JSONEncoder().encode(ledger), forKey: HoardModel.ledgerKey)
    }

    @MainActor private static func checkHoardOrdering(_ ledger: HoardLedger) {
        let ordered = HoardView.orderedFinds(in: ledger)
        let expected = ["secret-ispy", "secret-freezeframe", "words-100000"]
        precondition(Array(ordered.prefix(3).map(\.id)) == expected, "Seeded finds stay first with catalogue order for ties")
        precondition(HoardView.recentFinds(in: ledger).map(\.id) == expected, "Refresh preserves the three recent finds")
        precondition(["secret-night", "secret-early", "secret-weekend", "secret-newyear", "secret-halloween"].allSatisfy { ledger.found[$0]?.before == true }, "Time-based finds stay historical")
        precondition(HoardView.recentFinds(in: ledger).allSatisfy { ledger.found[$0.id]?.before == false })
        let days = HoardView.findDays(ordered, ledger: ledger)
        precondition(days.last! == nil && days.filter { $0 == nil }.count == 1, "Historical finds form the final group")
        precondition(HoardView.findDay(Hoard.treasure("words-100")!, ledger: ledger) == nil)
        precondition(ledger.unseen == ["secret-freezeframe", "words-100000"], "Refresh preserves the two seeded NEW finds")
    }

    @MainActor private static func overlayPhases() -> [(String, OverlayModel)] {
        func make(_ phase: OverlayPhase, committed: String = "", tentative: String = "", level: Double = 0.6,
                  configure: (OverlayModel) -> Void = { _ in }) -> OverlayModel {
            let model = OverlayModel()
            model.presented = true
            model.phase = .arming
            if phase != .arming { model.phase = .listening }
            model.committedText = committed
            model.tentativeText = tentative
            for value in [0.2, 0.5, 0.8, 0.45, level] { model.audioLevel = value }
            model.phase = phase
            model.audioSeconds = 7
            configure(model)
            return model
        }
        let words = "Cut the export redesign instead. Keep the onboarding, it's what people"
        let choices = ([CleanupProfile.everywhere()] + CleanupProfile.starters).map { ProfileQuestion.Choice(id: $0.id, name: $0.name) }
        let long = "so the build goes out tonight. Keep the onboarding, it's what people see first, and we'll move export to next week, because the copy pass on the menu still needs a day"
        return [
            ("arming", make(.arming)),
            ("command-hands-free", make(.listening) {
                $0.commandMode = true
                $0.commandSelectionWords = 42
                $0.commandDestination = .save
                $0.handsFree = true
                $0.commandKey = HotkeyShortcut(keyCode: 33, modifiers: CGEventFlags.maskAlternate.rawValue, keyLabel: "[")
            }),
            ("command-saved", make(.commandSaved(UUID()))),
            ("command-unconfirmed", make(.error(OverlayNotice(.insertionNotAcknowledged)))),
            ("command-copy", make(.commandUnsaved(UUID()))),
            ("command-prompt", make(.listening) {
                $0.commandMode = true
                $0.commandSelectionWords = 42
                $0.commandDestination = .replaceSelection
            }),
            ("command-listening", make(.listening, committed: "Rewrite this as", tentative: " a short invitation") {
                $0.commandMode = true
                $0.commandSelectionWords = 42
                $0.commandDestination = .insert("Notes")
            }),
            ("command-no-history", make(.listening) {
                $0.commandMode = true
                $0.commandSelectionWords = 1
                $0.commandDestination = .copy
            }),
            ("command-applying", make(.polishing, committed: "Insert a poem between every word.") { $0.commandMode = true; $0.cleanupLabel = "Cerebras" }),
            ("command-replaced", make(.inserted(OverlayResult(application: "Notes", words: 28, seconds: 0.9))) { $0.commandMode = true; $0.commandSent = true }),
            ("listening", make(.listening, committed: words, tentative: " see first")),
            ("listening-long", make(.listening, committed: long, tentative: " or two")),
            ("listening-confirm-discard", make(.listening, committed: long, tentative: " or two") {
                $0.handsFree = true
                $0.listeningStarted = Date().addingTimeInterval(-45)
                $0.discardDeadline = .now + .seconds(3)
            }),
            ("listening-dark", make(.listening, committed: words, tentative: " see first")),
            ("handsfree", make(.listening, committed: "Second point: the overlay copy needs one more pass", tentative: " before anyone sees it") { $0.handsFree = true }),
            ("handsfree-keyed", make(.listening, committed: "Second point: the overlay copy needs one more pass") { $0.handsFree = true; $0.talkKey = .optionSpace }),
            ("transcribing", make(.transcribing, committed: words + " see first.")),
            ("polishing", make(.polishing, committed: "so um cut the export redesign instead keep the onboarding it's what people see first") { $0.cleanupLabel = "Light · Cerebras" }),
            ("inserted", make(.inserted(OverlayResult(application: "Team chat", words: 23, seconds: 0.59)))),
            ("term-suggestion", make(.termSuggestion(TermSuggestion(spelling: "panacea", aliases: ["anasia"], projects: ["gob.lin"],
                                                                     reason: .correction(heard: "anasia"))))),
            ("term-suggestion-repeated", make(.termSuggestion(TermSuggestion(spelling: "Sol", aliases: ["soul", "sole"],
                                                                     reason: .correction(heard: "soul"), context: ["GPT", "6.1"], timesFixed: 5)))),
            ("term-added", make(.termAdded(TermSuggestion(spelling: "panacea", projects: ["gob.lin"], reason: .correction(heard: "anasia"))))),
            ("error-cleanup", make(.error(OverlayNotice(.rewriteTimeout)))),
            ("error-microphone", make(.error(OverlayNotice(.microphoneUnavailable)))),
            ("listening-new-microphone", make(.listening, committed: words, tentative: " see first") { $0.microphoneLine = "Using Lav Receiver" }),
            ("new-microphone", make(.newMicrophone(name: "Lav Receiver", uid: "preview-lav"))),
            ("error-secure", make(.error(OverlayNotice(.secureInputEnabled)))),
            ("mirrored", make(.listening, committed: "Sounds good, send it", tentative: " over") { $0.mirrored = true }),
            ("top", make(.listening, committed: "Top-right, under the menu bar") { $0.edge = .top }),
        ] + [false, true].flatMap { dark -> [(String, OverlayModel)] in
            let suffix = dark ? "-dark" : ""
            return [
                ("meeting-offer\(suffix)", make(.meetingOffer(MeetingOffer(app: "Zoom", bundleID: "us.zoom.xos", title: "Weekly sync")))),
                ("meeting-offer-system-audio-off\(suffix)", make(.meetingOffer(MeetingOffer(app: "Zoom", bundleID: "us.zoom.xos", title: "Weekly sync",
                                                                                          systemAudioOff: true)))),
                ("meeting-recording\(suffix)", make(.meetingRecording(title: "Weekly sync"))),
                ("meeting-ready\(suffix)", make(.meetingReady(MeetingReady(meetingID: "preview", title: "Weekly sync", detail: "42 min · 1 voice to name")))),
                ("meeting-slept\(suffix)", make(.meetingInterrupted(MeetingInterrupted(
                    sentence: "Recording stopped because the Mac went to sleep, so I kept the first 31 minutes.",
                    detail: "slept at 10:31", canRecordRest: true)))),
                ("meeting-quiet\(suffix)", make(.meetingQuiet(minutes: 10))),
                ("inserted-profile\(suffix)", make(.inserted(OverlayResult(application: "Ghostty", words: 23, seconds: 0.59, profile: "Code")))),
                ("polishing-profile\(suffix)", make(.polishing, committed: "run slash review triage on PR hash nine seven five") { $0.cleanupLabel = "Code · Light · Cerebras" }),
                ("profile-guess\(suffix)", make(.profileQuestion(ProfileQuestion(bundleIdentifier: "com.linear", application: "Linear",
                    guess: .init(id: "code", name: "Code"), choices: choices)))),
                ("profile-choose\(suffix)", make(.profileQuestion(ProfileQuestion(bundleIdentifier: "com.figma.Desktop", application: "Figma",
                    guess: nil, choices: choices)))),
                ("treasure\(suffix)", make(.treasure(Hoard.treasure("words-100000")!))),
                ("treasure-secret\(suffix)", make(.treasure(Hoard.treasure("secret-cackle")!))),
            ]
        }
    }

    @MainActor private static func invalidateTree(_ view: NSView) {
        view.needsLayout = true
        view.needsDisplay = true
        for child in view.subviews { invalidateTree(child) }
    }

    @MainActor private static func install(_ view: some View, in window: NSWindow, dark: Bool) {
        if CommandLine.arguments.contains("--high-contrast") {
            window.appearance = NSAppearance(named: dark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua)
        } else { window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua) }
        if CommandLine.arguments.contains("--reduce-motion") {
            window.contentView = NSHostingView(rootView: view.environment(\._accessibilityReduceMotion, true).allowsHitTesting(false))
        } else {
            window.contentView = NSHostingView(rootView: view.allowsHitTesting(false))
        }
    }

    @MainActor private static func snapshot(_ window: NSWindow, to file: URL) throws {
        if let view = window.contentView {
            invalidateTree(view)
            view.layoutSubtreeIfNeeded()
            view.display()
            window.displayIfNeeded()
        }
        let screenshot = Process()
        screenshot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        screenshot.arguments = ["-x", "-o", "-l", String(window.windowNumber), file.path]
        try screenshot.run()
        screenshot.waitUntilExit()
        guard screenshot.terminationStatus != 0 else { return }
        // A locked or sleeping display can't be captured; render the view alone instead.
        // Window materials and chrome are missing from these.
        print("No window capture for \(file.lastPathComponent): drawn without materials or window chrome")
        guard let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw CaptureError.screenshot }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw CaptureError.screenshot }
        try png.write(to: file)
    }

    enum CaptureError: Error { case screenshot, seed }
}

/// Keeps the size it's given, so a whole page can be shot taller than the screen.
/// A window nobody sees and that never takes focus, so captures can run while the Mac is in use.
private final class CaptureWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    // Drawn as the focused window, while the app in use keeps the real focus.
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
}

/// The Sidekick's own window, parked like the others. It draws as it usually sits: not key, so the traffic lights rest.
private final class SidekickCaptureWindow: SidekickWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

private extension NSWindow {
    /// The system only draws a window that touches a display, so one point of a corner does. Corners are rounded,
    /// so that point is clear.
    func park() {
        hasShadow = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        // The sharpest display, and above it: a toolbar grows the window upward.
        for screen in NSScreen.screens.sorted(by: { $0.backingScaleFactor > $1.backingScaleFactor }) {
            for x in [screen.frame.minX + 1 - frame.width, screen.frame.maxX - 1] {
                let spot = NSRect(origin: NSPoint(x: x, y: screen.frame.maxY - 1), size: frame.size)
                if NSScreen.screens.allSatisfy({ $0 == screen || !$0.frame.intersects(spot) }) { return setFrameOrigin(spot.origin) }
            }
        }
        // ponytail: displays above both top corners of every display leave no spot; the capture is then drawn without chrome.
        setFrameOrigin(NSPoint(x: -20_000, y: 0))
    }
}

/// A plain app window behind the Sidekick: light or dark, so the dark glass is seen over both.
private struct AppBackdrop: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack(alignment: .topLeading) {
            Wallpaper()
            RoundedRectangle(cornerRadius: 12).fill(scheme == .dark ? Color(white: 0.16) : Color(white: 0.97))
                .padding(.leading, 0).padding(.vertical, 8).padding(.trailing, 80)
        }
    }
}

/// A desktop-ish backdrop so translucent surfaces have something to sit on.
private struct Wallpaper: View {
    var body: some View {
        LinearGradient(colors: [Color(red: 0.5, green: 0.6, blue: 0.56), Color(red: 0.3, green: 0.42, blue: 0.38)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay(RadialGradient(colors: [Color(red: 0.78, green: 0.7, blue: 0.56).opacity(0.7), .clear],
                                    center: .topTrailing, startRadius: 0, endRadius: 420))
    }
}

/// Fictional meetings on disk, written the way a recording and its processing leave them, so the Meetings page,
/// its timeline and "Who's this?" render without a microphone or the speech models.
private enum SampleMeetings {
    struct IDs { var weekly: String; var inPerson: String; var stopped: String; var design: String }

    typealias Line = (speaker: String, minute: Double, text: String)

    static func write(in root: URL) throws -> IDs {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let now = Date()
        let weekly = try meeting(in: root, title: "Weekly sync", source: "Zoom", start: now.addingTimeInterval(-65 * 60), minutes: 42,
                                 participants: MeetingParticipants(all: ["Will", "Priya Shah", "Sam Okafor"], me: "Will"),
                                 names: ["Speaker 1": "Priya Shah", "Speaker 2": "Sam Okafor"],
                                 marks: [MeetingMark(t: 4 * 60 + 26, label: "Ship CSV first"), MeetingMark(t: 12 * 60 + 6),
                                         MeetingMark(t: 38 * 60 + 30, label: "Launch copy owner")],
                                 lines: [
            ("Speaker 1", 0.2, "Okay, I think everyone's here. Three things today: the export, the API timeline and the launch copy."),
            ("You", 0.5, "Quick heads-up, I'm recording this so I can write up notes. Shout if that's a problem."),
            ("Speaker 2", 0.62, "All good."),
            ("Speaker 1", 4.03, "Export first. Is it still on for this sprint?"),
            ("You", 4.15, "It's close. The CSV path works, but the PDF one still drops page breaks."),
            ("Speaker 2", 4.4, "I'd ship CSV on its own, Pria, and move PDF to next sprint."),
            ("Speaker 3", 4.52, "I can pick up the page-break fix. I'm next to Sam today, same laptop."),
            ("Speaker 1", 7.3, "Good. Then the release notes say CSV now, PDF in two weeks, and nobody is surprised."),
            ("Speaker 2", 9.1, "I'll write the changelog entry and link the tracking issue so support can point people at it."),
            ("Speaker 1", 11.67, "Great, let's do that. Sam Okafur, how's the API timeline looking?"),
            ("Speaker 2", 11.8, "Fine, as long as we freeze the schema by Thursday."),
            ("You", 12.07, "Thursday works. I'll send the field list tonight."),
            ("Speaker 2", 15.4, "The one open question is pagination. Cursor or page numbers, I don't mind, but we pick one."),
            ("You", 16.2, "Cursor. Page numbers fall apart the moment someone deletes a row."),
            ("Speaker 3", 21.17, "Sorry, that was me, not Sam. Cursor gets my vote too, it matches the mobile client."),
            ("Speaker 1", 24.5, "Then it's settled. Let's not reopen it next week unless something breaks."),
            ("Speaker 2", 29.3, "Rate limits: we keep the current ones for the beta and look again after a month of real traffic."),
            ("You", 33.4, "Fine by me. I'd rather tune it from numbers than guess now."),
            ("Speaker 1", 38.35, "Last thing, launch copy. Who owns the first pass?"),
            ("Speaker 3", 38.45, "I'll take it. I wrote most of the onboarding strings anyway."),
            ("Speaker 1", 41.58, "Perfect. Let's check in on Thursday then."),
        ])
        try meeting(in: root, title: "Standup", source: "Zoom", start: now.addingTimeInterval(-14 * 60), minutes: 12,
                    participants: MeetingParticipants(all: ["Will", "Priya Shah"], me: "Will"), processed: false, lines: [])
        let design = try meeting(in: root, title: "Design crit", source: "Google Chrome", start: now.addingTimeInterval(-4 * 3_600), minutes: 25,
                    participants: MeetingParticipants(all: ["Will", "Ana Ruiz"], me: "Will"), lines: [
            ("Ana Ruiz", 0.25, "The empty state reads well, but the goblin's too big on small screens."),
            ("You", 0.5, "Fair. Let's look at it on a 13-inch screen before we decide."),
            ("Ana Ruiz", 9, "The list rows are right. I'd keep the two-line preview."),
            ("You", 18, "Agreed. I'll send the narrow captures after this."),
        ])
        let inPerson = try meeting(in: root, title: "Conversation", source: "Microphone", start: now.addingTimeInterval(-26 * 3_600), minutes: 18,
                                   kind: .inPerson, lines: [
            ("Speaker 1", 0.3, "Have you got five minutes about the offsite? I want to lock the venue this week."),
            ("Speaker 2", 0.7, "Sure. I liked the one by the river, as long as the train times work for everyone."),
            ("Speaker 1", 3.2, "They do, mostly. The early train gets in at nine, which is fine for a ten o'clock start."),
            ("Speaker 2", 6.8, "Then book it. I'll sort the agenda if you send me the headcount."),
            ("Speaker 1", 11.4, "Twenty-two so far. I'll chase the rest on Friday and send you the final number."),
            ("Speaker 2", 16.5, "Great. Lunch on site, or do we walk somewhere?"),
        ])
        let stopped = try meeting(in: root, title: "Roadmap review", source: "Zoom", start: now.addingTimeInterval(-28 * 3_600), minutes: 31,
                                  participants: MeetingParticipants(all: ["Will", "Jonas Berg", "Lena Park"], me: "Will"),
                                  names: ["Speaker 1": "Jonas Berg", "Speaker 2": "Lena Park"], stopReason: "sleep", lines: [
            ("Speaker 1", 0.4, "If we take meetings on this quarter, what slips?"),
            ("You", 1.1, "Probably the Windows port. It was always going to be the stretch goal."),
            ("Speaker 2", 6, "Then let's say so out loud in the update, so nobody plans around it."),
            ("Speaker 1", 22, "Agreed. Next up is the pricing page."),
        ])
        // Its audio went after a week; the transcript stays.
        let debrief = try meeting(in: root, title: "Hiring debrief", source: "Google Chrome", start: now.addingTimeInterval(-4 * 86_400), minutes: 33,
                                 participants: MeetingParticipants(all: ["Will", "Lena Park", "Jonas Berg"], me: "Will"),
                                 names: ["Speaker 1": "Lena Park", "Speaker 2": "Jonas Berg"], audio: false, lines: [
            ("Speaker 1", 0.3, "Strong on systems, quieter on product sense."),
            ("Speaker 2", 2, "I'd still move forward. The take-home was the best we've seen."),
            ("You", 4, "Same. Let's do the final round next week."),
        ])
        let screens = try writeScreens(in: root.appendingPathComponent(weekly, isDirectory: true))
        try writeNotes(in: root.appendingPathComponent(weekly, isDirectory: true), screens: screens)
        try seedPeople(root: root, weekly: weekly, crit: design, stopped: stopped, debrief: debrief, inPerson: inPerson)
        return IDs(weekly: weekly, inPerson: inPerson, stopped: stopped, design: design)
    }

    private static let codex: NotesToolInstall = {
        var codex = NotesToolInstall(tool: .codex, executable: URL(fileURLWithPath: "/usr/local/bin/codex"), version: "0.169.0", signedIn: true, signIn: "ChatGPT")
        codex.route = CodexRoute(provider: "openai", addsInstructions: false)
        return codex
    }()

    static let notesTools: [NotesTool: MeetingNotesModel.ToolState] = [
        .codex: .ready(codex),
        .claudeCode: .signedOut(NotesToolInstall(tool: .claudeCode, executable: URL(fileURLWithPath: "/usr/local/bin/claude"), version: "2.1.323",
                                                 signedIn: false, signIn: nil)),
    ]

    static let notesModels: [NotesTool: [NotesModelOption]] = [
        .codex: [NotesModelOption(id: "gpt-6.2-sol", title: "GPT-6.2-Sol", efforts: ["low", "medium", "high", "xhigh"], defaultEffort: "low", isDefault: true),
                 NotesModelOption(id: "gpt-6.1-terra", title: "GPT-6.1 Terra", efforts: ["low", "medium", "high"], defaultEffort: "low"),
                 NotesModelOption(id: "gpt-6-luna", title: "GPT-6-Luna", efforts: ["low", "medium", "high"], defaultEffort: "medium")],
    ]

    /// Synthetic notes for the weekly sync: what a model would write from its lines above.
    static func writeNotes(in directory: URL, screens: [MeetingScreen] = []) throws {
        let notes = MeetingNotes(
            title: "CSV export, API schema and launch copy",
            summary: "Export ships as CSV this sprint, with PDF two weeks later. The API schema freezes on Thursday with cursor pagination, and [S4] takes the first pass at the launch copy.",
            decisions: [MeetingNotes.Decision(text: "Ship CSV export on its own; PDF moves to next sprint.", status: .decided, at: 4 * 60 + 24),
                        MeetingNotes.Decision(text: "Use cursor pagination for the API.", status: .decided, at: 24 * 60 + 30),
                        MeetingNotes.Decision(text: "Revisit rate limits after a month of real traffic.", status: .open, at: 29 * 60 + 18)],
            actionItems: [MeetingNotes.ActionItem(task: "Write the changelog entry and link the tracking issue", owner: "S3", due: nil, at: 9 * 60 + 6),
                          MeetingNotes.ActionItem(task: "Send the field list", owner: "S1", due: "tonight", at: 12 * 60 + 4),
                          MeetingNotes.ActionItem(task: "Fix PDF page breaks", owner: "S4", due: "next sprint", at: 4 * 60 + 31),
                          MeetingNotes.ActionItem(task: "First pass at the launch copy", owner: "S4", due: nil, at: 38 * 60 + 27)],
            sections: [MeetingNotes.Section(heading: "Export", items: [
                           MeetingNotes.Item(text: "The CSV path works; PDF still drops page breaks.", at: 4 * 60 + 9),
                           MeetingNotes.Item(text: "Release notes will say CSV now and PDF in two weeks.", at: 7 * 60 + 18)], screens: [1, 2]),
                       MeetingNotes.Section(heading: "API timeline", items: [
                           MeetingNotes.Item(text: "The timeline holds if the schema freezes by Thursday.", at: 11 * 60 + 48),
                           MeetingNotes.Item(text: "Cursor matches the mobile client; page numbers break when rows are deleted.", at: 16 * 60 + 12)], screens: [3])],
            marks: [MeetingNotes.MarkNote(t: 4 * 60 + 26, label: "Ship CSV first", note: "[S3] suggested shipping CSV alone and moving PDF to the next sprint."),
                    MeetingNotes.MarkNote(t: 12 * 60 + 6, label: nil, note: "You agreed to the Thursday freeze and to send the field list tonight.")],
            fixes: [MeetingNotes.SpellingFix(heard: "Post grass", meant: "Postgres", count: 2, kind: .applied),
                    MeetingNotes.SpellingFix(heard: "Okafur", meant: "Okafor", count: 1, kind: .suggested),
                    MeetingNotes.SpellingFix(heard: "Pria", meant: "Priya", count: 2, kind: .suggested)],
            speakers: ["S1": "You", "S2": "Speaker 1", "S3": "Speaker 2", "S4": "Speaker 3"],
            written: MeetingNotes.Provenance(tool: .codex, model: "gpt-6.2-sol", effort: "medium", template: .auto, style: .concise,
                                             createdAt: Date(), seconds: 18, transcriptHash: MeetingNotesFile.sourceHash(directory),
                                             promptVersion: MeetingNotesPrompt.version))
        var withScreens = notes
        if !screens.isEmpty {
            withScreens.screens = [MeetingNotes.ScreenNote(id: 1, caption: "Export offers CSV now; PDF is greyed out until next sprint."),
                                   MeetingNotes.ScreenNote(id: 2, caption: "The changelog entry Sam drafted, linking the tracking issue."),
                                   MeetingNotes.ScreenNote(id: 3, caption: "The schema to freeze on Thursday, with a cursor on every list."),
                                   MeetingNotes.ScreenNote(id: 4, caption: "Requests per minute against today's rate limit."),
                                   MeetingNotes.ScreenNote(id: 5, caption: "Most clients stay well under the limit.")]
        }
        try MeetingNotesFile.write(withScreens, to: directory)
        try MeetingPostProcessor.render(directory: directory)
    }

    /// The page's view of a sample meeting's shared screens, as the meeting page builds it; nil when it has none.
    @MainActor static func sampleScreens(_ detail: MeetingDetail, _ notes: MeetingNotes?) -> MeetingScreensContext? {
        let screens = MeetingScreens.load(from: detail.summary.directory)
        guard !screens.isEmpty else { return nil }
        return MeetingScreensContext(directory: detail.summary.directory, screens: screens, colors: VoiceColors(detail.turns.map(\.speaker)),
                                     you: ["You"], preview: ScreenPreview(),
                                     captions: Dictionary((notes?.screens ?? []).map { ($0.id, $0.caption) }, uniquingKeysWith: { first, _ in first }),
                                     placed: Set(notes?.sections.flatMap { $0.screens ?? [] } ?? []))
    }

    // Drawn pictures: a line of text, a box and a browser window, measured from the top left.

    static func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
    static func text(_ string: String, _ size: CGFloat, _ x: CGFloat, _ y: CGFloat, weight: NSFont.Weight = .regular, hex: UInt32 = 0x222222,
              mono: Bool = false, in context: CGContext) {
        let font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: NSColor(cgColor: color(hex))!]))
        context.textPosition = CGPoint(x: x, y: CGFloat(context.height) - y)
        CTLineDraw(line, context)
    }
    static func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ hex: UInt32, radius: CGFloat = 10, in context: CGContext) {
        context.setFillColor(color(hex))
        context.addPath(CGPath(roundedRect: CGRect(x: x, y: CGFloat(context.height) - y - h, width: w, height: h), cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.fillPath()
    }
    /// A browser window around `draw`, with a tab and an address.
    static func browser(_ url: String, _ tab: String, _ draw: (CGContext) -> Void) -> CGImage {
        let context = CGContext(data: nil, width: 1600, height: 1000, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        box(0, 0, 1600, 1000, 0xFFFFFF, radius: 0, in: context)
        box(0, 0, 1600, 96, 0xDFE2E7, radius: 0, in: context)
        for (index, hex) in [0xFF5F57, 0xFEBC2E, 0x28C840].enumerated() { box(21 + CGFloat(index) * 24, 21, 14, 14, UInt32(hex), radius: 7, in: context) }
        box(110, 10, 330, 38, 0xFFFFFF, in: context)
        text(tab, 17, 130, 36, in: context)
        box(20, 56, 1560, 32, 0xFFFFFF, radius: 16, in: context)
        text(url, 17, 52, 78, hex: 0x555555, in: context)
        draw(context)
        return context.makeImage()!
    }

    static func writeHEIC(_ image: CGImage, to url: URL) {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        CGImageDestinationFinalize(destination)
    }

    /// Five shared screens for the weekly sync, drawn here: Sam shows the export page, the changelog and the schema,
    /// Priya two charts. Saved as HEIC with screens.json, as a call would leave them.
    static func writeScreens(in directory: URL) throws -> [MeetingScreen] {
        let folder = MeetingScreens.folderURL(in: directory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let width = 1600, height = 1000
        let export = browser("app.northwind.dev/settings/export", "Export · Northwind") { context in
            text("Export", 40, 80, 190, weight: .bold, hex: 0x111111, in: context)
            text("Download every project as a file you can open anywhere.", 20, 80, 236, hex: 0x666666, in: context)
            for (index, (name, detail, on)) in [("CSV", "Spreadsheets, one row per task", true), ("PDF", "Coming next sprint", false)].enumerated() {
                let y = 300 + CGFloat(index) * 130
                box(80, y, 900, 104, on ? 0xEEF6F1 : 0xF4F4F4, radius: 14, in: context)
                text(name, 26, 120, y + 46, weight: .semibold, hex: on ? 0x111111 : 0xAAAAAA, in: context)
                text(detail, 18, 120, y + 80, hex: on ? 0x555555 : 0xAAAAAA, in: context)
                box(830, y + 30, 120, 44, on ? 0x2B7D4F : 0xDDDDDD, radius: 10, in: context)
                text(on ? "Export" : "Soon", 18, 856, y + 59, weight: .semibold, hex: on ? 0xFFFFFF : 0x999999, in: context)
            }
            box(1060, 300, 460, 234, 0xF6F6F4, radius: 16, in: context)
            text("Last export", 22, 1092, 350, weight: .semibold, hex: 0x111111, in: context)
            text("tasks-2026-11-16.csv · 2.4 MB", 18, 1092, 392, hex: 0x555555, in: context)
            text("412 projects · 18,230 tasks", 18, 1092, 426, hex: 0x555555, in: context)
        }
        let changelog = browser("github.com/northwind/app/releases/new", "New release") { context in
            text("Release notes", 36, 80, 180, weight: .bold, hex: 0x111111, in: context)
            box(80, 220, 1440, 640, 0xF6F8FA, radius: 12, in: context)
            for (index, line) in ["## Export", "- Export any project as **CSV**: one row per task, ready for a spreadsheet.",
                                  "- PDF export follows in two weeks (#2184).", "", "## API", "- The v2 schema is frozen; lists page with a cursor.",
                                  "- Rate limits stay as they are for the beta."].enumerated() {
                text(line, 22, 120, 280 + CGFloat(index) * 52, hex: line.hasPrefix("##") ? 0x111111 : 0x333333, mono: true, in: context)
            }
        }
        let schema = browser("docs.northwind.dev/api/v2/tasks", "API v2 · Tasks") { context in
            text("GET /v2/tasks", 34, 80, 180, weight: .bold, hex: 0x111111, mono: true, in: context)
            text("Lists tasks, newest first. Pass the cursor from the last page to get the next one.", 20, 80, 226, hex: 0x555555, in: context)
            box(80, 270, 1440, 560, 0x1E1F21, radius: 12, in: context)
            for (index, (line, hex)) in [("{", 0xE6E6E6), ("  \"data\": [ { \"id\": \"tsk_81\", \"title\": \"Fix PDF page breaks\" } ],", 0xE6E6E6),
                                         ("  \"next_cursor\": \"eyJpZCI6InRza184MSJ9\",", 0x62C78A), ("  \"has_more\": true", 0xE6E6E6), ("}", 0xE6E6E6)].enumerated() {
                text(line, 22, 120, 330 + CGFloat(index) * 46, hex: UInt32(hex), mono: true, in: context)
            }
        }
        func chart(_ title: String, _ bars: [Double], limit: Double?) -> CGImage {
            browser("grafana.northwind.dev/d/api-traffic", "API traffic") { context in
                text(title, 32, 80, 180, weight: .bold, hex: 0x111111, in: context)
                box(80, 220, 1440, 680, 0xF7F7F5, radius: 14, in: context)
                for (index, value) in bars.enumerated() {
                    let h = CGFloat(value) * 520
                    box(140 + CGFloat(index) * 110, 860 - h, 70, h, value > (limit ?? 2) ? 0xE5484D : 0x3E63DD, radius: 6, in: context)
                }
                if let limit {
                    box(120, 860 - CGFloat(limit) * 520, 1380, 3, 0xF2A417, radius: 1, in: context)
                    text("Rate limit", 18, 1380, 846 - CGFloat(limit) * 520, weight: .semibold, hex: 0xB26B0F, in: context)
                }
            }
        }
        let images = [(export, "Sam Okafor", 250.0, 330.0), (changelog, "Sam Okafor", 440, 560), (schema, "Sam Okafor", 708, 1000),
                      (chart("Requests per minute", [0.32, 0.41, 0.38, 0.55, 0.62, 0.48, 0.71, 0.9, 0.66, 0.52, 0.44, 0.39], limit: 0.8),
                       "Priya Shah", 1758, 1840),
                      (chart("Requests per client, p95", [0.2, 0.18, 0.3, 0.26, 0.22, 0.35, 0.28, 0.24, 0.31, 0.19, 0.27, 0.23], limit: nil),
                       "Priya Shah", 1840, 2000)]
        var screens: [MeetingScreen] = []
        for (index, (image, sharer, start, end)) in images.enumerated() {
            let id = index + 1
            let url = folder.appendingPathComponent(MeetingScreen.fileName(for: id))
            writeHEIC(image, to: url)
            screens.append(MeetingScreen(id: id, file: MeetingScreen.fileName(for: id), spans: [.init(start: start, end: end)], sharer: sharer,
                                         source: "Zoom", width: width, height: height, text: id == 3 ? "GET /v2/tasks" : nil))
        }
        try MeetingScreens.save(screens, to: directory)
        return screens
    }

    /// People known by voice, from synthetic voiceprints: who each named meeting taught, Sam named from his voice in the
    /// weekly sync, and its third voice sounding a little like Ana.
    static func seedPeople(root: URL, weekly: String, crit: String, stopped: String, debrief: String, inPerson: String) throws {
        func print(_ seed: Int) -> [Float] {
            Voiceprint.normalized((0..<VoiceprintModel.dimensions).map { Float(sin(Double($0 * (seed + 3)) * 0.37 + Double(seed))) })
        }
        func voice(_ label: String, _ seed: Int, track: MeetingTrack = .system, seconds: Double = 40) -> MeetingVoice {
            MeetingVoice(label: label, track: track, seconds: seconds, clipStart: 30, clipEnd: 42, embedding: print(seed))
        }
        let people = PeopleStore(meetingsRoot: root)
        let taught: [(String, [MeetingVoice], [String: String], Bool)] = [
            (debrief, [voice("Speaker 1", 2), voice("Speaker 2", 3), voice("You", 9, track: .microphone, seconds: 48)],
             ["Speaker 1": "Lena Park", "Speaker 2": "Jonas Berg"], false),
            (stopped, [voice("Speaker 1", 3), voice("Speaker 2", 2), voice("You", 9, track: .microphone, seconds: 31)],
             ["Speaker 1": "Jonas Berg", "Speaker 2": "Lena Park"], false),
            (crit, [voice("Ana Ruiz", 4, seconds: 64), voice("You", 9, track: .microphone, seconds: 52)], [:], false),
            (weekly, [voice("Speaker 1", 5, seconds: 95), voice("Speaker 2", 6, seconds: 71), voice("Speaker 3", 7, seconds: 22),
                      voice("You", 9, track: .microphone, seconds: 58)], ["Speaker 1": "Priya Shah", "Speaker 2": "Sam Okafor"], false),
        ]
        for (id, voices, names, inPerson) in taught {
            let directory = root.appendingPathComponent(id, isDirectory: true)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let session = try decoder.decode(MeetingSessionInfo.self,
                                                         from: Data(contentsOf: directory.appendingPathComponent(MeetingStorage.sessionFile)))
            var matches: [String: MeetingVoices.Match] = [:]
            if id == weekly {
                matches["Speaker 2"] = MeetingVoices.Match(personID: UUID(), name: "Sam Okafor", similarity: 0.86, named: true)
            }
            try MeetingVoices(voices: voices, matches: matches).write(directory)
            try people.learn(meetingID: id, title: session.title, startedAt: session.startedAt, inPerson: inPerson, voices: voices,
                             names: names, me: "Will")
        }
        // The weekly sync's third voice sounds a little like Ana, so Who's this? offers her first.
        let directory = root.appendingPathComponent(weekly, isDirectory: true)
        if var voices = MeetingVoices.read(directory), let ana = people.people().first(where: { $0.name == "Ana Ruiz" }) {
            voices.matches["Speaker 3"] = MeetingVoices.Match(personID: ana.id, name: ana.name, similarity: 0.72, named: false)
            try voices.write(directory)
        }
    }

    @discardableResult
    static func meeting(in root: URL, title: String, source: String, start: Date, minutes: Double, kind: MeetingKind = .call,
                        participants: MeetingParticipants = MeetingParticipants(), names: [String: String] = [:],
                        marks: [MeetingMark] = [], stopReason: String? = "call ended", processed: Bool = true, audio: Bool = true,
                        lines: [Line]) throws -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmmss"
        let id = "\(formatter.string(from: start)) \(title)"
        let directory = root.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var info = MeetingSessionInfo(title: title, source: source, target: kind == .inPerson ? "none" : "\(source) (1 process)", startedAt: start)
        info.kind = kind
        info.endedAt = start.addingTimeInterval(minutes * 60)
        info.stopReason = stopReason
        try encoder.encode(info).write(to: directory.appendingPathComponent(MeetingStorage.sessionFile))
        try encoder.encode(participants).write(to: directory.appendingPathComponent(MeetingStorage.participantsFile))
        try Data().write(to: directory.appendingPathComponent(MeetingStorage.segmentsFile))
        if audio { try writeWAV(to: directory.appendingPathComponent(MeetingStorage.audioFile(.microphone))) }
        if audio, kind == .call { try writeWAV(to: directory.appendingPathComponent(MeetingStorage.audioFile(.system))) }
        if !marks.isEmpty {
            let text = try marks.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }.joined(separator: "\n") + "\n"
            try text.write(to: directory.appendingPathComponent(MeetingStorage.marksFile), atomically: true, encoding: .utf8)
        }
        guard processed else { return id }
        // Each line stands for a stretch of talk that runs until shortly before the next one, as a real call's do.
        let turns = lines.enumerated().map { index, line in
            let words = Double(line.text.split(separator: " ").count)
            let begin = line.minute * 60
            let next = index + 1 < lines.count ? lines[index + 1].minute * 60 : minutes * 60
            let end = min(max(begin + words * 0.38, next - 4), begin + 150)
            return TranscriptTurn(speaker: line.speaker, label: line.speaker,
                                  track: kind == .inPerson || line.speaker == "You" ? .microphone : .system,
                                  start: begin, end: max(end, begin + 1.5), text: line.text)
        }
        try encoder.encode(turns).write(to: directory.appendingPathComponent(MeetingStorage.attributedFile))
        try encoder.encode(names).write(to: directory.appendingPathComponent(MeetingStorage.speakersFile))
        try MeetingPostProcessor.render(directory: directory)
        return id
    }

    /// Two seconds of near-silence: enough for the page to treat the meeting as having audio.
    static func writeWAV(to url: URL) throws {
        let samples = 32_000
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + samples * 2))
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(16_000)); append(UInt32(32_000)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(samples * 2))
        for index in 0..<samples { append(Int16(truncatingIfNeeded: Int(sin(Double(index) * 0.05) * 40))) }
        try data.write(to: url)
    }
}

/// Recordings brought in from files and links, as the store keeps them: a video tutorial with its summary, a silent
/// phone recording, a voice memo, a link whose video is gone, and ones still being worked on. Every picture is drawn here.
private enum SampleRecordings {
    struct Samples {
        var tutorial, stale, silent, short, memo, gone, working, waiting, missing, failed, writing, voices: Recording
    }

    static func write(in store: RecordingStore, files: URL) async throws -> Samples {
        let day: TimeInterval = 86_400
        let tutorialMedia = files.appendingPathComponent("Sharing a folder with Northwind Sync.mov")
        let screens = tutorialScreens()
        try await writeVideo(screens.flatMap { screen in screen.spans.map { (screen.image, $0.lowerBound) } }, length: 872, to: tutorialMedia)

        func tutorial(_ title: String, _ source: RecordingSource, ago: TimeInterval) async throws -> Recording {
            var recording = Recording(title: title, addedAt: Date().addingTimeInterval(-ago), source: source)
            recording.media = RecordingMediaFacts(duration: 872, hasAudio: true, hasVideo: true, width: 1600, height: 1000)
            for stage in [RecordingStage.download, .transcript, .pictures, .summary] { recording[stage] = RecordingWork(.done) }
            try await store.add(recording)
            try await store.save(RecordingTranscript(turns: tutorialTurns(), engine: "parakeet", hasWordTimes: true), for: recording.id)
            try await add(screens, to: recording.id, in: store)
            try await store.nameSpeaker(recording.id, label: "Speaker 1", "Maya")
            return recording
        }
        let file = RecordingSource(name: tutorialMedia.lastPathComponent, file: try RecordingStore.reference(tutorialMedia))
        var full = try await tutorial("Sharing a folder with Northwind Sync", file, ago: 0)
        full = try await store.update(full.id) { $0.categories = .init(format: .tutorial, topics: ["Technology", "Home office"], topicsEdited: true) }
        // Written once at length, then again shorter.
        try await store.save(summary(evidence: store.evidenceRevision(full.id), style: .detailed, ago: 3_600), for: full.id)
        try await store.save(summary(evidence: store.evidenceRevision(full.id), style: .concise, ask: "Make it shorter"), for: full.id)

        let stale = try await tutorial("Northwind Sync, take two", file, ago: day)
        try await store.save(summary(evidence: "older", style: .concise, gaps: [.init(start: 430, end: 520)]), for: stale.id)

        let page = URL(string: "https://www.youtube.com/watch?v=northwind01")!
        let gone = try await tutorial("Sharing a folder with Northwind Sync",
                                      RecordingSource(name: "YouTube", link: .init(identity: "youtube:northwind01", page: page, startAt: 42, channel: "Northwind")), ago: 9 * day)
        try await store.save(summary(evidence: store.evidenceRevision(gone.id), style: .concise), for: gone.id)

        // The same two people, without names here: one is close to someone known from the tutorial, not close enough to name.
        let voices = try await tutorial("Northwind Sync, your questions", file, ago: 4 * day)
        for (recording, heard) in [(full, [(1, 1), (2, 1)]), (voices, [(1, 0.74), (3, 1)])] as [(Recording, [(place: Int, likeness: Float)])] {
            try writeVoices(heard, of: recording.id, in: store)
            try await store.nameSpeaker(recording.id, label: "Speaker 1", recording.id == full.id ? "Maya" : "")
        }

        var writing = try await tutorial("Northwind Sync release walkthrough", file, ago: 2 * day)
        writing = try await store.update(writing.id) { $0.summary = RecordingWork(.running) }

        // A phone's screen, upright and without a word said.
        let phoneMedia = files.appendingPathComponent("Checkout bug.mov")
        let phone = phoneScreens()
        try await writeVideo(phone.flatMap { screen in screen.spans.map { (screen.image, $0.lowerBound) } }, length: 48, to: phoneMedia)
        var silent = Recording(title: "Checkout bug", addedAt: Date().addingTimeInterval(-day),
                               source: RecordingSource(name: phoneMedia.lastPathComponent, file: try RecordingStore.reference(phoneMedia)))
        silent.media = RecordingMediaFacts(duration: 48, hasAudio: false, hasVideo: true, width: 590, height: 1278)
        silent.transcript = RecordingWork(.skipped, message: "This video has no sound.")
        silent.pictures = RecordingWork(.done)
        try await store.add(silent)
        try await add(phone, to: silent.id, in: store)

        // The same with its summary, too short for chapters.
        var short = silent
        short.id = UUID()
        short.title = "Checkout bug, for the team"
        short.categories = .init(format: .screenRecording, topics: ["Technology"])
        short.summary = RecordingWork(.done)
        try await store.add(short)
        try await add(phone, to: short.id, in: store)
        var brief = await summary(evidence: store.evidenceRevision(short.id), style: .concise)
        brief.overview = "Paying for a two-item bag fails with a server error, and the app returns to the bag without saying the order wasn't placed."
        brief.keyPoints = [.init(text: "Pay $40 stays on “Paying…” for about five seconds.", at: 22, moment: 3),
                           .init(text: "It ends in “Error 502. Try again later.”", at: 27, moment: 4), .init(text: "The bag comes back with both items still in it.", at: 31)]
        brief.chapters = []
        brief.written.images = phone.count
        try await store.save(brief, for: short.id)

        let memoMedia = files.appendingPathComponent("New Recording 12.m4a")
        try writeSilence(seconds: 214, to: memoMedia)
        var memo = Recording(title: "New Recording 12", addedAt: Date().addingTimeInterval(-3 * day),
                             source: RecordingSource(name: memoMedia.lastPathComponent, file: try RecordingStore.reference(memoMedia)))
        memo.media = RecordingMediaFacts(duration: 214, hasAudio: true, hasVideo: false)
        memo.transcript = RecordingWork(.done)
        memo.pictures = RecordingWork(.skipped, message: "There's no video to take pictures from.")
        try await store.add(memo)
        try await store.save(RecordingTranscript(turns: memoTurns(), engine: "whisper", hasWordTimes: false), for: memo.id)

        // Its disk isn't connected.
        var lost = memo
        lost.id = UUID()
        lost.title = "Site visit, north entrance"
        lost.source = RecordingSource(name: "Site visit.m4a", file: .init(bookmark: Data(), path: "/Volumes/Field Recorder/Site visit.m4a", bytes: 1, modified: .distantPast))
        try await store.add(lost)
        try await store.save(RecordingTranscript(turns: memoTurns(), engine: "parakeet", hasWordTimes: true), for: lost.id)

        var working = Recording(title: "Quarterly planning workshop",
                                source: RecordingSource(name: tutorialMedia.lastPathComponent, file: try RecordingStore.reference(tutorialMedia)))
        working.media = RecordingMediaFacts(duration: 872, hasAudio: true, hasVideo: true, width: 1600, height: 1000)
        working.transcript = RecordingWork(.running)
        try await store.add(working)

        let link = RecordingSource(name: "YouTube", link: .init(identity: "youtube:northwind02", page: URL(string: "https://www.youtube.com/watch?v=northwind02")!))
        let waiting = Recording(title: "YouTube recording", source: link)
        try await store.add(waiting)
        var failed = Recording(title: "YouTube recording", addedAt: Date().addingTimeInterval(-day), source: RecordingSource(name: "YouTube", link: .init(
            identity: "youtube:northwind03", page: URL(string: "https://www.youtube.com/watch?v=northwind03")!)))
        failed.download = RecordingWork(.failed, message: "YouTube says this video is private.")
        failed.transcript = RecordingWork(.cancelled)
        failed.pictures = RecordingWork(.cancelled)
        try await store.add(failed)

        return Samples(tutorial: full, stale: stale, silent: silent, short: short, memo: memo, gone: gone, working: working, waiting: waiting,
                       missing: lost, failed: failed, writing: writing, voices: voices)
    }

    /// A video nobody speaks in, with a car on its one picture and that word for it, as a look at the picture would leave.
    static func writeCar(in store: RecordingStore) async throws {
        var recording = Recording(title: "Weekend drive", addedAt: Date().addingTimeInterval(-5 * 86_400), source: RecordingSource(name: "Weekend drive.mov"))
        recording.media = RecordingMediaFacts(duration: 95, hasAudio: false, hasVideo: true, width: 1600, height: 1000)
        recording.transcript = RecordingWork(.skipped, message: "This video has no sound.")
        recording.pictures = RecordingWork(.done)
        try await store.add(recording)
        let road = canvas(1600, 1000, 0xBFD9EA) { context in
            SampleMeetings.box(0, 640, 1600, 360, 0x5B6166, radius: 0, in: context)
            SampleMeetings.box(420, 480, 760, 190, 0x2F6FB3, radius: 60, in: context)
            SampleMeetings.box(580, 370, 430, 170, 0x2F6FB3, radius: 70, in: context)
            SampleMeetings.box(620, 400, 350, 100, 0xDCEBF5, radius: 40, in: context)
            for x in [520.0, 940] { SampleMeetings.box(x, 600, 140, 140, 0x1C1E20, radius: 70, in: context) }
        }
        try await add([Screen(image: road, spans: [12..<40], text: "")], to: recording.id, in: store)
        let words = Dictionary(uniqueKeysWithValues: await store.moments(recording.id).map { ($0.file, ["car", "road"]) })
        try JSONEncoder().encode(words).write(to: store.directory(recording.id).appendingPathComponent("sights.json"))
    }

    // MARK: Words

    /// Words spread evenly over a line, as a speech model with word times would give them.
    private static func words(_ text: String, _ start: Double, _ end: Double) -> [TranscriptWord] {
        let parts = text.split(separator: " "), step = (end - start) / Double(max(parts.count, 1))
        let rows = parts.enumerated().map { ["text": String($1), "start": start + Double($0) * step, "end": start + Double($0 + 1) * step] as [String: Any] }
        // The type has no public initialiser, but reads like any saved transcript.
        return (try? JSONDecoder().decode([TranscriptWord].self, from: JSONSerialization.data(withJSONObject: rows))) ?? []
    }

    private static func turns(_ lines: [(String, Double, String)], until end: Double) -> [TranscriptTurn] {
        lines.enumerated().map { index, line in
            let next = index + 1 < lines.count ? lines[index + 1].1 : end
            let stop = min(next - 0.4, line.1 + Double(line.2.split(separator: " ").count) * 0.38)
            return TranscriptTurn(speaker: line.0, label: line.0, track: .system, start: line.1, end: stop, text: line.2, words: words(line.2, line.1, stop))
        }
    }

    /// Voiceprints for a recording's voices in order, each this much like the voice at a place and otherwise like nobody.
    private static func writeVoices(_ heard: [(place: Int, likeness: Float)], of id: UUID, in store: RecordingStore) throws {
        let made = heard.enumerated().map { index, voice in
            var embedding = [Float](repeating: 0, count: VoiceprintModel.dimensions)
            embedding[voice.place] = voice.likeness
            embedding[100 + index] = (1 - voice.likeness * voice.likeness).squareRoot()
            return MeetingVoice(label: "Speaker \(index + 1)", track: .system, seconds: 40, clipStart: 2, clipEnd: 14, embedding: embedding)
        }
        try JSONEncoder().encode(made).write(to: store.directory(id).appendingPathComponent("voices.json"))
    }

    /// Five voices nobody has named here: Tom, then Leo heard as two, are clearly people named in `teacher`, the fourth
    /// may be Priya, and the last is a stranger.
    static func recognized(_ source: RecordingSource, in store: RecordingStore) async throws -> (recording: Recording, teacher: Recording) {
        func add(_ title: String, _ lines: [(String, Double, String)], _ heard: [(place: Int, likeness: Float)]) async throws -> Recording {
            var recording = Recording(title: title, source: source)
            recording.media = RecordingMediaFacts(duration: 120, hasAudio: true, hasVideo: false, width: 0, height: 0)
            for stage in [RecordingStage.download, .transcript, .pictures] { recording[stage] = RecordingWork(.done) }
            try await store.add(recording)
            try await store.save(RecordingTranscript(turns: turns(lines, until: 120), engine: "parakeet", hasWordTimes: true), for: recording.id)
            try writeVoices(heard, of: recording.id, in: store)
            return recording
        }
        let teacher = try await add("Northwind road test, part one", [
            ("Speaker 1", 2, "I'm Tom, and this is the long way round."), ("Speaker 2", 30, "Leo here, holding the map."),
            ("Speaker 3", 60, "And Priya, in the back with the snacks."),
        ], [(10, 1), (11, 1), (12, 1)])
        try await store.nameSpeakers(teacher.id, ["Speaker 1": "Tom", "Speaker 2": "Leo", "Speaker 3": "Priya"])
        let recording = try await add("Northwind road test, part two", [
            ("Speaker 1", 2, "We left at six, and the first hour was nothing but rain."),
            ("Speaker 2", 22, "The wipers gave up before I did. We stopped twice to clear the glass by hand."),
            ("Speaker 3", 46, "Later, on the studio microphone: that was the moment we should have turned back."),
            ("Speaker 4", 68, "I voted for turning back. It's on the recording."),
            ("Speaker 5", 84, "You two still owe me for the parking."),
            ("Speaker 1", 98, "We'll settle that in part three."),
        ], [(10, 0.876), (11, 0.915), (11, 0.929), (12, 0.72), (13, 1)])
        return (recording, teacher)
    }

    /// Two people with names, then music that was taken for a third voice.
    static func outro(_ source: RecordingSource, in store: RecordingStore) async throws -> Recording {
        var recording = Recording(title: "Northwind Sync, the short version", source: source)
        recording.media = RecordingMediaFacts(duration: 96, hasAudio: true, hasVideo: false, width: 0, height: 0)
        for stage in [RecordingStage.download, .transcript, .pictures] { recording[stage] = RecordingWork(.done) }
        try await store.add(recording)
        try await store.save(RecordingTranscript(turns: turns([
            ("Speaker 1", 2, "Two Macs, one folder, and it still works after a restart. That's the whole of it."),
            ("Speaker 2", 24, "And the ignore file goes at the top of the folder?"),
            ("Speaker 1", 30, "At the top, one pattern per line. The commands are in the description. Thanks for listening."),
            ("Speaker 3", 58, "Ooh, carry me over, carry me home."),
            ("Speaker 3", 76, "Carry me over the water, ooh."),
        ], until: 96), engine: "parakeet", hasWordTimes: true), for: recording.id)
        try await store.nameSpeakers(recording.id, ["Speaker 1": "Maya", "Speaker 2": "Leo"])
        return recording
    }

    static func tutorialTurns() -> [TranscriptTurn] {
        let maya = "Speaker 1", guest = "Speaker 2"
        return turns([
            (maya, 2, "Hi, I'm Maya. In this one we'll take two Macs, share one folder between them, and check that it still works after a restart."),
            (maya, 21, "You need Northwind Sync 3.2 or later on both. If you're on 3.1, update first, because the older version can't see shared folders at all."),
            (maya, 48, "Go to the downloads page and take the one marked Apple silicon. The installer is about 90 megabytes."),
            (guest, 74, "Do I need an account on the second Mac as well?"),
            (maya, 79, "The same account, yes. Sign in with the same email on both, otherwise you're sharing with yourself as a stranger and it asks for an invitation."),
            (maya, 118, "If you'd rather use the Terminal, it's one line. Install it, then start the service so it comes back after a restart."),
            (maya, 163, "You'll see it say running. That's the part most people skip, and then they wonder why nothing syncs on Monday."),
            (guest, 201, "And that survives a restart?"),
            (maya, 206, "It does once it says enabled. We'll test that at the end."),
            (maya, 226, "Now the folder. Open Settings, then Folders, and press Add. I'm choosing Projects, about four gigabytes."),
            (maya, 251, "Give it a second. On the other Mac the same folder turns up with a small cloud next to it. Accept it there."),
            (guest, 284, "Mine went grey for a moment and came back."),
            (maya, 289, "That's normal while it compares the two sides. If it stays grey, check the folder's permissions, because Sync needs to read and write."),
            (maya, 331, "Let me show that. Get Info on the folder, Sharing and Permissions, and your user should say Read and Write. Mine said Read only."),
            (maya, 372, "Change it, then press Try Again in Sync. You don't need to remove the folder and add it back."),
            (guest, 408, "So the files are safe while it's grey?"),
            (maya, 413, "Yes. Nothing is deleted on either side while a folder is grey. It only stops copying."),
            (maya, 452, "Next, what not to sync. Build folders and node modules change constantly, and they'll keep both Macs busy for nothing."),
            (maya, 486, "Add a file called dot syncignore at the top of the folder. One pattern per line, the same as git ignore."),
            (maya, 531, "Now let's check it. I'll make a file on the left Mac, and it shows up on the right in about two seconds."),
            (guest, 566, "That's quicker than I expected."),
            (maya, 570, "On the same network it goes directly from one Mac to the other. Away from home it goes through the relay and takes longer."),
            (maya, 612, "This is the activity page. The first copy is the tall bar, and after that it's only the changes."),
            (maya, 668, "Then restart the second Mac. When it's back, the service should already be running, with no window open."),
            (maya, 727, "And there it is. Both folders are green, and the file I made while it was off has arrived."),
            (guest, 771, "What about conflicts, if we both change the same file?"),
            (maya, 776, "You keep both. The later one stays, and the other is saved next to it with the Mac's name in it."),
            (maya, 829, "That's all of it. The ignore file and the commands are in the description. Thanks for watching."),
        ], until: 872)
    }

    static func memoTurns() -> [TranscriptTurn] {
        let me = "Speaker 1"
        return turns([
            (me, 1, "Okay, notes from the walk through the north entrance before I forget them."),
            (me, 14, "The ramp is fine, but the handrail stops about a metre short of the door, so that has to be extended before the inspection."),
            (me, 43, "The door closer is too strong. I had to lean on it, and someone in a wheelchair won't get through on their own. Ask Dana whether we can swap it for a powered one."),
            (me, 81, "Lighting is good until about the third bay, then two fixtures are out. Those are on the electrician's list already."),
            (me, 112, "The sign still says deliveries. It needs the new name, and it should be lit, because after five you can't read it from the street."),
            (me, 149, "Budget wise, the rail and the closer fit in what's left. The sign doesn't, so I'd move that to January."),
            (me, 183, "Last thing, take photos on Thursday when the scaffolding is down, and send them with the report."),
        ], until: 214)
    }

    static func summary(evidence: String, style: NotesStyle, ask: String? = nil, ago: TimeInterval = 0, gaps: [MeetingScreen.Span] = []) -> RecordingSummary {
        typealias Point = RecordingSummary.Point
        return RecordingSummary(
            title: "Sharing a folder with Northwind Sync",
            overview: "[S1] sets up Northwind Sync on two Macs, shares one folder between them, and shows that it keeps working after a restart. Most trouble comes from two things: the service isn't enabled, or the folder is read-only.",
            keyPoints: [Point(text: "Both Macs need version 3.2 or later and the same account.", at: 21),
                        Point(text: "Enable the service, or syncing stops at the next restart.", at: 163, moment: 3),
                        Point(text: "A grey folder means Sync can't read or write it. Nothing is deleted while it's grey.", at: 289, moment: 6),
                        Point(text: "If two people change the same file, both copies are kept.", at: 776)],
            chapters: [.init(title: "Install it on both Macs", start: 48, end: 226, points: [
                            Point(text: "Download the Apple silicon version, about 90 MB, and sign in with the same email on both.", at: 48),
                            Point(text: "Or install it from the Terminal and enable the service in one go.", at: 118, moment: 3)], moments: [2, 3]),
                       .init(title: "Share the folder", start: 226, end: 452, points: [
                            Point(text: "In Settings › Folders, add the folder, then accept it on the other Mac.", at: 226),
                            Point(text: "“Folder unavailable” appears for a moment when permissions are wrong.", at: 246, moment: 5),
                            Point(text: "Set the folder to Read & Write in Get Info, then press Try Again.", at: 331)], moments: [6]),
                       .init(title: "Leave out what changes constantly", start: 452, end: 531, points: [
                            Point(text: "Put a .syncignore file at the top of the folder, one pattern per line.", at: 486)], moments: []),
                       .init(title: "Check that it survives a restart", start: 531, end: 872, points: [
                            Point(text: "A new file arrives in about two seconds on the same network.", at: 531),
                            Point(text: "After the restart both folders are green, with no window open.", at: 727),
                            Point(text: "[S2] asks about conflicts: the later version stays, and the other is saved beside it.", at: 776)], moments: [9, 8, 10])],
            written: .init(tool: "codex", model: "gpt-6.2-sol", effort: "low", style: style, ask: ask, createdAt: Date().addingTimeInterval(-ago),
                           seconds: 24, requests: 2, images: 9, evidence: evidence, speakers: ["S1": "Speaker 1", "S2": "Speaker 2"], gaps: gaps, promptVersion: 1))
    }

    // MARK: Pictures

    struct Screen {
        var image: CGImage
        var spans: [Range<Double>]
        var reason: RecordingMoment.Reason = .scene
        var text: String
    }

    static func add(_ screens: [Screen], to id: UUID, in store: RecordingStore) async throws {
        let folder = store.scratch(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let moments = screens.enumerated().map { index, screen in
            let name = "\(index).heic"
            SampleMeetings.writeHEIC(screen.image, to: folder.appendingPathComponent(name))
            return RecordingMoment(id: index + 1, file: name, at: screen.spans[0].lowerBound + 0.5, spans: screen.spans.map { .init(start: $0.lowerBound, end: $0.upperBound) },
                                   width: screen.image.width, height: screen.image.height, reason: screen.reason, text: screen.text)
        }
        try await store.addMoments(moments, imagesIn: folder, for: id)
    }

    static func tutorialScreens() -> [Screen] {
        typealias Draw = SampleMeetings
        func page(_ heading: String, _ detail: String, _ url: String, _ rows: [(String, String, UInt32)]) -> CGImage {
            Draw.browser(url, "Northwind Sync") { context in
                Draw.text(heading, 44, 80, 200, weight: .bold, hex: 0x111111, in: context)
                Draw.text(detail, 23, 80, 250, hex: 0x666666, in: context)
                for (index, (name, state, hex)) in rows.enumerated() {
                    let y = 310 + CGFloat(index) * 130
                    Draw.box(80, y, 1440, 104, 0xF4F6F5, radius: 14, in: context)
                    Draw.box(116, y + 42, 20, 20, hex, radius: 10, in: context)
                    Draw.text(name, 28, 160, y + 62, weight: .semibold, hex: 0x111111, in: context)
                    Draw.text(state, 23, 1_080, y + 62, hex: 0x555555, in: context)
                }
            }
        }
        func terminal(_ lines: [(String, UInt32)]) -> CGImage {
            canvas(1600, 1000, 0x1C1E20) { context in
                Draw.box(0, 0, 1600, 60, 0x34373A, radius: 0, in: context)
                Draw.text("maya — zsh", 20, 740, 38, hex: 0xCCCCCC, in: context)
                for (index, (line, hex)) in lines.enumerated() { Draw.text(line, 30, 60, 140 + CGFloat(index) * 58, hex: hex, mono: true, in: context) }
            }
        }
        let title = canvas(1600, 1000, 0x23443A) { context in
            Draw.text("Share a folder", 104, 130, 440, weight: .bold, hex: 0xFFFFFF, in: context)
            Draw.text("between two Macs with Northwind Sync", 50, 136, 530, hex: 0xBFE0CF, in: context)
            Draw.box(136, 600, 220, 8, 0xF2A417, radius: 4, in: context)
        }
        let green: UInt32 = 0x2B7D4F, grey: UInt32 = 0xAAAAAA
        let folders = page("Folders", "Kept the same on every Mac you sign in to.", "sync.northwind.dev/folders",
                           [("Projects", "Up to date", green), ("Photos", "Up to date", green), ("Receipts", "Up to date", green)])
        let unavailable = page("Folders", "Kept the same on every Mac you sign in to.", "sync.northwind.dev/folders",
                               [("Projects", "Folder unavailable", 0xE5484D), ("Photos", "Up to date", green), ("Receipts", "Up to date", green)])
        let activity = Draw.browser("sync.northwind.dev/activity", "Northwind Sync") { context in
            Draw.text("Activity", 44, 80, 200, weight: .bold, hex: 0x111111, in: context)
            for (index, value) in [0.95, 0.3, 0.12, 0.08, 0.16, 0.1, 0.22, 0.07, 0.11, 0.05, 0.09, 0.06].enumerated() {
                Draw.box(120 + CGFloat(index) * 116, 880 - CGFloat(value) * 600, 74, CGFloat(value) * 600, 0x3E8E6A, radius: 6, in: context)
            }
        }
        return [
            Screen(image: title, spans: [0..<46, 830..<872], text: "Share a folder between two Macs with Northwind Sync"),
            Screen(image: page("Downloads", "Version 3.2.1, for macOS 15 and later.", "northwind.dev/downloads",
                               [("Apple silicon", "91 MB", green), ("Intel", "97 MB", grey)]), spans: [46..<117], text: "Downloads\nVersion 3.2.1\nApple silicon 91 MB\nIntel 97 MB"),
            Screen(image: terminal([("$ brew install northwind-sync", 0xFFFFFF), ("==> Installing northwind-sync 3.2.1", 0x8FD0AE), ("$ northwind-sync enable", 0xFFFFFF),
                                    ("Service enabled. It starts when you log in.", 0x8FD0AE), ("$ northwind-sync status", 0xFFFFFF), ("running, 0 folders", 0x8FD0AE)]),
                   spans: [117..<224], text: "$ brew install northwind-sync\n$ northwind-sync enable\nService enabled. It starts when you log in.\n$ northwind-sync status\nrunning, 0 folders"),
            Screen(image: folders, spans: [224..<243, 380..<450, 531..<610], text: "Folders\nProjects Up to date\nPhotos Up to date\nReceipts Up to date"),
            Screen(image: unavailable, spans: [243..<247, 284..<289, 366..<371], reason: .brief, text: "Folders\nProjects Folder unavailable\nPhotos Up to date"),
            Screen(image: page("Projects Info", "Sharing & Permissions", "Get Info", [("maya (Me)", "Read only", 0xE5484D), ("staff", "Read only", grey), ("everyone", "No Access", grey)]),
                   spans: [331..<352], text: "Projects Info\nSharing & Permissions\nmaya (Me) Read only"),
            Screen(image: terminal([("# .syncignore", 0x8C9196), ("node_modules/", 0xFFFFFF), (".build/", 0xFFFFFF), ("*.log", 0xFFFFFF)]), spans: [486..<530],
                   text: "# .syncignore\nnode_modules/\n.build/\n*.log"),
            Screen(image: activity, spans: [610..<666], text: "Activity"),
            Screen(image: page("hello.txt", "Arrived from Left Mac 2 seconds ago.", "sync.northwind.dev/folders/projects", [("hello.txt", "2 seconds ago", green), ("budget.numbers", "Yesterday", grey)]),
                   spans: [540..<566], reason: .change, text: "hello.txt\nArrived from Left Mac 2 seconds ago"),
            Screen(image: page("Folders", "Right Mac, after a restart.", "sync.northwind.dev/folders", [("Projects", "Up to date", green), ("Photos", "Up to date", green)]),
                   spans: [727..<768], reason: .marked, text: "Folders\nRight Mac, after a restart\nProjects Up to date"),
            Screen(image: page("Conflicts", "Both versions are kept.", "sync.northwind.dev/conflicts", [("plan.txt", "From Left Mac, kept", green), ("plan (Right Mac).txt", "Saved beside it", 0xF2A417)]),
                   spans: [776..<828], text: "Conflicts\nplan.txt From Left Mac, kept\nplan (Right Mac).txt Saved beside it"),
        ]
    }

    static func phoneScreens() -> [Screen] {
        typealias Draw = SampleMeetings
        func phone(_ heading: String, _ lines: [String], button: String, _ hex: UInt32, alert: String? = nil) -> CGImage {
            canvas(590, 1278, 0xFFFFFF) { context in
                Draw.text("9:41", 26, 52, 60, weight: .semibold, hex: 0x111111, in: context)
                Draw.text(heading, 48, 40, 190, weight: .bold, hex: 0x111111, in: context)
                for (index, line) in lines.enumerated() {
                    Draw.box(40, 240 + CGFloat(index) * 140, 510, 116, 0xF3F4F6, radius: 18, in: context)
                    Draw.text(line, 28, 70, 308 + CGFloat(index) * 140, hex: 0x222222, in: context)
                }
                Draw.box(40, 1_110, 510, 92, hex, radius: 26, in: context)
                Draw.text(button, 30, 70, 1_166, weight: .semibold, hex: 0xFFFFFF, in: context)
                guard let alert else { return }
                Draw.box(60, 480, 470, 210, 0x2A2D31, radius: 28, in: context)
                Draw.text("Something went wrong", 30, 96, 556, weight: .bold, hex: 0xFFFFFF, in: context)
                Draw.text(alert, 25, 96, 616, hex: 0xC8CCD1, in: context)
            }
        }
        let bag = ["Canvas tote   $24", "Enamel mug   $16"]
        return [Screen(image: phone("Your bag", bag, button: "Check Out", 0x111111), spans: [0..<9, 31..<48], text: "Your bag\nCanvas tote $24\nEnamel mug $16\nCheck Out"),
                Screen(image: phone("Payment", ["Card ending 4242", "Total   $40"], button: "Pay $40", 0x2B6CB0), spans: [9..<22], text: "Payment\nCard ending 4242\nTotal $40\nPay $40"),
                Screen(image: phone("Payment", ["Card ending 4242", "Total   $40"], button: "Paying…", 0x8DA9C4), spans: [22..<27], reason: .change, text: "Payment\nPaying…"),
                Screen(image: phone("Payment", ["Card ending 4242", "Total   $40"], button: "Pay $40", 0x2B6CB0, alert: "Error 502. Try again later."), spans: [27..<31], reason: .brief,
                       text: "Something went wrong\nError 502. Try again later.")]
    }

    private static func canvas(_ width: Int, _ height: Int, _ hex: UInt32, _ draw: (CGContext) -> Void) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        SampleMeetings.box(0, 0, CGFloat(width), CGFloat(height), hex, radius: 0, in: context)
        draw(context)
        return context.makeImage()!
    }

    // MARK: Media

    /// A video of still pictures, one frame each, so minutes of it take a moment to write and a few hundred kilobytes.
    static func writeVideo(_ pictures: [(CGImage, Double)], length: Double, to url: URL) async throws {
        let pictures = pictures.sorted { $0.1 < $1.1 }, first = pictures[0].0
        let size = (width: first.width / 2 * 2, height: first.height / 2 * 2)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        for (image, at) in pictures {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                try await Task.sleep(for: .milliseconds(5))
            }
            var buffer: CVPixelBuffer?
            guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { throw CocoaError(.fileWriteUnknown) }
            CVPixelBufferLockBaseAddress(buffer, [])
            CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)?
                .draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(seconds: at, preferredTimescale: 600)) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: length, preferredTimescale: 600))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    static func writeSilence(seconds: Int, to url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1])
        let second = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000)!
        second.frameLength = 16_000
        for _ in 0..<seconds { try file.write(from: second) }
    }
}

/// Questions about the sample meeting and video, and a made-up notes model that answers them. It finds the lines and the
/// voices it cites in what it was sent, as a real one does.
private enum SampleAsk {
    /// `said` is words of each line it rests on; {Name} in the text is a voice.
    typealias Point = (text: String, said: [String])

    static let meeting: [(String, [Point])] = [
        ("Why isn't PDF export in this sprint?", [
            ("PDF still drops page breaks, while the CSV path already works.", ["the PDF one still drops page breaks"]),
            ("{Sam Okafor} suggested shipping CSV on its own, and the release notes will say PDF follows in two weeks.",
             ["ship CSV on its own", "the release notes say CSV now"])]),
        ("Who's fixing it?", [("{Speaker 3} picked up the page-break fix.", ["pick up the page-break fix"])]),
        ("What will the fix cost?", [])]

    static let recording: [(String, [Point])] = [
        ("Why did the folder go grey?", [
            ("For a moment that's normal, while Sync compares the two sides.", ["normal while it compares"]),
            ("When it stays grey, Sync can't read and write the folder. {Maya}'s said “Read only”.", ["Sync needs to read and write", "Mine said Read only"])]),
        ("Does it need a paid plan?", [])]

    /// An answer in many parts, each a question and its answer in one line.
    static let several: (String, [Point]) = ("what did they ask along the way and what were the answers?", [
        ("Do I need an account on the second Mac? Yes, the same one, signed in with the same email.", ["Do I need an account", "The same account, yes"]),
        ("Does it survive a restart? Yes, once it says enabled.", ["And that survives a restart", "It does once it says enabled", "the service should already be running"]),
        ("Are the files safe while the folder is grey? Yes.", ["Nothing is deleted on either side"]),
        ("What happens if we both change the same file? You keep both. The later one stays, and the other is saved next to it with the Mac's name in it.",
         ["What about conflicts", "You keep both"]),
        ("How fast is it? About two seconds.", ["shows up on the right in about two seconds", "quicker than I expected", "On the same network it goes directly"])])

    static let keyPoints: [(text: String, at: Double)] = [
        ("The installer is about 90 megabytes, and the Apple silicon one is marked.", 48), ("Sharing starts in Settings, under Folders.", 226),
        ("Build folders keep both Macs busy for nothing, so leave them out.", 452), ("Away from home it goes through the relay and takes longer.", 570)]

    static func answering(_ points: [Point]) -> NotesModelRunner {
        { request in
            try JSONSerialization.data(withJSONObject: ["answered": !points.isEmpty, "points": points.map { point in
                ["text": voices(point.text, in: request.input), "lines": point.said.map { line(saying: $0, in: request.input) }, "pictures": [Int]()] as [String: Any]
            }])
        }
    }

    /// One line of the notes sharpened, and one added.
    static let rewriting: NotesModelRunner = { request in
        let rows = request.input.components(separatedBy: "<summary>\n").last!.split(separator: "\n")
        let row = rows.firstIndex { $0.contains("Release notes will say CSV now") }! + 1
        return try JSONSerialization.data(withJSONObject: [
            "changes": [["line": row, "text": "Release notes will say CSV now and PDF in two weeks, because PDF still drops page breaks.",
                         "lines": [line(saying: "the release notes say CSV now", in: request.input)], "pictures": [Int]()] as [String: Any]],
            "additions": [["text": voices("Shipping CSV on its own was {Sam Okafor}'s suggestion.", in: request.input),
                           "lines": [line(saying: "ship CSV on its own", in: request.input)], "pictures": [Int]()] as [String: Any]]])
    }

    private static func line(saying words: String, in input: String) -> Int {
        guard let line = input.split(separator: "\n").first(where: { $0.hasPrefix("#") && $0.contains(words) }),
              let number = Int(line.dropFirst().prefix(while: \.isNumber)) else { fatalError("Nobody in the sample says “\(words)”") }
        return number
    }

    private static func voices(_ text: String, in input: String) -> String {
        text.replacing(/{(.+?)}/) { match in
            guard let row = input.split(separator: "\n").first(where: { $0.contains(#/^S\d+: /#) && $0.contains(": \(match.1)") }) else { fatalError("No voice called \(match.1)") }
            return "[\(row.prefix { $0 != ":" })]"
        }
    }
}
