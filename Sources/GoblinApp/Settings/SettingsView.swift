import AppKit
import GoblinCore
import GoblinEngines
import GoblinMeetings
import ServiceManagement
import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable {
    case insights = "Insights", hoard = "Hoard", history = "History", meetings = "Meetings", people = "People"
    case general = "General", audio = "Audio", model = "Model", dictionary = "Dictionary"
    case cleanup = "Cleanup", meetingRecording = "Meeting Recording", overlay = "Overlay", diagnostics = "Diagnostics", about = "About"
    var id: String { rawValue }
    /// Pages that show only while Meetings is on. Meetings and People show while Sync Meetings is on too.
    var needsMeetings: Bool { self == .meetings || self == .people || self == .meetingRecording }
    /// Pages that draw their own toolbar title (a list beside a detail).
    var ownsToolbar: Bool { self == .history || self == .meetings }
    var symbol: String {
        switch self {
        case .insights: "chart.bar.xaxis"
        case .hoard: "trophy"
        case .general: "gearshape"
        case .audio: "mic"
        case .model: "cpu"
        case .dictionary: "character.book.closed"
        case .cleanup: "wand.and.stars"
        case .history: "clock"
        case .overlay: "rectangle.bottomhalf.inset.filled"
        case .meetings: "person.2.wave.2"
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
                case .history: HistoryView(model: model)
                case .meetings: MeetingsView(model: model)
                case .insights: InsightsView(history: model.history)
                // The Hoard is a gallery, not a form: its shelves take the whole width, so a wider window fits more on each.
                case .hoard: HoardView(hoard: model.hoard, meetings: model.meetings, eyes: eyes)
                default:
                    Form { sectionContents }
                        .formStyle(PlateFormStyle(maxWidth: section == .dictionary ? 920 : 760))
                }
            }
                // The Cleanup page opens on the profile asked for, even when it's already showing.
                .id(section == .cleanup ? section.rawValue + model.cleanupProfileRequest.uuidString : section.rawValue)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .contentShape(.rect)
                .onContinuousHover(coordinateSpace: .global, perform: eyes.follow)
                .caseBackground()
                .navigationTitle(section.rawValue)
                .toolbar(removing: .title)
                .toolbar { if !section.ownsToolbar { ToolbarTitle(title: section.rawValue) } }
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        }
        // With the toolbar background hidden, scrolled rows would show through the title; the hard
        // edge cuts them off at the toolbar instead.
        .scrollEdgeEffectStyle(.hard, for: .top)
        .frame(minWidth: 970, minHeight: 620)
        .defaultAppStorage(model.defaults)
    }

    @ViewBuilder
    private var sectionContents: some View {
        switch section {
        case .general:
            let cleanup = RewriteSettingsStore.load(defaults: model.defaults)
            GeneralSettingsView(model: model, cleanup: cleanup, cleanupProblem: model.commandCleanupProblem(cleanup))
        case .audio: AudioSettingsView(permissions: model.permissions, preview: model.audioPreview, microphones: model.microphones)
        case .model:
            if let speechModels { ModelSettingsView(service: speechModels) }
            else { Section { Text("The speech model service is not connected.").foregroundStyle(.secondary) } }
        case .dictionary: DictionarySettingsView(model: model.dictionary, service: speechModels ?? model.speechModels, defaults: model.defaults)
        case .cleanup: RewriteSettingsView(defaults: model.defaults, inspectCredentials: model.servicesEnabled,
                                           profile: model.cleanupProfileFocus ?? CleanupProfile.everywhereID,
                                           onSaved: { model.reloadRewriteCredentials(); model.diagnostics.resolve(.settings) },
                                           onFailure: { model.showFailure($0) })
        case .history, .insights, .hoard, .meetings: EmptyView()
        case .overlay: OverlaySettingsView(overlay: model.overlay)
        case .meetingRecording: MeetingRecordingSettingsView(meetings: model.meetings, syncs: model.meetingsSync.isOn,
                                                             openPeople: { model.settingsSelection = .people })
        case .people:
            PeopleSettingsView(meetings: model.meetings, syncs: model.meetingsSync.isOn, openMeeting: { id in
                model.meetings.focusedMeetingID = id
                model.settingsSelection = .meetings
            })
        case .diagnostics: DiagnosticsView(model: model.diagnostics)
        case .about: AboutSettingsView(updates: model.updates, history: model.history, speechModels: model.speechModels, insertion: model.insertion, eyes: eyes)
        }
    }
}

/// The page list. Meetings, People and Meeting Recording show while Meetings is on. Meetings and People also show
/// while Sync Meetings is on, so meetings recorded on another device can be read on a Mac that records none.
/// Meetings counts the meetings that still need names.
private struct SettingsSidebar: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var meetings: MeetingsController
    @ObservedObject private var meetingsSync: MeetingsSyncModel
    @ObservedObject private var hoard: HoardModel
    let section: SettingsSection
    @State private var needsNames = 0

    init(model: AppModel, section: SettingsSection) {
        self.model = model
        self.section = section
        _meetings = ObservedObject(wrappedValue: model.meetings)
        _meetingsSync = ObservedObject(wrappedValue: model.meetingsSync)
        _hoard = ObservedObject(wrappedValue: model.hoard)
    }

    private var pages: [SettingsSection] {
        SettingsSection.allCases.filter { !$0.needsMeetings || meetings.enabled || (meetingsSync.isOn && $0 != .meetingRecording) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(pages) { item in
                    if item == .general { Divider().padding(.vertical, 10).padding(.horizontal, 6) }
                    SidebarRow(title: item.rawValue, selected: item == section, action: { model.settingsSelection = item }) {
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
        .arrowKeySelection(pages, selection: $model.settingsSelection)
        .task(id: meetings.meetings) { await countNeedsNames() }
        .onReceive(NotificationCenter.default.publisher(for: .meetingsEdited)) { _ in Task { await countNeedsNames() } }
        .onChange(of: pages) { _, pages in
            if !pages.contains(section) { model.settingsSelection = .general }
            Task { await countNeedsNames() }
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
    @ObservedObject private var insertion: TextInsertionService
    @ObservedObject private var permissions: PermissionModel
    @ObservedObject private var dictionary: DictionaryModel
    @ObservedObject private var historySync: HistorySyncModel
    @ObservedObject private var meetingsSync: MeetingsSyncModel
    @AppStorage("feedbackSoundsEnabled") private var sounds = true
    @AppStorage("audio.pauseMediaWhileDictating") private var pauseMedia = false
    @AppStorage("audio.muteWhileDictating") private var muteAudio = false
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
        _insertion = ObservedObject(wrappedValue: model.insertion)
        _permissions = ObservedObject(wrappedValue: model.permissions)
        _dictionary = ObservedObject(wrappedValue: model.dictionary)
        _historySync = ObservedObject(wrappedValue: model.historySync)
        _meetingsSync = ObservedObject(wrappedValue: model.meetingsSync)
    }

    var body: some View {
        Section {
            // Three or more caps get their own row instead of squeezing the text.
            let stacked = hotkeys.shortcut.keys.count > 2
            VStack(alignment: .leading, spacing: 14) {
                if stacked { TalkKeyCaps(shortcut: hotkeys.shortcut, light: keyLight) }
                HStack(spacing: 16) {
                    if !stacked { TalkKeyCaps(shortcut: hotkeys.shortcut, light: keyLight) }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(hotkeys.shortcut.title).font(.cardTitle)
                        Text("Hold to talk, let go to type. Tap once to keep listening hands-free, and tap again to finish.")
                            .font(.status).foregroundStyle(GoblinBrand.plateDetail).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 12)
                    ShortcutRecorder(service: hotkeys, showsCurrent: false)
                }
            }
            .padding(.vertical, 6)
            LabeledContent("Quick picks") {
                Picker("Quick picks", selection: Binding(get: { hotkeys.shortcut }, set: { hotkeys.setShortcut($0) })) {
                    Text("fn / Globe").tag(HotkeyShortcut.fn)
                    Text("Right ⌥").tag(HotkeyShortcut.rightOption)
                    Text("⌥ Space").tag(HotkeyShortcut.optionSpace)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().tint(GoblinBrand.moss)
                .disabled(hotkeys.recorderActive)
            }
            LabeledContent("Cancel a take") {
                if hotkeys.shortcut.keyCode == 53 { Text("× on the overlay").foregroundStyle(.secondary) } else { KeyCap("esc") }
            }
            StatusRow(keyLight, Text(keyStatus))
        } header: { CapsHeader("Talk key") }
        commandMode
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
            Toggle(isOn: $insertion.trailingSpace) {
                Text("Add a space after each take")
                Text("So the next take doesn't run into this one.")
            }
            Toggle(isOn: $insertion.watchEdits) {
                Text("Watch edits after paste")
                Text("Shows what you changed in History.").rowDetail()
                Text("I watch for 30 seconds. Password fields and password managers are never watched.")
            }
        } header: { CapsHeader("Behaviour") }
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
                        Text("Your meetings' transcripts, notes and named voices, in your own iCloud. Recordings stay here.").rowDetail()
                        Text("Deleting a meeting deletes it on every device. Shared screens stay on the Mac that kept them, and voices sync only while Remember voices is on. Turning this off leaves the copy in iCloud.")
                    }
                    meetingsSyncStatus
                }
            } header: { CapsHeader("iCloud") }
        }
        Section {
            Toggle(isOn: $pauseMedia) {
                Text("Pause current media")
                Text("Pauses what's playing, then resumes it.").rowDetail()
                Text("Only the player macOS controls is paused; others keep playing. It stays paused if you changed playback meanwhile.")
            }
            Toggle(isOn: $muteAudio) {
                Text("Mute audio")
                Text("Silences the sound; music and videos keep running.").rowDetail()
                Text("Sound comes back when you finish. Anything already muted stays muted.")
            }
        } header: { CapsHeader("Reduce audio while dictating") } footer: {
            Text("Use either, or both. Some external audio devices can't be muted.")
        }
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
            LabeledContent { KeyCombo(label: "⌥⇧⌘V") } label: {
                Text("Paste last dictation again")
                Text("Click into a text field, then press the shortcut.")
            }
            StatusRow(insertionLight, Text(insertion.status))
            if insertion.hasRecoveryClipboard {
                StatusRow(.waiting, Text("I kept a copy of your previous clipboard.")) {
                    Button("Restore Previous Clipboard") { insertion.restorePreviousClipboard() }.disabled(insertion.busy)
                }
            }
            StatusRow(permissions.snapshot.ready ? .ready : .waiting,
                      Text("**Permissions** · Microphone, Accessibility")) {
                Button("Open Setup…") { permissions.showOnboarding() }
            }
        } header: { CapsHeader("Typing it in") }
        .onAppear { refreshLoginStatus() }
        MeetingsGeneralSection(model: model)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshLoginStatus() }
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
        return Section {
            LabeledContent {
                ShortcutRecorder(service: hotkeys, command: true)
            } label: {
                Text("Edit Selected Text")
                Text(disclosure).rowDetail()
                Text("Try “Remove every space”, “Translate to German” or “Insert a poem between every word”.")
                Text("I replace the selection when you let go. Press Esc to cancel, or use Undo in your app after the edit.")
                Text("This includes the full selection even with “Send text near the cursor” off. Commands stay out of History.")
            }
            commandStatus(cleanup)
        } header: { CapsHeader("Command Mode") } footer: {
            Text("Select text, hold the shortcut and say “Make it rhyme.” Let go to apply.")
                .foregroundStyle(GoblinBrand.plateDetail)
        }
        .containerValue(\.footerShown, true)
    }

    @ViewBuilder private func commandStatus(_ cleanup: RewriteSettings) -> some View {
        let assigned = hotkeys.commandShortcut != nil
        if let conflict = hotkeys.commandLayoutConflict {
            StatusRow(.waiting, Text(conflict))
        } else if !cleanup.enabled {
            StatusRow(assigned ? .waiting : .off, Text("Turn on AI cleanup to use Command Mode.")) {
                Button("Cleanup Settings…") { model.openSettings(.cleanup) }
            }
        } else if !assigned {
            StatusRow(.off, Text("Off. Set a shortcut to turn on Command Mode."))
        } else if !permissions.snapshot.ready || permissions.tapFailure != nil {
            let message = switch (permissions.snapshot.isGranted(.microphone), permissions.snapshot.accessibility) {
            case (false, false): "I need Microphone and Accessibility access to edit text."
            case (false, true): "I need Microphone access to hear commands."
            case (true, false): "I need Accessibility access to edit selected text."
            case (true, true): "I can’t detect the shortcut. Check Accessibility access."
            }
            StatusRow(.waiting, Text(message)) {
                Button("Open Setup…") { permissions.showOnboarding() }
            }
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
                    Button("Model Settings…") { model.openSettings(.model) }
                }
            case .unloaded where speechModels.pendingModel != nil:
                StatusRow(.waiting, Text("I’m switching speech models."))
            case .preparing, .cancelling, .unloading:
                StatusRow(.waiting, Text("I’m getting the speech model ready."))
            case .ready, .unloaded:
                StatusRow(.ready, Text("Ready to edit selected text."))
            }
        }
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

    private var keyLight: LightState {
        if hotkeys.secureInput || hotkeys.status == "Waiting for permissions" { return .waiting }
        if hotkeys.status.hasPrefix("Shortcut unavailable") || hotkeys.status.hasPrefix("Choose") { return .problem }
        return .ready
    }

    private var keyStatus: String {
        guard hotkeys.shortcut == .fn, keyLight == .ready else { return hotkeys.status + "." }
        return hotkeys.status + ". Set the Globe key to Do Nothing in Keyboard settings, so I hear it first."
    }

    private var insertionLight: LightState {
        if case .failure = insertion.outcome { return .waiting }
        return .ready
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
            Text("Lives in your menu bar. Listens only while you hold the key. Turns speech into text on this Mac, and only sends text out if you turn on Cleanup. Has strong opinions about “um”.")
                .lineSpacing(2).fixedSize(horizontal: false, vertical: true).padding(.vertical, 3)
            HStack(alignment: .top) {
                stat(totalWords.map { $0.formatted() } ?? "—", "words yapped")
                stat(history.counts.total.formatted(), "dictations")
                stat("0 s", "audio uploaded")
            }
            .padding(.vertical, 3)
            .task(id: history.revision) { totalWords = try? await history.store?.insights().totalWords }
            .task(id: speechModels.selectedModel.id) {
                let directory = speechModels.directory
                modelSize = await Task.detached(priority: .utility) { Self.measure(directory) }.value
            }
        }
        Section {
            spec("Recognition", "\(speechModels.selectedModel.name), on this Mac")
            spec("Runs on", "Core ML")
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
