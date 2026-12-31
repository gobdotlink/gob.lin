import AppKit
import GoblinCore
import GoblinEngines
import GoblinMeetings
import ServiceManagement
import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable {
    case search = "Search", history = "History", dictionary = "Dictionary", meetings = "Meetings", recordings = "Recordings", people = "People"
    case insights = "Insights", hoard = "Hoard"
    case general = "General", audio = "Audio", writing = "Writing", meetingRecording = "Meeting Recording"
    case privacy = "Privacy & Data", advanced = "Advanced"
    case profiles = "App Profiles", cleanup = "AI Cleanup", diagnostics = "Diagnostics", about = "About"
    var id: String { rawValue }
    var sidebarItem: Self {
        switch self {
        case .profiles, .cleanup: .writing
        case .diagnostics, .about: .advanced
        default: self
        }
    }

    /// `showPeople`: recordings have voices to know people by too.
    static func sidebar(showMeetings: Bool, showPeople: Bool = false) -> [Self] {
        allCases.filter { $0.sidebarItem == $0 && (showMeetings || ($0 != .meetings && ($0 != .people || showPeople))) }
    }

    var tabs: [Self] {
        switch sidebarItem {
        case .writing: [.writing, .profiles, .cleanup]
        case .advanced: [.advanced, .diagnostics, .about]
        default: []
        }
    }

    var tabTitle: String {
        switch self {
        case .writing: "Dictation"
        case .advanced: "Speech Models"
        default: rawValue
        }
    }

    /// Pages that draw their own toolbar title.
    var ownsToolbar: Bool { [.search, .history, .meetings, .recordings, .hoard].contains(self) }
    var symbol: String {
        switch self {
        case .search: "magnifyingglass"
        case .insights: "chart.bar.xaxis"
        case .hoard: "trophy"
        case .general: "gearshape"
        case .audio: "mic"
        case .advanced: "slider.horizontal.3"
        case .dictionary: "character.book.closed"
        case .writing, .cleanup, .profiles: "textformat"
        case .history: "clock"
        case .privacy: "hand.raised"
        case .meetings: "person.2.wave.2"
        case .recordings: "play.square.stack"
        case .people: "person.crop.circle"
        case .meetingRecording: "headphones"
        case .diagnostics: "stethoscope"
        case .about: "info.circle"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    var speechModels: SpeechModelService? = nil
    /// The About goblin's; it watches the pointer anywhere in the detail pane.
    @State private var eyes = GoblinEyes()

    private var section: SettingsSection { model.settingsSelection ?? .general }

    var body: some View {
        // The sidebar is always there: no toggle, and no collapsing in narrow windows.
        NavigationSplitView(columnVisibility: .constant(.all)) {
            SettingsSidebar(model: model, section: section)
            .safeAreaInset(edge: .bottom, spacing: 0) { StatusFooter(model: model) }
            // The column width alone doesn't hold; the content's own width pins the split item.
            .frame(width: 200)
            .navigationSplitViewColumnWidth(200)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            // The title is a toolbar item, so the toolbar stays and the sidebar runs up behind the traffic
            // lights. The toolbar draws no band, so the case reaches the top of the window.
            Group {
                switch section {
                case .search: LibrarySearchView(model: model)
                case .history: HistoryView(model: model)
                case .meetings: MeetingsView(model: model)
                case .recordings: RecordingsView(model: model)
                case .insights: InsightsView(history: model.history)
                // The Hoard is a gallery, not a form: its shelves take the whole width, so a wider window fits more on each.
                case .hoard: HoardView(hoard: model.hoard, meetings: model.meetings, eyes: eyes)
                default:
                    VStack(spacing: 8) {
                        if !section.tabs.isEmpty {
                            Picker(section.sidebarItem.rawValue, selection: Binding(get: { section }, set: { model.settingsSelection = $0 })) {
                                ForEach(section.tabs) { Text($0.tabTitle).tag($0) }
                            }
                            .labelsHidden().pickerStyle(.segmented).tint(GoblinBrand.moss)
                            .frame(maxWidth: 440).padding(.vertical, 6)
                        }
                        ScrollViewReader { proxy in
                            Form { sectionContents }
                                .formStyle(PlateFormStyle(maxWidth: section == .dictionary ? 920 : 760))
                                .id(section.id)
                                .onChange(of: model.showsRecordingModel, initial: true) { _, shows in
                                    guard shows, section == .advanced else { return }
                                    // Once the page is laid out: in a small window the choice is below the catalog.
                                    DispatchQueue.main.async {
                                        proxy.scrollTo(RecordingModelSection.place, anchor: .center)
                                        model.showsRecordingModel = false
                                    }
                                }
                        }
                    }
                }
            }
                // The Cleanup page opens on the profile asked for, even when it's already showing.
                .id(section.sidebarItem == .writing ? model.cleanupProfileRequest.uuidString : section.sidebarItem.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .contentShape(.rect)
                .onContinuousHover(coordinateSpace: .global, perform: eyes.follow)
                .caseBackground()
                .navigationTitle(section.sidebarItem.rawValue)
                .toolbar(removing: .title)
                .toolbar { if !section.ownsToolbar { ToolbarTitle(title: section.sidebarItem.rawValue) } }
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        }
        // With the toolbar background hidden, scrolled rows would show through the title; the hard
        // edge cuts them off at the toolbar instead.
        .scrollEdgeEffectStyle(.hard, for: .top)
        .frame(minWidth: 970, minHeight: 620)
        .acceptsRecordings(model.recordings) { model.settingsSelection = .recordings }
        .background { Button("Search") { model.settingsSelection = .search }.keyboardShortcut("f", modifiers: [.command, .shift]).opacity(0).accessibilityHidden(true) }
        .defaultAppStorage(model.defaults)
    }

    @ViewBuilder
    private var sectionContents: some View {
        switch section {
        case .general:
            let cleanup = RewriteSettingsStore.load(defaults: model.defaults)
            GeneralSettingsView(model: model, cleanup: cleanup, cleanupProblem: model.commandCleanupProblem(cleanup))
        case .audio: AudioSettingsView(permissions: model.permissions, preview: model.audioPreview, microphones: model.microphones)
        case .advanced:
            if let speechModels { ModelSettingsView(service: speechModels, recordings: model.recordings.speechModel) }
            else { Section { Text("The speech model service is not connected.").foregroundStyle(.secondary) } }
        case .dictionary: DictionarySettingsView(model: model.dictionary, service: speechModels ?? model.speechModels, defaults: model.defaults)
        case .writing, .profiles, .cleanup:
            if section == .writing { DictationLanguageSection(service: model.speechModels) }
            RewriteSettingsView(page: section, defaults: model.defaults, inspectCredentials: model.servicesEnabled,
                                profile: model.cleanupProfileFocus ?? CleanupProfile.everywhereID,
                                onSelect: { model.cleanupProfileFocus = $0 },
                                onSaved: { model.reloadRewriteCredentials(); model.diagnostics.resolve(.settings) },
                                onFailure: { model.showFailure($0) })
            if section == .writing { InsertionPreferences(insertion: model.insertion, hotkeys: model.hotkeys) }
        case .search, .history, .insights, .hoard, .meetings, .recordings: EmptyView()
        case .privacy: PrivacySettingsView(model: model)
        case .meetingRecording: MeetingRecordingSettingsView(meetings: model.meetings,
                                                             meetingsSync: model.meetingsSync, speechModels: model.speechModels,
                                                             openPeople: { model.settingsSelection = .people })
        case .people:
            PeopleSettingsView(meetings: model.meetings, recordings: model.recordings, syncs: model.meetingsSync.isOn, openMeeting: { id in
                model.meetings.focusedMeetingID = id
                model.settingsSelection = .meetings
            }, openRecording: { id in
                model.recordings.focusedID = id
                model.settingsSelection = .recordings
            })
        case .diagnostics: DiagnosticsView(model: model.diagnostics)
        case .about: AboutSettingsView(updates: model.updates, history: model.history, speechModels: model.speechModels, insertion: model.insertion, eyes: eyes)
        }
    }
}

/// The Library shows Meetings by `AppModel.showsMeetings`. Setup stays reachable on every Mac.
struct SettingsSidebar: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var meetings: MeetingsController
    @ObservedObject private var meetingsSync: MeetingsSyncModel
    @ObservedObject private var hoard: HoardModel
    let section: SettingsSection
    @State private var needsNames = 0
    @State private var hasRecordings = false

    init(model: AppModel, section: SettingsSection) {
        self.model = model
        self.section = section
        _meetings = ObservedObject(wrappedValue: model.meetings)
        _meetingsSync = ObservedObject(wrappedValue: model.meetingsSync)
        _hoard = ObservedObject(wrappedValue: model.hoard)
    }

    private var pages: [SettingsSection] {
        SettingsSection.sidebar(showMeetings: model.showsMeetings, showPeople: hasRecordings)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(pages) { item in
                    if item == .search || item == .general {
                        CapsHeader(item == .search ? "Library" : "Settings")
                            .padding(.horizontal, 10).padding(.top, item == .search ? 4 : 16).padding(.bottom, 4)
                            .accessibilityAddTraits(.isHeader)
                    }
                    SidebarRow(title: item.rawValue, selected: item == section.sidebarItem, action: { model.settingsSelection = item }) {
                        Image(systemName: item.symbol)
                    } trailing: {
                        if item == .meetings, needsNames > 0 {
                            HStack(spacing: 4) { StatusLight(state: .waiting); Text(needsNames.formatted()) }
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("\(needsNames) \(needsNames == 1 ? "meeting needs" : "meetings need") names")
                        }
                        // New treasures: a candle dot, never a status light, as nothing needs fixing.
                        if item == .hoard, hoard.unseenCount > 0, section != .hoard {
                            HStack(spacing: 4) { Circle().fill(GoblinBrand.candle).frame(width: 8, height: 8); Text(hoard.unseenCount.formatted()) }
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("\(hoard.unseenCount) new \(hoard.unseenCount == 1 ? "treasure" : "treasures")")
                        }
                    }
                }
            }
            .padding(.horizontal, 10).padding(.top, 4)
        }
        .arrowKeySelection(pages, selection: Binding(get: { section.sidebarItem }, set: { page in
            if let page, page != section.sidebarItem { model.settingsSelection = page }
        }))
        .task(id: meetings.meetings) { await countNeedsNames() }
        .onReceive(model.recordings.$recordings) { if hasRecordings == $0.isEmpty { hasRecordings.toggle() } }
        .onReceive(NotificationCenter.default.publisher(for: .meetingsEdited)) { _ in Task { await countNeedsNames() } }
        .onChange(of: pages) { _, pages in
            if !pages.contains(section.sidebarItem) { model.settingsSelection = .meetingRecording }
            Task { await countNeedsNames() }
        }
        // Meetings can also go while the window is closed, or be opened for a meeting that's gone.
        .onChange(of: section == .meetings && !pages.contains(.meetings), initial: true) { _, gone in
            if gone { model.settingsSelection = .meetingRecording }
        }
    }

    private func countNeedsNames() async {
        guard pages.contains(.meetings) else { needsNames = 0; return }
        needsNames = await meetings.library.store.list().filter { MeetingBadge.badges($0).contains(.needsNames) }.count
    }
}

/// Sidebar foot: what gob.lin is doing, as a light and two short lines.
private struct StatusFooter: View {
    let model: AppModel
    @ObservedObject private var diagnostics: DiagnosticsModel
    @ObservedObject private var speechModels: SpeechModelService

    init(model: AppModel) {
        self.model = model
        _diagnostics = ObservedObject(wrappedValue: model.diagnostics)
        _speechModels = ObservedObject(wrappedValue: model.speechModels)
    }

    var body: some View {
        let status = model.status
        return HStack(alignment: .top, spacing: 9) {
            StatusLight(state: status.light).padding(.top, 4)
            VStack(alignment: .leading, spacing: 1) {
                Text(status.title).font(.status.weight(.medium))
                Text(status.detail).font(.meta).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 12)
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .combine)
    }
}

private struct GeneralSettingsView: View {
    let model: AppModel
    let cleanup: RewriteSettings
    let cleanupProblem: String?
    @ObservedObject private var hotkeys: HotkeyService
    @ObservedObject private var speechModels: SpeechModelService
    @ObservedObject private var permissions: PermissionModel
    @AppStorage("feedbackSoundsEnabled") private var sounds = true
    /// The last status read, so a reopened page shows it straight away.
    @MainActor private static var loginStatus: SMAppService.Status?
    @State private var loginStatus = GeneralSettingsView.loginStatus
    @State private var loginError: String?

    init(model: AppModel, cleanup: RewriteSettings, cleanupProblem: String?) {
        self.model = model
        self.cleanup = cleanup
        self.cleanupProblem = cleanupProblem
        _hotkeys = ObservedObject(wrappedValue: model.hotkeys)
        _speechModels = ObservedObject(wrappedValue: model.speechModels)
        _permissions = ObservedObject(wrappedValue: model.permissions)
    }

    var body: some View {
        Section {
            LabeledContent {
                ShortcutRecorder(service: hotkeys, purpose: .talk)
            } label: {
                Text("Talk Key")
                Text("Hold to dictate. Tap to start or finish hands-free.").rowDetail()
            }
            commandMode
            PasteShortcutRow(hotkeys: hotkeys, insertion: model.insertion)
            LabeledContent("Cancel Dictation") {
                if hotkeys.shortcut.keyCode == 53 { Text("× on the overlay").foregroundStyle(.secondary) } else { KeyCap("esc") }
            }
            LabeledContent {
                KeyCombo(label: MeetingHotkey.Shortcut.menuBar.title).accessibilityLabel("Control Option B")
            } label: {
                Text("Show in Menu Bar")
                Text("Brings my icon back if the notch or other icons hide it.").rowDetail()
            }
            StatusRow(keyLight, Text(keyStatus)) {
                if !permissions.snapshot.ready || permissions.tapFailure != nil {
                    Button("Open Setup…") { permissions.showOnboarding() }
                }
            }
        } header: { CapsHeader("Keyboard Shortcuts") }
        Section {
            Toggle("Open at login", isOn: Binding(get: { loginStatus == .enabled }, set: { value in
                Task { @MainActor in
                    do {
                        if value { try SMAppService.mainApp.register() }
                        else { try await SMAppService.mainApp.unregister() }
                        refreshLoginStatus()
                    } catch { refreshLoginStatus(error: error) }
                }
            })).disabled(!model.servicesEnabled)
            if let loginError {
                StatusRow(.waiting, Text(loginError)) {
                    if loginStatus == .requiresApproval { Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() } }
                }
            }
            Toggle(isOn: $sounds) {
                Text("Click sounds")
                Text("A tick when the mic starts listening, and another when it stops.").rowDetail()
            }
        } header: { CapsHeader("Behaviour") }
        .onAppear { refreshLoginStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshLoginStatus() }
        OverlaySettingsView(overlay: model.overlay, hotkeys: hotkeys)
    }

    private var keyLight: LightState {
        if !permissions.snapshot.ready || hotkeys.secureInput || hotkeys.status == "Waiting for permissions" { return .waiting }
        if hotkeys.status.hasPrefix("Shortcut unavailable") || hotkeys.status.hasPrefix("Choose") { return .problem }
        return .ready
    }

    private var keyStatus: String {
        if permissions.snapshot.microphone != .authorized {
            return permissions.snapshot.accessibility ? "Waiting for Microphone access." : "Waiting for Microphone and Accessibility access."
        }
        if !permissions.snapshot.accessibility { return "Waiting for Accessibility access." }
        guard hotkeys.shortcut == .fn, keyLight == .ready else { return hotkeys.status + "." }
        return hotkeys.status + ". Set the Globe key to Do Nothing in Keyboard settings, so I hear it first."
    }

    private func refreshLoginStatus(error: Error? = nil) {
        Task {
            // A round trip to the service manager: off the main thread, so Settings opens without waiting.
            let status = await Task.detached { SMAppService.mainApp.status }.value
            Self.loginStatus = status
            loginStatus = status
            loginError = status == .requiresApproval ? "Allow gob.lin in Login Items to finish turning this on." : error?.localizedDescription
        }
    }

    private var commandMode: some View {
        let disclosure: String
        if !cleanup.enabled {
            disclosure = "When you use a command, Cleanup gets your full selection and instruction."
        } else if cleanup.provider.runsOnDevice {
            disclosure = "Apple Intelligence uses your full selection and command on this Mac."
        } else {
            disclosure = "I send your full selection and command to \(cleanup.providerDisplayName)."
        }
        return Group {
            LabeledContent {
                ShortcutRecorder(service: hotkeys, purpose: .command)
            } label: {
                Text("Command Mode")
                Text("Select text. Hold to speak or tap to start and stop.").rowDetail()
                Text(disclosure).rowDetail()
                Text("Try “Make it shorter.” Keep the selection to replace it, or click another field before you finish. Press Esc to cancel.")
                Text("The full selection goes to Cleanup even when “Send text near the cursor” is off.")
                Text("If I can’t safely send Paste, I save the result and source app in History → Commands on this Mac. If saving is off or fails, use Copy Command Result in the menu bar. If I send Paste but can’t confirm it, check the field before trying again.")
            }
            if hotkeys.commandShortcut != nil { commandStatus(cleanup) }
        }
    }

    @ViewBuilder private func commandStatus(_ cleanup: RewriteSettings) -> some View {
        if let conflict = hotkeys.commandLayoutConflict {
            StatusRow(.waiting, Text(conflict))
        } else if !cleanup.enabled {
            StatusRow(.waiting, Text("Turn on AI cleanup to use Command Mode.")) {
                Button("Cleanup Settings…") { model.openSettings(.cleanup) }
            }
        } else if !permissions.snapshot.ready || permissions.tapFailure != nil {
            // The shared setup action at the bottom of the shortcuts group covers both bindings.
            EmptyView()
        } else if hotkeys.secureInput {
            StatusRow(.waiting, Text("Command Mode pauses while Secure Input is on."))
        } else if !hotkeys.tapReady {
            StatusRow(.waiting, Text("I’m getting the shortcut ready."))
        } else if let problem = cleanupProblem {
            StatusRow(.waiting, Text(problem)) {
                Button("Cleanup Settings…") { model.openSettings(.cleanup) }
            }
        } else {
            switch speechModels.state {
            case .notPrepared, .failed, .cancelled, .stopped:
                StatusRow(.waiting, Text("I need a speech model to hear commands.")) {
                    Button("Model Settings…") { model.openSettings(.advanced) }
                }
            case .unloaded where speechModels.pendingModel != nil:
                StatusRow(.waiting, Text("I’m switching speech models."))
            case .preparing, .cancelling, .unloading:
                StatusRow(.waiting, Text("I’m getting the speech model ready."))
            case .ready, .unloaded:
                EmptyView()
            }
        }
    }
}

private struct PasteShortcutRow: View {
    let hotkeys: HotkeyService
    @ObservedObject var insertion: TextInsertionService

    var body: some View {
        LabeledContent { ShortcutRecorder(service: hotkeys, purpose: .paste) } label: {
            Text("Paste Last Dictation")
            if insertion.shortcutFailure != nil {
                Text("Shortcut unavailable. Choose another or use the menu bar.").rowDetail()
            } else {
                Text("Tap to paste the last dictation. Hold in a text field in another app to browse History.").rowDetail()
                Text("To view or copy a saved result without a text field, open History → Commands.")
            }
        }
    }
}

private struct InsertionPreferences: View {
    @ObservedObject var insertion: TextInsertionService
    let hotkeys: HotkeyService

    var body: some View {
        Section {
            LabeledContent {
                Picker("Insert dictation into", selection: $insertion.destination) {
                    Text("Current text field").tag(DictationDestination.currentField)
                    Text("Where I started").tag(DictationDestination.originalField)
                }
                .pickerStyle(.menu).labelsHidden().fixedSize()
            } label: {
                Text("Insert dictation into")
                Text(insertion.destination == .currentField ? "Wherever your cursor is when the text is ready."
                                                            : "Where you started, even if you switch apps.").rowDetail()
                if insertion.destination == .originalField { Text("If it can't land there, the text stays ready to paste.") }
            }
            Toggle(isOn: $insertion.trailingSpace) {
                Text("Add a space after each take")
                Text("So the next take doesn't run into this one.")
            }
            PasteShortcutRow(hotkeys: hotkeys, insertion: insertion)
            StatusRow(insertionLight, Text(insertion.status))
            if insertion.hasRecoveryClipboard {
                StatusRow(.waiting, Text("I kept a copy of your previous clipboard.")) {
                    Button("Restore Previous Clipboard") { insertion.restorePreviousClipboard() }.disabled(insertion.busy)
                }
            }
        } header: { CapsHeader("Typing it in") }
    }

    private var insertionLight: LightState {
        if case .failure = insertion.outcome { return .waiting }
        return .ready
    }

}

private struct PrivacySettingsView: View {
    let model: AppModel
    @ObservedObject private var insertion: TextInsertionService
    @ObservedObject private var permissions: PermissionModel
    @ObservedObject private var dictionary: DictionaryModel
    @AppStorage(RewriteSettingsStore.preferenceKey) private var savedSettings = Data()
    @AppStorage(CleanupProfiles.preferenceKey) private var savedProfiles = Data()
    @ObservedObject private var historySync: HistorySyncModel
    @ObservedObject private var meetingsSync: MeetingsSyncModel
    @ObservedObject private var history: HistoryModel
    @ObservedObject private var meetings: MeetingsController
    @ObservedObject private var notes: MeetingNotesModel
    @State private var showingRetention = false

    init(model: AppModel) {
        self.model = model
        _insertion = ObservedObject(wrappedValue: model.insertion)
        _permissions = ObservedObject(wrappedValue: model.permissions)
        _dictionary = ObservedObject(wrappedValue: model.dictionary)
        _historySync = ObservedObject(wrappedValue: model.historySync)
        _meetingsSync = ObservedObject(wrappedValue: model.meetingsSync)
        _history = ObservedObject(wrappedValue: model.history)
        _meetings = ObservedObject(wrappedValue: model.meetings)
        _notes = ObservedObject(wrappedValue: model.meetings.notes)
    }

    var body: some View {
        Section {
            StatusRow(permissions.snapshot.ready ? .ready : .waiting,
                      Text(permissions.snapshot.ready ? "Microphone and Accessibility are on." : "Dictation needs Microphone and Accessibility.")) {
                Button("Open Setup…") { permissions.showOnboarding() }
            }
        } header: { CapsHeader("Permissions") }
        Section {
            LabeledContent {
                Button("Change…") { showingRetention = true }
                    .accessibilityLabel("Change history retention")
            } label: {
                Text("Dictations, audio and command results")
                Text(history.retentionSummary).rowDetail()
            }
            Toggle(isOn: $insertion.watchEdits) {
                Text("Watch edits after paste")
                Text("Saves corrections you make within 30 seconds in History.").rowDetail()
                Text("I watch for 30 seconds. Password fields and password managers are never watched.")
            }
        } header: { CapsHeader("History") }
        .sheet(isPresented: $showingRetention) { HistoryRetentionView(model: history) }
        Section {
            let settings = (try? JSONDecoder().decode(RewriteSettings.self, from: savedSettings)) ?? RewriteSettingsStore.load(defaults: model.defaults)
            let profiles = (try? JSONDecoder().decode(CleanupProfiles.self, from: savedProfiles)) ?? model.profileRouter.profiles
            LabeledContent {
                Button("AI Cleanup…") { model.settingsSelection = .cleanup }
            } label: {
                Text("Dictation text")
                Text(settings.enabled ? settings.cleanupDisclosure : "AI cleanup is off. Speech recognition runs on this Mac.").rowDetail()
            }
            if profiles.sortsApps {
                LabeledContent {
                    Button("App Profiles…") { model.settingsSelection = .profiles }
                } label: {
                    Text("Automatic app sorting")
                    Text(sortingSummary(profiles)).rowDetail()
                }
            }
            LabeledContent {
                Button("Meeting Recording…") { model.settingsSelection = .meetingRecording }
            } label: {
                Text("Meetings")
                Text(meetingSummary).rowDetail()
            }
        } header: { CapsHeader("Processing and sharing") }
        if dictionary.canSync || historySync.isAvailable || meetingsSync.isAvailable {
            Section {
                if dictionary.canSync {
                    Toggle(isOn: $dictionary.syncsWithICloud) {
                        Text("Sync Dictionary")
                        Text("Shares your dictionary with your other devices.").rowDetail()
                        Text("I keep your dictionary in your own iCloud. Your recordings and settings stay on this Mac.")
                    }
                    if let error = dictionary.syncError { StatusRow(.problem, Text("I couldn't sync your dictionary: \(error)")) }
                }
                if historySync.isAvailable {
                    Toggle(isOn: Binding(get: { historySync.isOn }, set: { on in Task { await historySync.setOn(on) } })) {
                        Text("Sync History")
                        Text("Your dictations' text and stars, and the Hoard, in your own iCloud. Recordings stay here.").rowDetail()
                        Text("Keep trims only this Mac. Deleting a dictation deletes it on every device. Each dictation names the device that made it. The Hoard shares the treasures you've found, when you found them and each shelf's count. Turning this off leaves the copies in iCloud.")
                    }
                    historySyncStatus
                }
                if meetingsSync.isAvailable {
                    Toggle(isOn: Binding(get: { meetingsSync.isOn }, set: { on in Task { await meetingsSync.setOn(on) } })) {
                        Text("Sync Meetings")
                        Text("Sync transcripts, notes and People voiceprints (yours, named, and automatically identified) to iCloud. Recordings stay here.").rowDetail()
                        Text("Deleting a meeting deletes it on every device. Shared screens and unidentified speakers' local voiceprints stay on the Mac that kept them; People voiceprints sync only while Remember voices is on. Turning this off leaves the copy in iCloud.")
                    }
                    meetingsSyncStatus
                }
            } header: { CapsHeader("iCloud") }
        }
    }

    private func sortingSummary(_ profiles: CleanupProfiles) -> String {
        guard profiles.profiles.count > 1 else { return "Sorting is paused until you add another profile." }
        guard let sorter = model.profileRouter.sorter(profiles)?.sorter else {
            return "Sorting is on, but no sorting model is available."
        }
        if sorter == .appleIntelligence { return "Apple Intelligence sorts apps on this Mac." }
        let titles = profiles.sortsBrowserTabs ? " and browser window titles" : ""
        return "\(sorter.title) receives app names, app IDs, profile descriptions\(titles)."
    }

    private var meetingSummary: String {
        let audio = meetings.audioRetention == .forever ? "I keep meeting audio until you delete it."
            : "I delete meeting audio after \(meetings.audioRetention.phrase), unless you keep a meeting's audio forever."
        guard meetings.enabled else { return "Recording is off on this Mac." + (meetings.setupFinished || meetings.hasMeetings ? " \(audio)" : "") }
        var parts = [audio]
        if meetings.rememberVoices { parts.append(meetingsSync.isOn ? "Voiceprints in People, including yours, sync to iCloud." : "Voiceprints stay on this Mac.") }
        if notes.afterEachCall {
            if notes.consented, notes.paused == nil, let recipient = notes.notesRecipient {
                let detail = notes.settings.map { notes.choice == .automatic ? " (currently \($0.tool.company))" : "" }
                    ?? " when a model is available"
                parts.append("Automatic notes send \(MeetingNotesModel.notesInputs) to \(recipient)\(detail).")
            } else {
                parts.append("Automatic notes are paused" + (notes.paused == nil ? "." : ", as Meeting Recording › Notes explains."))
            }
        }
        return parts.joined(separator: " ")
    }

    @ViewBuilder private var historySyncStatus: some View {
        switch historySync.status {
        case .off: EmptyView()
        case .syncing: StatusRow(.ready, Text("I'm syncing History with your iCloud."))
        case .waitingForAccount:
            StatusRow(.waiting, Text("I'm waiting for iCloud. Nothing leaves this Mac until it's back.")) {
                // Undocumented, but the address System Settings answers to for its iCloud page.
                Button("Open iCloud Settings…") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.systempreferences.AppleIDSettings?iCloud")!)
                }
            }
        case .iCloudFull:
            StatusRow(.waiting, Text("Your iCloud is full, so I've stopped sending dictations. They're safe here.")) {
                Button("Try Again") { historySync.syncNow() }
            }
        case .needsUpdate:
            StatusRow(.waiting, Text("Some dictations come from a newer gob.lin, so I'm leaving them out until you update.")) {
                // The check's result shows on About.
                Button("Check for Updates…") { model.settingsSelection = .about; model.updates.check() }
            }
        case .purged:
            StatusRow(.off, Text("Your gob.lin data was deleted from iCloud, so I turned History sync off. Everything on this Mac stayed."))
        case .differentAccount:
            StatusRow(.off, Text("A different iCloud account signed in, so I turned History sync off. This Mac's dictations stayed."))
        }
    }

    @ViewBuilder private var meetingsSyncStatus: some View {
        switch meetingsSync.status {
        case .off: EmptyView()
        case .syncing: StatusRow(.ready, Text("I'm syncing Meetings with your iCloud."))
        case .waitingForAccount:
            StatusRow(.waiting, Text("I'm waiting for iCloud. No meeting leaves this Mac until it's back.")) {
                // One button fixes both: History's row, just above, has it when History waits too.
                if historySync.status != .waitingForAccount {
                    Button("Open iCloud Settings…") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.systempreferences.AppleIDSettings?iCloud")!)
                    }
                }
            }
        case .iCloudFull:
            StatusRow(.waiting, Text("Your iCloud is full, so I've stopped sending meetings. They're safe here.")) {
                if historySync.status != .iCloudFull { Button("Try Again") { historySync.syncNow() } }
            }
        case .needsUpdate:
            StatusRow(.waiting, Text("Some meetings come from a newer gob.lin, so I'm leaving them out until you update.")) {
                Button("Check for Updates…") { model.settingsSelection = .about; model.updates.check() }
            }
        case .purged:
            StatusRow(.off, Text("Your gob.lin data was deleted from iCloud, so I turned Meetings sync off. Everything on this Mac stayed."))
        case .differentAccount:
            StatusRow(.off, Text("A different iCloud account signed in, so I turned Meetings sync off. This Mac's recordings stayed."))
        }
    }

}

private struct AboutSettingsView: View {
    @ObservedObject var updates: UpdateChecker
    @ObservedObject var history: HistoryModel
    @ObservedObject var speechModels: SpeechModelService
    let insertion: TextInsertionService
    let eyes: GoblinEyes
    @State private var totalWords: Int?
    @State private var modelSize: String?

    var body: some View {
        Section {
            VStack(spacing: 0) {
                GazingGoblin(eyes: eyes, scale: 2)
                GoblinWordmark(size: 48).padding(.top, 10)
                Text(versionLine).font(.status).foregroundStyle(.secondary).monospacedDigit()
                    .textSelection(.enabled).padding(.top, 8)
                GoblinTagline(size: 22, cursor: true).padding(.top, 14)
            }
            .frame(maxWidth: .infinity).padding(.top, 4)
        }
        .containerValue(\.plateless, true)
        // One column, like every other page: the lore and its numbers, then the specs as plain rows.
        Section {
            Text("Lives in your menu bar. Hold to speak or tap to start and stop. Turns speech into text on this Mac, and only sends text out if you turn on Cleanup. Has strong opinions about “um”.")
                .lineSpacing(2).fixedSize(horizontal: false, vertical: true).padding(.vertical, 3)
            HStack(alignment: .top) {
                stat(totalWords.map { $0.formatted() } ?? "—", "words yapped")
                stat(history.counts.total.formatted(), "dictations")
                stat("0 s", "audio uploaded")
            }
            .padding(.vertical, 3)
            .task(id: history.revision) { totalWords = try? await history.store?.insights().totalWords }
            .task(id: speechModels.selectedModel.id) {
                // Recordings may keep files beside Nano's.
                let directory = speechModels.selectedModel == SpeechModelCatalog.cohereNano
                    ? speechModels.directory.appendingPathComponent(SpeechModelCatalog.cohereNanoWeights) : speechModels.directory
                modelSize = await Task.detached(priority: .utility) { Self.measure(directory) }.value
            }
        }
        Section {
            spec("Recognition", "\(speechModels.selectedModel.name), on this Mac")
            spec("Runs on", speechModels.selectedModel.kind == .cohere ? "Metal" : "Core ML")
            spec("Model size", modelSize ?? "—")
            spec("Languages", languages)
            spec("Network", "Not needed. Cleanup is opt-in.")
        }
        Section {
            HStack(spacing: 8) {
                Button("Check for Updates…") { updates.check() }.disabled(updates.isBusy)
                Menu("Licences") {
                    if let directory = GoblinBrand.assetDirectory {
                        Button("gob.lin · Apache License 2.0") { NSWorkspace.shared.open(directory.appendingPathComponent("Apache-LICENSE.txt")) }
                        Button("Third-Party Notices") { NSWorkspace.shared.open(directory.appendingPathComponent("Third-party-notices.md")) }
                        Button("Workbench · SIL Open Font License 1.1") { NSWorkspace.shared.open(directory.appendingPathComponent("Workbench-OFL.txt")) }
                        Button("VT323 · SIL Open Font License 1.1") { NSWorkspace.shared.open(directory.appendingPathComponent("VT323-OFL.txt")) }
                        Button("Press Start 2P · SIL Open Font License 1.1") { NSWorkspace.shared.open(directory.appendingPathComponent("PressStart2P-OFL.txt")) }
                    }
                }
                .menuIndicator(.hidden).fixedSize()
                Button("Data Folder", systemImage: "folder") {
                    if let folder = try? HistoryStore.defaultDirectory() { NSWorkspace.shared.open(folder) }
                }
                Spacer()
                Text("Apache 2.0 · fonts under OFL 1.1").font(.meta).foregroundStyle(.secondary)
            }
            .padding(.top, 2)
        }
        .containerValue(\.plateless, true)
        // Only when there's something to do: an update to install, a failure, or a token to save.
        UpdateSettingsView(updates: updates, insertion: insertion)
    }

    private var versionLine: String {
        let version = "Version \(updates.currentVersion)"
        switch updates.phase {
        case .upToDate: return version + " · up to date"
        case .checking: return version + " · checking…"
        case .available(let next): return version + " · v\(next) is out"
        default: return version
        }
    }

    private func spec(_ label: String, _ value: String) -> some View {
        LabeledContent(label) { Text(value).foregroundStyle(.secondary).monospacedDigit() }
    }

    private var languages: String {
        let codes = speechModels.selectedModel.capabilities.languageCodes
        guard codes.count == 1 else { return "\(codes.count) languages" }
        return Locale.current.localizedString(forLanguageCode: codes[0]) ?? codes[0]
    }

    /// The selected model's size on disk, measured rather than quoted.
    nonisolated private static func measure(_ directory: URL) -> String? {
        guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return nil }
        var bytes: Int64 = 0
        while let file = files.nextObject() as? URL {
            bytes += Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
        return bytes > 0 ? "≈ " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) : nil
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.reading.weight(.semibold)).monospacedDigit()
            Text(label).font(.meta).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
