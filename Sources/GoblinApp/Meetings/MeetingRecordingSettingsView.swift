import AppKit
import GoblinMeetings
import SwiftUI
import UserNotifications

/// Settings → Meeting Recording: the switch, what happens when a call starts, and what's kept.
struct MeetingRecordingSettingsView: View {
    @ObservedObject var meetings: MeetingsController
    @ObservedObject var meetingsSync: MeetingsSyncModel
    /// What the switch would download depends on dictation's model, which can change while this shows.
    @ObservedObject var speechModels: SpeechModelService
    /// Shows the People page.
    var openPeople: () -> Void = {}
    @ObservedObject private var systemAudio = SystemAudioAccess.shared
    @ObservedObject private var screenRecording = ScreenRecordingAccess.shared
    @State private var setup: SystemAudioAccess.SetupChoices?
    @State private var confirmingForget = false

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { meetings.enabled }, set: { on in
                if on, !meetings.setupFinished { setup = meetings.initialSetupChoices }
                else { meetings.setEnabled(on) }
            })) {
                Text("Record meetings")
                Text([meetings.setupFinished ? "Detect calls and transcribe recordings on this Mac."
                      : "Set up System Audio Recording and Notifications. I'll ask before recording calls.",
                      MeetingCopy.downloads(meetings.downloadsWhenTurnedOn)].compactMap(\.self).joined(separator: " ")).rowDetail()
            }
            if meetings.enabled { statusRow }
            if !meetings.enabled, let failure = meetings.voiceCleanupFailure {
                StatusRow(.problem, Text("I couldn't delete every voiceprint. \(failure)")) {
                    Button("Try Again") { Task { await meetings.forgetVoices() } }
                }
            }
        }
        .sheet(item: $setup) { choices in
            MeetingsSetupSheet(meetings: meetings, speechModels: speechModels, choices: choices) { setup = nil }
        }
        .onAppear {
            if let choices = SystemAudioAccess.shared.takeResumeSetup(), !meetings.enabled, !meetings.setupFinished { setup = choices }
        }
        if meetings.enabled || meetings.setupFinished {
            Section {
                DisclosureGroup {
                    ForEach(MeetingsController.callAppRows) { row in
                        LabeledContent {
                            Picker(row.name, selection: Binding(get: { meetings.policy(for: row) }, set: { choice in
                                if let choice { meetings.setPolicy(choice, for: row) }
                            })) {
                                if meetings.policy(for: row) == nil {
                                    Text("Mixed").tag(MeetingsController.CallPolicy?.none).disabled(true)
                                }
                                ForEach(MeetingsController.CallPolicy.allCases) { Text($0.title).tag(Optional($0)) }
                            }
                            .pickerStyle(.menu).labelsHidden().fixedSize()
                        } label: {
                            HStack(spacing: 8) {
                                AppIcon(bundleIdentifier: row.iconBundleID, size: 18)
                                Text(row.name)
                            }
                            if meetings.policy(for: row) == nil {
                                Text("Choosing a rule replaces the different rules in this group.").rowDetail()
                            } else if let detail = row.detail { Text(detail).rowDetail() }
                        }
                        .frame(minHeight: 32)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Recording by app")
                        Text(meetings.recordingPolicySummary).font(.status).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            } header: { CapsHeader("When a call starts") } footer: {
                Text("Ask shows a prompt. Always records without asking. Choose Never to ignore calls in that app.")
            }
        }
        // Recordings use the notes model too, and AI apps can read them, with or without meetings.
        if meetings.enabled { recordingOptions } else {
            MeetingNotesSettingsSection(model: meetings.notes)
            AIAppsSettingsSection(model: meetings.aiApps, recordMeetings: false, syncMeetings: meetingsSync.isOn)
            // Audio already here still goes when its time is up, also in meetings copied from another Mac.
            if meetings.setupFinished || meetings.hasMeetings { MeetingStorageSection(meetings: meetings) }
        }
    }

    @ViewBuilder private var recordingOptions: some View {
        Section {
            Toggle(isOn: Binding(get: { meetings.showSidekick }, set: { meetings.showSidekick = $0 })) {
                Text("Show Sidekick")
                Text("Live captions in a small panel while a call records.").rowDetail()
                Text("It stays out of the overlay's corner.")
            }
        } header: { CapsHeader("During a call") }
        Section {
            // On only with Screen Recording allowed; turned on without it, the rows below walk through System Settings,
            // and clicking it again then turns it off, so it never switches itself on later.
            Toggle(isOn: Binding(get: { meetings.keepsScreensNow },
                                 set: { meetings.setKeepScreens($0 && !meetings.keepScreens && !meetings.keepScreensPending) })) {
                Text("Keep shared screens")
                Text("When someone shares, I keep what's on screen and give it to the notes model.").rowDetail()
                Text("While someone shares in a call I'm recording, I watch the call window and keep each screen once it settles. Mark This keeps the one on show. The notes model sees them with the transcript and puts the ones that matter beside what was said. Nothing is kept in the room.")
            }
            // Your own shares are found in the system log, which only an administrator account can read.
            Toggle(isOn: Binding(get: { meetings.includeOwnShares },
                                 set: { meetings.includeOwnShares = $0 })) {
                Text("Include my own shares")
                Text(MeetingsController.canReadShareLog ? "So the notes can show what you presented."
                                        : "Needs an administrator account on this Mac, so I can see what you share.").rowDetail()
            }
            .disabled(!meetings.keepsScreensNow || !MeetingsController.canReadShareLog)
            if meetings.keepScreens || meetings.keepScreensPending { screensStatusRow }
        } header: { CapsHeader("Shared screens") } footer: {
            Text("Screens stay with the meeting, like its notes, until you delete it. Turning this on needs Screen Recording, which you turn on for gob.lin in System Settings.")
        }
        Section {
            LabeledContent {
                Button("Record Conversation") { meetings.startConversation() }.disabled(!meetings.canStart)
            } label: {
                Text("Record a conversation")
                Text("For people in the room with you. It uses only your mic, and it's in the menu bar too.").rowDetail()
                Text("I split the voices afterwards and call them Speaker 1, Speaker 2 and so on, until you name them.")
            }
        } header: { CapsHeader("In the room") }
        Section {
            Toggle(isOn: Binding(get: { meetings.rememberVoices }, set: { on in
                if on { meetings.setRememberVoices(true) } else { confirmingForget = true }
            })) {
                Text("Remember voices")
                Text(MeetingCopy.rememberVoices).rowDetail()
                Text("Local voiceprints can stay on this Mac after meeting audio is deleted. People stores voiceprints for your voice, speakers you name, and automatically identified speakers. Turning this off forgets every voiceprint on this Mac. Existing copies in iCloud and on other devices stay.")
            }
            .confirmationDialog("Forget every voice?", isPresented: $confirmingForget) {
                Button("Turn Off and Forget", role: .destructive) { meetings.setRememberVoices(false) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("I'll delete the voiceprints of everyone in People on this Mac. Names already given in meetings stay.")
            }
            if meetings.rememberVoices, let failure = meetings.voiceLearningFailure, !meetings.learningVoices {
                StatusRow(.problem, Text("I couldn't learn from every meeting. \(failure)")) {
                    Button("Try Again") { meetings.learnFromRecordedMeetings() }
                }
            } else if meetings.rememberVoices {
                StatusRow(meetings.learningVoices ? .waiting : .ready, Text(speakersLine)) {
                    Button("People…", action: openPeople)
                }
            } else if let failure = meetings.voiceCleanupFailure {
                StatusRow(.problem, Text("I couldn't delete every voiceprint. \(failure)")) {
                    Button("Try Again") { Task { await meetings.forgetVoices() } }
                }
            }
        } header: { CapsHeader("Speakers") }
        MeetingNotesSettingsSection(model: meetings.notes)
        AIAppsSettingsSection(model: meetings.aiApps, recordMeetings: true, syncMeetings: meetingsSync.isOn)
        MeetingStorageSection(meetings: meetings)
        .onAppear {
            systemAudio.refresh()
            meetings.checkScreenRecording()
            Task { await meetings.refreshNotificationStatus() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            systemAudio.refresh()
            Task { await meetings.refreshNotificationStatus() }
        }
        // gob.lin coming forward is the controller's; a window becoming key reads Screen Recording again here.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in meetings.checkScreenRecording() }
    }

    /// Whether Screen Recording lets me keep screens, with the last meeting that kept any; or, while it's off, the walk
    /// through System Settings: open the pane, turn gob.lin on, then reopen, since macOS only tells a reopened app.
    @ViewBuilder private var screensStatusRow: some View {
        if meetings.keepsScreensNow {
            StatusRow(.ready, Text("Screen Recording is on.")) {
                if let last = meetings.meetings.first(where: { ($0.screens ?? 0) > 0 }), let count = last.screens {
                    Text("Last: \(count) \(count == 1 ? "screen" : "screens") in \(last.title)").lineLimit(1)
                }
            }
        } else {
            switch screenRecording.step {
            case .ask:
                StatusRow(.waiting, Text("I need Screen Recording to see what people share.")) {
                    HStack(spacing: 6) {
                        turnOffScreens
                        Button("Open System Settings") { screenRecording.openSettings() }.prominent()
                    }
                }
            case .waiting:
                StatusRow(.waiting, Text("Waiting for System Settings. Turn gob.lin on, then come back. I'll notice.")) {
                    HStack(spacing: 6) {
                        turnOffScreens
                        Button("Open System Settings") { screenRecording.openSettings() }
                    }
                }
            case .reopen:
                StatusRow(.waiting, Text("Still off here. If gob.lin is already on in System Settings, macOS only tells me once I reopen.")) {
                    HStack(spacing: 6) {
                        turnOffScreens
                        Button("Open Settings") { screenRecording.openSettings() }
                            .accessibilityLabel("Open Screen Recording Settings")
                        Button("Reopen gob.lin") { Relaunch.now() }.prominent()
                    }
                }
            }
        }
    }

    /// Gives up on turning Keep shared screens on, so it doesn't go on by itself once access comes.
    private var turnOffScreens: some View {
        Button("Turn Off") { meetings.setKeepScreens(false) }.accessibilityLabel("Turn Off Keep Shared Screens")
    }

    private var speakersLine: String {
        if meetings.learningVoices { return "Learning voices from the meetings you've already named…" }
        let others = meetings.people.filter { !$0.isMe }.count
        switch others {
        case 0: return "I don't know anyone's voice yet. Name a voice in a meeting and I'll remember it."
        case 1: return "I know 1 person by voice."
        default: return "I know \(others) people by voice."
        }
    }

    @ViewBuilder private var statusRow: some View {
        if systemAudio.status == .denied {
            StatusRow(.waiting, Text("**System Audio Recording is off,** so I can only hear your side.")) {
                Button("Open System Settings") { systemAudio.openSettings() }
            }
        } else if meetings.notificationStatus == .denied {
            StatusRow(.waiting, Text("Notifications are off. Recording prompts still appear in the corner.")) {
                Button("Open Notifications") { meetings.openNotificationSettings() }
            }
        } else {
            switch meetings.phase {
            case .recording(let recording): StatusRow(.ready, Text("Recording \(recording.title)."))
            case .processing(let title, _):
                StatusRow(.waiting, Text(meetings.processingDownloads ? meetings.processingLine : "Sorting out who said what in \(title)…"))
            case .failed(let message): StatusRow(.problem, Text(message))
            default:
                StatusRow(.ready, Text(MeetingCopy.ready(downloading: meetings.modelsAheadDownload)).monospacedDigit()) {
                    if let last = meetings.meetings.first {
                        Text("Last: \(last.title), \(last.startedAt.formatted(.relative(presentation: .named)))").lineLimit(1)
                    }
                }
            }
        }
    }
}

/// How long meeting audio is kept, and what the meetings take up.
struct MeetingStorageSection: View {
    @ObservedObject var meetings: MeetingsController
    @State private var audioBytes: Int?
    @State private var screenBytes = 0
    @State private var count = 0
    /// A time chosen that deletes audio already here, until it's confirmed. The menu keeps showing the one in use.
    @State private var shortening: Shortening?
    /// The latest choice being looked into; an earlier one no longer counts.
    @State private var choosing: Task<Void, Never>?

    struct Shortening: Equatable {
        var retention: MeetingAudioRetention
        var due: Set<String>
        var meetings: Int { due.count }

        var title: String { "Delete the audio of \(meetings == 1 ? "1 meeting" : "\(meetings.formatted()) meetings")?" }
        var message: String {
            meetings == 1 ? "It ended more than \(retention.phrase) ago. I'll keep its transcript, names and marks, but you won't be able to play it."
                : "They ended more than \(retention.phrase) ago. I'll keep their transcripts, names and marks, but you won't be able to play them."
        }
    }

    var body: some View {
        Section {
            Picker(selection: Binding(get: { meetings.audioRetention }, set: { choose($0) })) {
                ForEach(MeetingAudioRetention.allCases) { Text($0.title).tag($0) }
            } label: {
                Text("Keep audio")
                Text(meetings.audioRetention == .forever ? "Audio stays until you delete it."
                     : "Transcripts, names and marks stay after the audio goes.").rowDetail()
                Text("Counted from when a meeting ends. I delete audio while I'm running, whether or not Record meetings is on. To keep one meeting's audio whatever you choose here, turn on Keep audio forever on its page in Meetings.")
            }
            .pickerStyle(.menu)
            .confirmationDialog(shortening?.title ?? "", isPresented: Binding(get: { shortening != nil }, set: { if !$0 { shortening = nil } }),
                                presenting: shortening) { shortening in
                Button("Delete Audio", role: .destructive) { choose(shortening.retention, agreed: shortening.due) }
                Button("Cancel", role: .cancel) {}
            } message: { Text($0.message) }
            StatusRow(.ready, Text(storageLine)) {
                Button("Show in Finder") {
                    let root = meetings.library.store.root
                    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(root)
                }
            }
        } header: { CapsHeader("Storage") }
        // A choice still being looked into goes with the page, or it could overrule one made after coming back.
        .onDisappear { choosing?.cancel() }
        .task(id: meetings.meetings) {
            let store = meetings.library.store
            count = await store.list().count
            audioBytes = await store.audioBytes()
            screenBytes = await store.screenBytes()
        }
    }

    /// Applies at once, unless a shorter time would delete audio already here: then it asks, and Cancel changes nothing.
    /// `agreed` is what the person said yes to; more that has come due since asks again.
    private func choose(_ retention: MeetingAudioRetention, agreed: Set<String> = []) {
        choosing?.cancel()
        shortening = nil
        guard retention != meetings.audioRetention else { return }
        guard retention.isShorter(than: meetings.audioRetention) else { return meetings.setAudioRetention(retention) }
        choosing = Task {
            let due = await meetings.audioToDelete(under: retention)
            guard !Task.isCancelled else { return }
            if due.isSubset(of: agreed) { meetings.setAudioRetention(retention) } else { shortening = Shortening(retention: retention, due: due) }
        }
    }

    private var storageLine: String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(audioBytes ?? 0), countStyle: .file)
        let screens = screenBytes > 0 ? " and \(ByteCountFormatter.string(fromByteCount: Int64(screenBytes), countStyle: .file)) of screens" : ""
        switch count {
        case 0: return "No meetings yet."
        case 1: return "1 meeting uses \(size) of audio\(screens)."
        default: return "\(count) meetings use \(size) of audio\(screens)."
        }
    }
}

/// Turning Meetings on, once: the permissions it needs, in first run's setup plate, and the consent note.
struct MeetingsSetupSheet: View {
    @ObservedObject var meetings: MeetingsController
    /// As in the settings above: what Turn On would download can change while this shows.
    @ObservedObject private var speechModels: SpeechModelService
    @ObservedObject private var notes: MeetingNotesModel
    @ObservedObject private var systemAudio = SystemAudioAccess.shared
    let close: () -> Void
    @State private var confirmingForget = false
    @State private var choices: SystemAudioAccess.SetupChoices
    /// Set by previews and captures; otherwise the controller's reading.
    private let previewNotifications: UNAuthorizationStatus?
    @State private var waitingForSystemAudio = false
    /// Holds macOS's prompt open; cancelled when the sheet goes.
    @State private var asking: Task<Void, Never>?

    /// Previews and captures pass the states they want to show. `choices` are the switches a sheet reopened after
    /// a quit starts from.
    init(meetings: MeetingsController, speechModels: SpeechModelService, choices: SystemAudioAccess.SetupChoices = .init(),
         notifications: UNAuthorizationStatus? = nil, close: @escaping () -> Void) {
        _choices = State(initialValue: choices)
        self.meetings = meetings
        self.speechModels = speechModels
        _notes = ObservedObject(wrappedValue: meetings.notes)
        self.close = close
        previewNotifications = notifications
    }

    private var notifications: UNAuthorizationStatus? { previewNotifications ?? meetings.notificationStatus }

    private enum Item { case systemAudio, notifications }

    private var current: Item? {
        if systemAudio.status != .granted { return .systemAudio }
        if notifications != .authorized { return .notifications }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Two permissions, two choices.").font(.cardTitle)
            Text("macOS asks for each permission. I listen while I ask, and keep a call only if you say yes.")
                .font(.row).foregroundStyle(.secondary).padding(.top, 4)
            Plate(padding: 4) {
                VStack(spacing: 0) {
                    row(.systemAudio, symbol: "speaker.wave.2", title: Text("System Audio Recording"),
                        detail: "Lets me hear the other side of the call.",
                        light: systemAudio.status == .granted ? .ready : systemAudioNote != nil ? .waiting : .off,
                        note: systemAudioNote) {
                        if systemAudio.status == .granted { allowed } else if systemAudio.needsReopen {
                            // Notifications can have an Open Settings of its own, for a different pane.
                            Button("Open Settings") { systemAudio.openSettings() }.buttonStyle(.bordered)
                                .accessibilityLabel("Open System Audio Recording Settings")
                            action("Reopen gob.lin", current: current == .systemAudio) { Relaunch.now() }
                        } else {
                            action(waitingForSystemAudio || systemAudio.status == .denied ? "Open System Settings" : "Allow…",
                                   current: current == .systemAudio, perform: askForSystemAudio)
                        }
                    }
                    rule(after: .systemAudio)
                    row(.notifications, symbol: "bell", title: Text("Notifications"),
                        detail: "Tells you when a recording is ready, or stops while you're away.",
                        light: notifications == .authorized ? .ready : .off) {
                        if notifications == .authorized { allowed }
                        else if notifications == .denied {
                            action("Open Settings", current: current == .notifications) {
                                Task { await meetings.allowNotifications() }
                            }
                        } else {
                            action("Allow", current: current == .notifications) {
                                Task { await meetings.allowNotifications() }
                            }
                        }
                    }
                }
            }
            .overlay(alignment: .topTrailing) {
                PeekingGoblin(sprite: .shut, scale: 2).alignmentGuide(.top) { $0[.bottom] }.padding(.trailing, 24)
            }
            .padding(.top, 150)
            CapsHeader("After each call").padding(.leading, 14).padding(.top, 16).padding(.bottom, 4)
            Plate(padding: 4) {
                VStack(spacing: 0) {
                    Toggle(isOn: $choices.writeNotes) {
                        Text("Write notes after each call")
                        // Shown, not behind the ⓘ: it says where the transcript goes, which is what this yes is for.
                        Text(notes.setupNotesDetail).rowDetail()
                    }
                    .toggleStyle(PlateToggleStyle())
                    .disabled(notes.choice == .none && !choices.writeNotes)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    Hairline().padding(.horizontal, 10)
                    Toggle(isOn: $choices.rememberVoices) {
                        Text("Remember voices")
                        Text(MeetingCopy.rememberVoices).rowDetail()
                    }
                    .toggleStyle(PlateToggleStyle())
                    .padding(.horizontal, 10).padding(.vertical, 8)
                }
            }
            Plate {
                Label {
                    Text("**Tell people before I record them.** In some places everyone on a call has to agree, and that part is up to you.")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "person.2").foregroundStyle(.secondary)
                }
                .font(.status)
            }
            .padding(.top, 10)
            HStack(spacing: 10) {
                Text(["Lights flip on as you allow each one.", MeetingCopy.downloads(meetings.downloadsWhenTurnedOn)]
                    .compactMap(\.self).joined(separator: "\n"))
                    .font(.status).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Turn On") {
                    if meetings.rememberVoices && !choices.rememberVoices { confirmingForget = true }
                    else { finishSetup() }
                }
                .confirmationDialog("Turn on recording and forget every voice?", isPresented: $confirmingForget) {
                    Button("Turn On and Forget Voices", role: .destructive) { finishSetup() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("I’ll delete the voiceprints on this Mac. Names in past meetings and copies in iCloud and on other devices stay.")
                }
                .prominent().keyboardShortcut(.defaultAction)
                // Without System Audio Recording I'd only hear one side; if TCC can't be read, don't block.
                .disabled(systemAudio.status != .granted && systemAudio.checkable)
            }
            .closingActions()
            .padding(.top, 22)
        }
        .padding(.horizontal, 32).padding(.top, 26).padding(.bottom, 24)
        .frame(width: 620)
        .caseBackground()
        .task {
            await meetings.refreshNotificationStatus()
            systemAudio.refresh()
            notes.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            systemAudio.cameForward()
            if systemAudio.status == .granted { waitingForSystemAudio = false }
            notes.refresh()
            Task { await meetings.refreshNotificationStatus() }
        }
        // A quit from here saves the switches for the sheet the next launch opens.
        .onChange(of: choices, initial: true) { systemAudio.setupChoices = choices }
        .onDisappear {
            asking?.cancel()
            systemAudio.leftSetup()
        }
    }

    /// The amber line under System Audio Recording while it's being asked for.
    private var systemAudioNote: String? {
        if systemAudio.status == .granted { return nil }
        if systemAudio.needsReopen { return "Still off here. If gob.lin is already on in System Settings, macOS only tells me once I reopen." }
        guard waitingForSystemAudio else { return nil }
        return systemAudio.settingsOpened
            ? "Waiting for System Settings. Flip gob.lin on. If macOS offers Quit & Reopen, say yes and I'll pick up here."
            : "Waiting for macOS to ask. Choose Allow and I'll notice."
    }

    /// The first press raises macOS's prompt and waits for the answer; after that the button opens System Settings.
    private func askForSystemAudio() {
        guard !waitingForSystemAudio else { return systemAudio.openSettings() }
        waitingForSystemAudio = true
        asking = Task { await systemAudio.request() }
    }

    /// Apply the choices only after any requested deletion has been confirmed.
    private func finishSetup() {
        if !choices.rememberVoices { meetings.setRememberVoices(false) }
        meetings.setupFinished = true
        notes.afterEachCall = choices.writeNotes
        meetings.setEnabled(true)
        if choices.rememberVoices { meetings.setRememberVoices(true) }
        close()
    }

    private var allowed: some View {
        Label("Allowed", systemImage: "checkmark").font(.status.weight(.medium)).foregroundStyle(GoblinBrand.mossText)
    }

    @ViewBuilder private func action(_ title: String, current: Bool, perform: @escaping () -> Void) -> some View {
        if current { Button(title, action: perform).prominent() } else { Button(title, action: perform).buttonStyle(.bordered) }
    }

    @ViewBuilder private func rule(after item: Item) -> some View {
        // Beside the tinted current row the rule would run into its corner.
        if current != item, current != .notifications {
            Hairline().padding(.leading, 110).padding(.trailing, 12)
        }
    }

    private func row<Trailing: View>(_ item: Item, symbol: String, title: Text, detail: String, light: LightState, note: String? = nil,
                                     @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 12) {
            VStack(spacing: 5) {
                StatusLight(state: light)
                Text(light == .ready ? "ON" : light == .waiting ? "WAIT" : "OFF")
                    .font(.system(size: 9, weight: .semibold)).tracking(0.7).foregroundStyle(.secondary)
            }
            .frame(width: 40)
            Image(systemName: symbol).font(.system(size: 15)).foregroundStyle(.secondary)
                .frame(width: 30, height: 30)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                title.font(.row.weight(.semibold))
                Text(detail).font(.status).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let note {
                    Text(note).font(.status).foregroundStyle(GoblinBrand.candle).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
                }
            }
            // The buttons keep their size and the words take the rest, so neither squeezes the other.
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) { trailing() }.fixedSize().padding(.leading, 8)
        }
        .padding(.vertical, 11).padding(.leading, 8).padding(.trailing, 12)
        .background(current == item ? AnyShapeStyle(GoblinBrand.selection) : AnyShapeStyle(.clear),
                    in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}
