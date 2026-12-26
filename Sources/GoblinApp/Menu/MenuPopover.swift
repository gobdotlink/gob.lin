import AppKit
import GoblinCore
import GoblinMeetings
import SwiftUI

/// The popover behind the menu-bar icon: everything used daily, one click deep.
/// Top to bottom: what's happening, what you said, what you recorded, then the settings.
/// Each module observes only the models it shows, so a meter tick or a hovered row redraws
/// that module rather than the whole popover.
struct MenuPopover: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var eyes = GoblinEyes()
    /// The height of whatever is up between the header and the lists: problems, an update, a meeting.
    @State private var above: CGFloat = 0
    /// The most the screen it's on has room for.
    @State private var height = MenuPopover.screenHeight
    @State private var scroll = ScrollPosition(edge: .top)

    /// Between the menu bar and the Dock, less a gap, so a full panel never runs into the Dock.
    private static var screenHeight: CGFloat { (NSScreen.main?.visibleFrame.height ?? 1_000) - 8 }

    var body: some View {
        VStack(spacing: 0) {
            PopoverHeader(model: model, eyes: eyes).padding(.horizontal, 8)
            // As tall as what's in it. When that's more than the screen has, this scrolls between the header and Settings.
            ScrollView {
                VStack(spacing: 8) {
                    VStack(spacing: 8) {
                        // In the header's place, so that what's up gets its gap and nothing leaves none.
                        Color.clear.frame(height: 0)
                        PopoverNotices(model: model)
                        PopoverMeeting(meetings: model.meetings)
                        PopoverReadyMeeting(model: model)
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { above = $0 }
                    PopoverLists(model: model, height: height - PopoverRows.header - above)
                    VStack(spacing: 2) {
                        PopoverMicrophone(preview: model.audioPreview, microphones: model.microphones) { dismiss.then { model.openSettings(.audio) } }
                        PopoverCleanup(model: model)
                        PopoverProfile(model: model)
                    }
                    .padding(.horizontal, PopoverModule.inset - PopoverModule.bleed).padding(.vertical, 6)
                    .moduleBackground(padded: false)
                }
                .padding(.horizontal, 8)
            }
            .scrollPosition($scroll).scrollBounceBehavior(.basedOnSize).scrollIndicatorsFlash(onAppear: true)
            .frame(maxHeight: height - PopoverRows.pinned).fixedSize(horizontal: false, vertical: true)
            PopoverFooter(model: model).padding(.horizontal, 8).padding(.top, 8)
        }
        .padding(.vertical, 8)
        .frame(width: 360)
        .acceptsRecordings(model.recordings, corner: 22) { dismiss.then { model.openRecording() } }
        // The model's preferences, as in Settings, so a harness with its own reads its own.
        .defaultAppStorage(model.defaults)
        // The gaps between modules count too, so the eyes don't snap back between rows.
        .contentShape(.rect)
        .onContinuousHover(coordinateSpace: .global, perform: eyes.follow)
        .onAppear {
            model.closePopover = { dismiss() }
            height = Self.screenHeight
        }
        // The main screen is the popover's own once it has the keyboard. The Dock can also move while it's open.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in height = Self.screenHeight }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in height = Self.screenHeight }
        .onDisappear {
            model.closePopover = nil
            eyes.gaze = .ahead
            scroll.scrollTo(edge: .top)
        }
    }
}

extension DismissAction {
    /// Closes the popover and runs the action straight away: windows activate gob.lin themselves.
    func then(_ action: () -> Void) {
        callAsFunction()
        action()
    }
}

// MARK: Header

private struct PopoverHeader: View {
    @ObservedObject var model: AppModel
    let eyes: GoblinEyes
    @ObservedObject private var diagnostics: DiagnosticsModel
    @ObservedObject private var speechModels: SpeechModelService
    @ObservedObject private var hotkeys: HotkeyService
    @ObservedObject private var dictionary: DictionaryModel
    // The ⋯ menu's titles and enabled states come from these two.
    @ObservedObject private var permissions: PermissionModel
    @ObservedObject private var updates: UpdateChecker
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, eyes: GoblinEyes) {
        self.model = model
        self.eyes = eyes
        _diagnostics = ObservedObject(wrappedValue: model.diagnostics)
        _speechModels = ObservedObject(wrappedValue: model.speechModels)
        _hotkeys = ObservedObject(wrappedValue: model.hotkeys)
        _dictionary = ObservedObject(wrappedValue: model.dictionary)
        _permissions = ObservedObject(wrappedValue: model.permissions)
        _updates = ObservedObject(wrappedValue: model.updates)
    }

    var body: some View {
        let status = model.status
        return HStack(spacing: 10) {
            if diagnostics.hasWarning { PixelSprite(sprite: .side, scale: 1) } else { GazingGoblin(eyes: eyes) }
            VStack(alignment: .leading, spacing: 5) {
                GoblinWordmark(size: 24)
                HStack(spacing: 6) {
                    StatusLight(state: status.light, size: 7)
                    if status.light == .ready, model.mascotState == .idle {
                        Text("Ready · hold")
                        KeyCombo(label: hotkeys.shortcut == .fn ? "fn" : hotkeys.shortcut.label, small: true)
                        Text("to talk")
                    } else {
                        // One line: the detail drops off before the sentence wraps under the wordmark.
                        ViewThatFits(in: .horizontal) {
                            Text(model.mascotState == .recording ? "Listening…" : model.mascotState == .transcribing ? "Writing it out…"
                                 : "\(status.title) · \(status.detail)")
                            Text(status.title)
                        }
                        .lineLimit(1).help(status.detail)
                    }
                }
                .font(.status).foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
                if dictionary.suggestsTerms, !dictionary.suggestions.isEmpty {
                    let count = dictionary.suggestions.count
                    Button("\(count) new \(count == 1 ? "word" : "words")\(dictionary.suggestionPlace.map { " for \($0.name)" } ?? "")") {
                        dismiss.then { model.openSettings(.dictionary) }
                    }
                    .buttonStyle(.plain).font(.status).foregroundStyle(GoblinBrand.mossText).contentShape(.rect)
                }
            }
            Spacer(minLength: 6)
            // Record a call or the room, or the recording's own actions: only while Meetings is on.
            MeetingRecordMenu(meetings: model.meetings, microphones: model.microphones, placement: .popover)
            Menu {
                ForEach(Array(model.moreMenu.enumerated()), id: \.offset) { index, section in
                    if index > 0 { Divider() }
                    ForEach(section, id: \.title) { command in
                        Button(command.title) { dismiss.then(command.perform) }
                            .keyboardShortcut(command.shortcut).disabled(!command.enabled)
                    }
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 13, weight: .semibold))
                    .frame(width: 28, height: 28).background(.quaternary, in: Circle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("More")
        }
        .padding(.horizontal, 6).padding(.top, 4).padding(.bottom, 2)
    }
}

// MARK: Notices

/// Problems, the clipboard recovery notice and a waiting update: only there when needed.
private struct PopoverNotices: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var diagnostics: DiagnosticsModel
    @ObservedObject private var insertion: TextInsertionService
    @ObservedObject private var updates: UpdateChecker
    @ObservedObject private var history: HistoryModel
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel) {
        self.model = model
        _diagnostics = ObservedObject(wrappedValue: model.diagnostics)
        _insertion = ObservedObject(wrappedValue: model.insertion)
        _updates = ObservedObject(wrappedValue: model.updates)
        // Pending saves block installing an update.
        _history = ObservedObject(wrappedValue: model.history)
    }

    var body: some View {
        ForEach(diagnostics.warnings, id: \.area) { problem($0) }
        if AppModel.runsFromDiskImage {
            moduleRow(symbol: "externaldrive", attention: true, title: "Move me to Applications",
                      detail: "I can't update from where I'm running. Quit, move gob.lin to Applications, and open it from there.") { EmptyView() }
            .moduleBackground(attention: true)
        }
        if let id = model.unsavedCommandID {
            moduleRow(symbol: "doc.on.doc", attention: true, title: "Unsaved command result",
                      detail: "I’ll keep only the latest one until I quit.") {
                HStack {
                    Button("Copy Command Result") { model.copyCommandResult(id) }
                        .prominent().disabled(insertion.busy)
                    Button("Discard…") { dismiss.then { model.confirmDiscardCommandResult(id) } }
                        .accessibilityLabel("Discard command result")
                }
            }
            .moduleBackground(attention: true)
        }
        if insertion.hasRecoveryClipboard {
            moduleRow(symbol: "doc.on.clipboard", attention: true, title: "Previous clipboard saved",
                      detail: "I kept a copy of what you had on the clipboard.") {
                Button("Restore Previous Clipboard") { insertion.restorePreviousClipboard() }.disabled(insertion.busy)
            }
            .moduleBackground(attention: true)
        }
        if let version = updates.availableVersion {
            let blocker = model.updateBlocker
            HStack(spacing: 10) {
                circle("arrow.down.circle", on: false)
                VStack(alignment: .leading, spacing: 1) {
                    Text("gob.lin \(version) is ready").font(.row.weight(.semibold))
                    // Say what's in the way, rather than only greying out Restart.
                    Text(restartDetail(blocker)).font(.meta).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 6)
                Button("Restart") { updates.install() }
                    .prominent().buttonBorderShape(.capsule).disabled(updates.isBusy || blocker != nil)
            }
            .moduleBackground()
        }
    }

    private func restartDetail(_ blocker: UpdateBlocker?) -> String {
        if let blocker { return blocker.message }
        // Restarting lets the recovery copy go, as Quit Anyway does; say so while Restore is still a click away,
        // under the last install failure when there is one.
        let recovery = insertion.hasRecoveryClipboard ? "Restarting lets go of what you'd copied before. Restore it first to keep it." : nil
        let lines = [updates.installFailure, recovery].compactMap { $0 }
        return lines.isEmpty ? "Restarting takes a second." : lines.joined(separator: " ")
    }

    private func problem(_ failure: DiagnosticFailure) -> some View {
        moduleRow(symbol: symbol(for: failure.area), attention: true, title: failure.plainWords.title, detail: failure.plainWords.detail) {
            if let fix = model.fix(for: failure) { Button(fix.title) { dismiss.then(fix.action) } }
        }
        .moduleBackground(attention: true)
    }

    private func symbol(for area: DiagnosticArea) -> String {
        switch area {
        case .microphone: "mic.slash"
        case .permissions: "hand.raised"
        case .hotkeys: "keyboard"
        case .secureInput: "lock"
        case .model: "cpu"
        case .rewrite: "wand.and.stars"
        case .insertion: "text.cursor"
        case .history: "clock"
        case .dictionary: "character.book.closed"
        case .trimming, .settings, .application: "exclamationmark.triangle"
        }
    }
}

// MARK: Microphone

/// One row: the microphone in use opens the picker, and Hold to Test swaps its name for the level while held.
/// A line appears under it only while there is something to say about the mic.
private struct PopoverMicrophone: View {
    @ObservedObject var preview: AudioPreviewModel
    @ObservedObject var microphones: MicrophonesModel
    let editRanking: () -> Void
    @AppStorage("audio.bluetoothHighStereo") private var highStereoOn = true
    @State private var levels = Array(repeating: 0.0, count: 16)
    @State private var testing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Menu {
                    // In ranked order, the line included; picking one moves it above everything connected now.
                    Picker("Microphone", selection: Binding(get: { selection }, set: { microphones.pick($0) })) {
                        ForEach(microphones.ranking.entries) { entry in
                            if entry.isSystemDefault {
                                Text("Follow System Default").tag("")
                            } else if let device = microphones.device(entry.uid), device.kind != .virtual {
                                Text(device.silencedByLid ? "\(device.name) · Lid Closed" : device.name).tag(device.uid)
                                    .disabled(device.silencedByLid)
                            }
                        }
                    }
                    .pickerStyle(.inline).labelsHidden()
                    let others = ranked.filter { $0.kind == .virtual }
                    if !others.isEmpty {
                        Menu("Other Devices") {
                            ForEach(others) { device in Button(device.name) { microphones.pick(device.uid) } }
                        }
                    }
                    Divider()
                    Button("Edit Ranking…", action: editRanking)
                } label: {
                    HStack(spacing: 10) {
                        circle("mic", on: testing, size: SettingRow.circle)
                        Text("Microphone").fixedSize()
                        // A muted or zero-volume mic has no level to show, and the warning under the row doesn't name it.
                        if testing, preview.silenceNotice == nil { meter } else { settingValue(deviceName) }
                    }
                    .padding(.leading, PopoverModule.bleed).frame(maxHeight: .infinity).contentShape(Rectangle())
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Microphone, \(deviceName)")
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                // As wide as its longer title, so the row doesn't shift when the test starts.
                Text("Hold to Test").hidden().overlay { Text(testing ? "Testing" : "Hold to Test") }
                    .font(.status.weight(.semibold))
                    .foregroundStyle(testing ? .white : .primary)
                    .padding(.horizontal, 9).frame(height: 24)
                    .background(testing ? AnyShapeStyle(GoblinBrand.moss) : AnyShapeStyle(.quaternary), in: Capsule())
                    .contentShape(Capsule())
                    // The mic opens only while the button is held, so the system's orange dot stays honest.
                    .onLongPressGesture(minimumDuration: 0, maximumDistance: 60, perform: {}) { pressing in
                        if pressing { startTest() } else { stopTest() }
                    }
                    .help("Hold to check your mic. Nothing is recorded or saved.")
                    .accessibilityElement(children: .ignore)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel("Hold to test the microphone")
                    .accessibilityValue(testing ? "Level only. Nothing is recorded or saved." : "")
            }
            .padding(.trailing, PopoverModule.bleed).frame(height: SettingRow.height)
            if let line = preview.silenceNotice ?? preview.error ?? standIn ?? headphones {
                Text(line).font(.meta).lineLimit(1)
                    .foregroundStyle(preview.silenceNotice == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                    .padding(.leading, PopoverModule.bleed + SettingRow.circle + 10).padding(.trailing, PopoverModule.bleed).padding(.bottom, 7)
            }
        }
        .modifier(SettingRow())
        .onChange(of: preview.level) { _, level in levels = Array((levels + [level]).suffix(levels.count)) }
        // A microphone arriving or leaving mid-test moves the test with it.
        .onChange(of: microphones.choice) { if testing { preview.start(ranking: microphones.ranking) } }
        .onDisappear { if testing { stopTest() } }
    }

    private var meter: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(Array(levels.enumerated()), id: \.offset) { _, level in
                Capsule().fill(level > 0.02 ? AnyShapeStyle(GoblinBrand.moss) : AnyShapeStyle(.tertiary))
                    .frame(width: 3, height: 3 + level * 17)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing).frame(height: 20)
        .accessibilityHidden(true)
    }

    private var deviceName: String { microphones.inUse?.name ?? "No Microphone" }

    private var ranked: [InputDevice] { microphones.ranking.entries.compactMap { microphones.device($0.uid) } }

    private var selection: String {
        guard let choice = microphones.choice else { return "" }
        return choice.viaSystemDefault ? "" : choice.uid
    }

    /// Why the microphone in use isn't the favourite, so a stand-in is never a mystery.
    /// During a test the line names the mic instead, because the level has taken the name's place.
    private var standIn: String? {
        guard let passed = microphones.passedOver else { return nil }
        if testing { return "Testing \(deviceName)." }
        return passed.lidClosed ? "Using this while the lid is closed." : "Using this until \(passed.entry.name) connects."
    }

    /// What a Bluetooth mic does to its headphones' sound, so call quality is never a surprise.
    private var headphones: String? {
        func kHz(_ rate: Double) -> String { "\((rate / 1000).formatted(.number.precision(.fractionLength(0...1)))) kHz" }
        switch microphones.highStereo {
        case nil: return nil
        case .highStereo(let rate): return "High Stereo · \(kHz(rate))"
        case .callQuality(let rate): return "Call quality · \(kHz(rate))"
        case .ready: return highStereoOn ? "Stays in High Stereo while I listen." : "High Stereo is off · Settings › Audio"
        case .blocked: return "A Bluetooth keyboard or mouse blocks High Stereo."
        case .unsupported: return "Drops to call quality while I listen."
        }
    }

    private func startTest() {
        guard !testing else { return }
        testing = true
        levels = Array(repeating: 0, count: levels.count)
        preview.start(ranking: microphones.ranking)
    }

    private func stopTest() {
        testing = false
        preview.stop()
    }
}

// MARK: Cleanup and tone

/// The app the profile rows are about: the last one in front before gob.lin, and its profile.
@MainActor
private func frontProfile(_ model: AppModel) -> (app: NSRunningApplication?, profile: CleanupProfile) {
    let app = model.insertion.previousApplication.flatMap { $0.isTerminated ? nil : $0 }
    return (app, model.profileRouter.knownProfile(for: app?.bundleIdentifier))
}

/// The circle switches cleanup on or off; the rest of the row opens the level menu for the front app's profile.
private struct PopoverCleanup: View {
    /// Observed for refreshConfiguration, which announces saved cleanup settings and profiles.
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let settings = RewriteSettingsStore.load(defaults: model.defaults)
        let on = settings.enabled
        let profile = frontProfile(model).profile
        return HStack(spacing: 0) {
            Button { toggleCleanup(settings) } label: {
                circle("wand.and.stars", on: on, size: SettingRow.circle)
                    .padding(.leading, PopoverModule.bleed).padding(.trailing, 10).frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel(on ? "Turn cleanup off" : "Turn cleanup on")
            Menu {
                Picker("Level for \(profile.name)", selection: Binding(get: { profile.cleanup }, set: { level in
                    edit(profile) { $0.cleanup = level }
                })) {
                    ForEach(RewriteCleanup.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                .disabled(profile.prompt != nil)
                Divider()
                Button("AI Cleanup…") { dismiss.then { model.openProfile(profile.id, page: .cleanup) } }
            } label: {
                HStack(spacing: 10) {
                    Text("Cleanup").fixedSize()
                    settingValue(on ? "\(profile.prompt == nil ? profile.cleanup.title : "Custom") · \(settings.cleanupRecipient)" : "Off")
                }
                .padding(.trailing, PopoverModule.bleed).frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        }
        .frame(height: SettingRow.height)
        .modifier(SettingRow())
    }

    private func toggleCleanup(_ settings: RewriteSettings) {
        var changed = settings
        if settings.enabled { changed.enabled = false; save(changed); return }
        // Turning it on needs a model and, for remote providers, a saved key; Settings explains what's missing.
        let local = (settings.provider.runsOnDevice && OnDeviceCleanup.availability == .available) || ["localhost", "127.0.0.1", "[::1]", "::1"].contains((try? settings.endpoint())?.host ?? "")
        let hasKey = local || (model.servicesEnabled && (try? RewriteKeyStore.load(for: settings, defaults: model.defaults))?.isEmpty == false)
        guard !settings.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, hasKey else {
            dismiss.then { model.openSettings(.cleanup) }
            return
        }
        changed.enabled = true
        save(changed)
    }

    private func save(_ settings: RewriteSettings) {
        do {
            try RewriteSettingsStore.save(settings, defaults: model.defaults)
            model.reloadRewriteCredentials()
        } catch { model.showFailure(.settingsSaveFailed) }
    }

    private func edit(_ profile: CleanupProfile, _ change: (inout CleanupProfile) -> Void) {
        model.editProfile(profile.id, change)
    }
}

/// The whole row opens the profile menu: which profile the front app uses, and that profile's tone.
private struct PopoverProfile: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let (app, profile) = frontProfile(model)
        let profiles = model.profileRouter.profiles
        return Menu {
            if let app, let bundle = app.bundleIdentifier {
                Picker("\(app.localizedName ?? "This app") uses", selection: Binding(get: { profile.id }, set: { id in
                    model.profileRouter.place(bundle, in: id)
                })) {
                    ForEach(profiles.profiles) { Text($0.name).tag($0.id) }
                }
                .pickerStyle(.inline)
            }
            Picker("Tone for \(profile.name)", selection: Binding(get: { profile.tone }, set: { tone in
                model.editProfile(profile.id) { $0.tone = tone }
            })) {
                ForEach(DictationTone.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            Divider()
            Button("Profile Settings…") { dismiss.then { model.openProfile(profile.id) } }
        } label: {
            HStack(spacing: 10) {
                circle("textformat", on: false, size: SettingRow.circle)
                Text("Profile").fixedSize()
                settingValue(profile.name + " · " + profile.tone.title)
            }
            .padding(.horizontal, PopoverModule.bleed).frame(height: SettingRow.height)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .modifier(SettingRow())
    }
}

// MARK: Lists

/// How many rows the lists get, so that everything shows at once on a short screen too. They shrink in turns: neither
/// empties while the other is long. Past the last step the popover scrolls.
struct PopoverRows: Equatable {
    var dictations: Int
    var meetings: Int

    /// Heights in points, which the popover screenshots check. The header, then everything that stays put when the rest
    /// scrolls: the header, Insights and Settings, the gap over them and the panel's padding.
    static let header: CGFloat = 70
    static let pinned: CGFloat = 152
    /// Everything from Dictations down without a row in it, the gaps, the panel's padding and a line under Microphone
    /// included, so that line arriving moves nothing above it.
    static let rest: CGFloat = 407
    /// What Meetings adds before its rows (its label, All Meetings, padding and gap), and how much of that its label is.
    static let meetingsPlate: CGFloat = 78
    static let meetingsLabel: CGFloat = 30
    static let row: CGFloat = 42

    /// Dictations and meetings, tallest first.
    private static let steps = [(4, 3), (4, 2), (3, 2), (3, 1), (2, 1), (3, 0), (2, 0)]

    /// `height` is what the screen leaves under the header and what's up with it. `dictations` and `meetings` are the
    /// most there's a use for; nil while Meetings is off.
    init(height: CGFloat, dictations most: Int, meetings recent: Int?, importing: Bool) {
        let room = height - Self.rest - (importing ? Self.row : 0)
        let steps = Self.steps.map { (min($0.0, most), min($0.1, recent ?? 0)) }
        let step = steps.first { dictations, meetings in
            let plate = recent == nil ? 0 : Self.meetingsPlate - (meetings == 0 ? Self.meetingsLabel : 0)
            return plate + Self.row * CGFloat(dictations + meetings) <= room
        }
        (dictations, meetings) = step ?? steps[steps.count - 1]
    }
}

/// What you said, what you recorded and what you brought in, sharing the height that's left.
private struct PopoverLists: View {
    @ObservedObject var model: AppModel
    let height: CGFloat
    @ObservedObject private var meetings: MeetingsController
    @ObservedObject private var recordings: RecordingsController

    init(model: AppModel, height: CGFloat) {
        self.model = model
        self.height = height
        _meetings = ObservedObject(wrappedValue: model.meetings)
        _recordings = ObservedObject(wrappedValue: model.recordings)
    }

    var body: some View {
        // Before the first meeting the label stays, over the line that says what goes there.
        let height = meetings.enabled && meetings.meetings.isEmpty ? height - PopoverRows.meetingsLabel : height
        // An unsaved command result has a notice above, and leaves dictations two rows.
        let rows = PopoverRows(height: height, dictations: model.unsavedCommandID == nil ? 4 : 2,
                               meetings: meetings.enabled ? meetings.recentMeetings.count : nil, importing: recordings.unfinishedImport != nil)
        PopoverRecents(model: model, rows: rows.dictations)
        PopoverMeetingsList(model: model, rows: rows.meetings)
        PopoverRecordings(model: model)
    }
}

// MARK: Recents

/// Typing in Search never resizes the popover.
private struct PopoverRecents: View {
    @ObservedObject var model: AppModel
    /// `PopoverRows` decides.
    let rows: Int
    @ObservedObject private var history: HistoryModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var recent: [HistoryEntry] = []
    @FocusState private var searching: Bool

    init(model: AppModel, rows: Int) {
        self.model = model
        self.rows = rows
        _history = ObservedObject(wrappedValue: model.history)
    }

    private struct RecentQuery: Equatable { var text: String; var revision: Int }

    var body: some View {
        VStack(spacing: 2) {
            HStack(spacing: 8) {
                CapsHeader("Dictations")
                Spacer(minLength: 8)
                PasteLastButton(model: model)
            }
            .padding(.horizontal, PopoverModule.bleed).frame(height: PopoverModule.header).padding(.bottom, 2)
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(history.counts.total > 0 ? "Search \(history.counts.total.formatted()) dictations" : "Search dictations", text: $query)
                    .textFieldStyle(.plain).focused($searching)
                Text("⌘F").font(.meta).foregroundStyle(.tertiary)
            }
            .background { Button("Search") { searching = true }.keyboardShortcut("f").hidden() }
            .padding(.horizontal, 9).frame(height: 30)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .padding(.horizontal, PopoverModule.bleed).padding(.bottom, 4)
            VStack(spacing: 2) {
                if recent.isEmpty {
                    Text(query.isEmpty ? "Your dictations show up here." : "Nothing matches “\(query)”.")
                        .font(.status).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6).padding(.horizontal, PopoverModule.bleed)
                }
                ForEach(recent.prefix(rows)) { entry in
                    RecentRow(entry: entry, open: { dismiss.then { model.openHistory(.all, focus: entry.id) } }, star: {
                        Task { await history.setStarred(!entry.starred, entry: entry); await reload() }
                    })
                }
            }
            .frame(height: CGFloat(rows) * 42, alignment: .top)
            menuItem("All History", chevron: true, inset: PopoverModule.bleed) { dismiss.then { model.openHistory() } }
        }
        // Every row's words start 12 pt in, like the other modules; hover fills bleed 6 pt past them.
        .padding(.horizontal, PopoverModule.inset - PopoverModule.bleed).padding(.top, 6).padding(.bottom, 8)
        .moduleBackground(padded: false)
        .task(id: RecentQuery(text: query, revision: history.revision)) { await reload() }
    }

    private func reload() async {
        recent = (try? await history.store?.entries(matching: query, limit: 4)) ?? []
    }
}

/// The last dictation again, beside the list it comes from. The shortcut works from anywhere.
private struct PasteLastButton: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var insertion: TextInsertionService

    init(model: AppModel) {
        self.model = model
        self.insertion = model.insertion
    }

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Button(action: paste) {
            HStack(spacing: 5) {
                Text("Paste Last Dictation")
                    .foregroundStyle(model.canPasteLastTranscript ? AnyShapeStyle(GoblinBrand.mossText) : AnyShapeStyle(.tertiary))
                if insertion.shortcutFailure == nil { Text(insertion.pasteLabel).foregroundStyle(.tertiary) }
            }
            .font(.status).frame(maxHeight: .infinity).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!model.canPasteLastTranscript)
        .help(insertion.shortcutFailure == nil ? "In a text field in another app, hold \(insertion.pasteLabel) to browse History. To view or copy command results here, open History → Commands." : "Paste Last Dictation")
    }

    /// Hands focus back to the app the person was in first, so the paste lands there rather than in gob.lin.
    private func paste() {
        dismiss()
        NSApp.deactivate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { model.pasteLastTranscript() }
    }
}

/// One footer row. Local totals use retained history, independently of the recent-search query.
private struct PopoverInsights: View {
    @ObservedObject var history: HistoryModel
    let open: () -> Void
    @State private var insights: HistoryInsights?
    @State private var unavailable = false
    @State private var refreshID = UUID()

    private struct Request: Equatable { var revision: Int; var refresh: UUID }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                Text("Insights")
                Spacer(minLength: 4)
                Text(summary).font(.status).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                if let insights {
                    HStack(alignment: .bottom, spacing: 2) {
                        ForEach(insights.days) { day in
                            RoundedRectangle(cornerRadius: Radius.tiny)
                                .fill(GoblinBrand.moss.opacity(day.words > 0 ? 1 : 0.2))
                                .frame(width: 4, height: max(3, 14 * Double(day.words) / Double(max(1, insights.days.map(\.words).max() ?? 0))))
                        }
                    }
                    .frame(height: 14, alignment: .bottom)
                    .accessibilityHidden(true)
                }
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, PopoverModule.inset).frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(MenuRowStyle())
        .accessibilityLabel("Insights")
        .accessibilityValue(summary)
        .help("Open Insights · activity over the last seven days")
        .task(id: Request(revision: history.revision, refresh: refreshID)) {
            do {
                guard let store = history.store else { throw HistoryError.database("History is unavailable") }
                let now = Date(), calendar = Calendar.current
                let firstChartDay = calendar.startOfDay(for: calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: now))!)
                let weekStart = calendar.dateInterval(of: .weekOfYear, for: now)!.start
                let result = try await store.insights(now: now, week: now, calendar: calendar, since: min(firstChartDay, weekStart))
                try Task.checkCancellation()
                insights = result
                unavailable = false
            } catch {
                guard !Task.isCancelled else { return }
                insights = nil
                unavailable = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshID = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in refreshID = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in refreshID = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in refreshID = UUID() }
    }

    private var summary: String {
        if let insights { return "\(insights.weekWords.formatted()) words this week" }
        return unavailable ? "Insights unavailable" : "Loading insights…"
    }
}

/// Click a row to open it in History; hover shows copy and star.
private struct RecentRow: View {
    let entry: HistoryEntry
    let open: () -> Void
    let star: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 10) {
            AppIcon(bundleIdentifier: entry.targetBundleIdentifier, size: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.finalText.isEmpty ? "Empty dictation" : entry.finalText).lineLimit(1)
                Text("\(entry.targetApplicationName ?? "Unknown app") · \(entry.createdAt.formatted(.relative(presentation: .named)))")
                    .font(.meta).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if hovered {
                Button("Copy", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(entry.finalText, forType: .string)
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
                Button(entry.starred ? "Unstar" : "Star", systemImage: entry.starred ? "star.fill" : "star", action: star)
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
            } else if entry.starred {
                Image(systemName: "star.fill").foregroundStyle(GoblinBrand.candle).accessibilityLabel("Starred")
            }
        }
        .font(.row)
        .padding(.vertical, 5).padding(.horizontal, PopoverModule.bleed)
        .frame(height: 40)
        .background(hovered ? AnyShapeStyle(.quaternary.opacity(0.7)) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture(perform: open)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
    }
}

// MARK: Recordings

extension RecordingsController {
    /// The import to tell about in the menu bar: the one being worked on, or else the newest that's still waiting, or else
    /// the newest that didn't work or is being summarized. After a day only the page tells.
    var unfinishedImport: Recording? {
        let open = recordings.filter { recording in
            recording.addedAt > Date().addingTimeInterval(-86_400) && status(recording).map { $0.light != .off } ?? false
        }
        return open.first { $0.isUnfinished && progress[$0.id]?.state == .running } ?? open.first(where: \.isUnfinished) ?? open.first
    }
}

/// Bringing in a file or a link is always here, by name. Under it, only while there is one: the import on its way.
private struct PopoverRecordings: View {
    let model: AppModel
    @ObservedObject private var recordings: RecordingsController
    @Environment(\.dismiss) private var dismiss
    @State private var hovered = false

    init(model: AppModel) {
        self.model = model
        _recordings = ObservedObject(wrappedValue: model.recordings)
    }

    var body: some View {
        VStack(spacing: 2) {
            HStack(spacing: 6) {
                Button { dismiss.then { model.openRecording() } } label: {
                    // No glyph before it: with one, the two capsules don't fit beside it by name.
                    HStack(spacing: 5) {
                        Text("Recordings").fixedSize()
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, PopoverModule.bleed).frame(maxHeight: .infinity).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel("Open Recordings")
                ForEach(model.importMenu, id: \.title) { command in
                    Button(command.title) { dismiss.then(command.perform) }
                }
                .font(.status).buttonStyle(.bordered).buttonBorderShape(.capsule).fixedSize()
            }
            .padding(.trailing, PopoverModule.bleed).frame(height: SettingRow.height)
            .modifier(SettingRow())
            if let recording = recordings.unfinishedImport, let status = recordings.status(recording) { row(recording, status) }
        }
        .padding(.horizontal, PopoverModule.inset - PopoverModule.bleed).padding(.vertical, 6)
        .moduleBackground(padded: false)
    }

    /// Drawn like the meeting rows, with where it stands in place of its facts.
    private func row(_ recording: Recording, _ status: RecordingStatus) -> some View {
        Button { dismiss.then { model.openRecording(recording.id) } } label: {
            HStack(spacing: 10) {
                circle(recording.symbol, on: false, size: SettingRow.circle)
                VStack(alignment: .leading, spacing: 1) {
                    Text(recording.title).lineLimit(1)
                    HStack(spacing: 5) { StatusLight(state: status.light); Text(status.text).monospacedDigit() }
                        .font(.meta).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
            }
            .font(.row)
            .padding(.vertical, 5).padding(.horizontal, PopoverModule.bleed)
            .frame(height: 40)
            .background(hovered ? AnyShapeStyle(.quaternary.opacity(0.7)) : AnyShapeStyle(.clear),
                        in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(status.reason ?? "")
        .accessibilityElement(children: .combine)
    }
}

// MARK: Footer

private struct PopoverFooter: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            PopoverInsights(history: model.history) { dismiss.then { model.openSettings(.insights) } }
            menuItem("Settings…", shortcut: "⌘,") { dismiss.then { model.openSettings(.general) } }
        }
        .padding(.top, 2)
    }
}

// MARK: Pieces

@MainActor
private func moduleRow<Action: View>(symbol: String, attention: Bool, title: String, detail: String,
                                     @ViewBuilder action: () -> Action) -> some View {
    HStack(alignment: .top, spacing: 10) {
        Image(systemName: symbol).font(.system(size: 14))
            .foregroundStyle(attention ? LightState.waiting.color : .primary)
            .frame(width: 30, height: 30)
            .background(attention ? AnyShapeStyle(LightState.waiting.color.opacity(0.2)) : AnyShapeStyle(.quaternary), in: Circle())
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.row.weight(.semibold))
            Text(detail).font(.status).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            action().controlSize(.small).buttonBorderShape(.capsule).padding(.top, 5)
        }
    }
}

@MainActor
func circle(_ symbol: String, on: Bool, size: CGFloat = 30) -> some View {
    Image(systemName: symbol).font(.system(size: size < 30 ? 11 : 14))
        .foregroundStyle(on ? .white : .primary)
        .frame(width: size, height: size)
        .background(on ? AnyShapeStyle(GoblinBrand.moss) : AnyShapeStyle(.quaternary), in: Circle())
}

/// What a settings row is set to, with the chevron that says it opens a menu.
@MainActor
private func settingValue(_ text: String) -> some View {
    HStack(spacing: 4) {
        Text(text).font(.status).foregroundStyle(.secondary).lineLimit(1)
        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
    }
    // Takes the row's spare width, so a long name truncates only when it has to.
    .frame(maxWidth: .infinity, alignment: .trailing)
}

/// A row of the settings module: it takes the list rows' hover fill. Each row pads its own controls by the bleed, so
/// their click targets reach the fill's edges and its words line up with the list rows above.
private struct SettingRow: ViewModifier {
    static let height: CGFloat = 36
    /// The icon size of the dictation and meeting rows.
    static let circle: CGFloat = 24
    @State private var hovered = false

    func body(content: Content) -> some View {
        content.font(.row)
            .background(hovered ? AnyShapeStyle(.quaternary.opacity(0.7)) : AnyShapeStyle(.clear),
                        in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .onHover { hovered = $0 }
    }
}

@MainActor
func menuItem(_ title: String, shortcut: String? = nil, chevron: Bool = false, inset: CGFloat = PopoverModule.inset,
                      action: @escaping () -> Void) -> some View {
    Button(action: action) {
        HStack {
            Text(title)
            Spacer()
            if let shortcut { Text(shortcut).foregroundStyle(.tertiary) }
            if chevron { Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary) }
        }
        .padding(.horizontal, inset).frame(height: 28).contentShape(Rectangle())
    }
    .buttonStyle(MenuRowStyle())
}

struct MenuRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Row(configuration: configuration) }

    private struct Row: View {
        let configuration: Configuration
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            configuration.label
                .foregroundStyle(enabled ? .primary : .tertiary)
                .background(hovering && enabled ? AnyShapeStyle(.quaternary.opacity(0.8)) : AnyShapeStyle(.clear),
                            in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
                .onHover { hovering = $0 }
        }
    }
}

extension View {
    /// A popover module: 14 pt plate inside the 22 pt panel, amber when it needs attention.
    func moduleBackground(attention: Bool = false, padded: Bool = true) -> some View {
        padding(.horizontal, padded ? PopoverModule.inset : 0).padding(.vertical, padded ? 10 : 0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(attention ? AnyShapeStyle(LightState.waiting.color.opacity(0.13)) : AnyShapeStyle(PopoverModule.fill),
                        in: RoundedRectangle(cornerRadius: Radius.module, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.module, style: .continuous)
                .strokeBorder(attention ? LightState.waiting.color.opacity(0.3) : Color.primary.opacity(0.06), lineWidth: 0.5))
    }
}

enum PopoverModule {
    /// Where a module's words start, from its edge.
    static let inset: CGFloat = 12
    /// How far a row's hover fill reaches past its words.
    static let bleed: CGFloat = 6
    /// The line that names a list, with the list's own action at its end.
    static let header: CGFloat = 24
    /// Light glass in light mode, a faint lift in dark: modules sit on the panel rather than sinking into it.
    static let fill = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.075) : NSColor(white: 1, alpha: 0.62)
    })
}

/// The menu-bar window grows with its content but never shrinks, so anything that disappears
/// (a warning, the clipboard notice) left the old, taller frame outlined behind the popover.
/// This keeps the window exactly as tall as the content, its top edge under the menu bar.
struct PopoverWindowFit: NSViewRepresentable {
    let height: CGFloat

    func makeNSView(context: Context) -> Fitter { Fitter() }
    func updateNSView(_ view: Fitter, context: Context) { view.height = height }

    final class Fitter: NSView {
        var height: CGFloat = 0 { didSet { if height != oldValue { fit() } } }
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = window.map {
                // The system resizes the window when it opens or the content grows; fit after it.
                NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: $0, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.fit() }
                }
            }
            fit()
        }

        private func fit() {
            guard let window, height > 0 else { return }
            let content = window.contentRect(forFrameRect: window.frame)
            guard abs(content.height - height) >= 1 else { return }
            let fitted = NSRect(x: content.minX, y: content.maxY - height, width: content.width, height: height)
            window.setFrame(window.frameRect(forContentRect: fitted), display: true)
        }
    }
}

