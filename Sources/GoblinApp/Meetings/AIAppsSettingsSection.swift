import AppKit
import GoblinMeetings
import SwiftUI

/// Whether Claude Code, Codex (with ChatGPT for Mac) and the Claude app have gob.lin's server, adding or removing it, and
/// what every app that has it may do with recordings.
@MainActor
final class AIAppsModel: ObservableObject {
    struct Failure: Equatable {
        var app: AIApp
        var connecting: Bool
        var message: String
    }

    @Published private(set) var states: [AIApp: AIAppConnectionState] = [:]
    @Published private(set) var busy: Set<AIApp> = []
    @Published private(set) var failure: Failure?
    /// The Claude processes that were running when its settings changed. Claude reads them at launch, so until those
    /// quit, a connection isn't used yet and a disconnected session can still read.
    @Published private(set) var claudeSessions: Set<pid_t> = []
    var claudeNeedsReopen: Bool { !claudeSessions.isEmpty }

    let command: [String]
    private let defaults: UserDefaults
    /// Off for previews and captures, which show set states instead of this Mac's.
    private var discovers = true

    init(defaults: UserDefaults, executable: URL? = Bundle.main.executableURL) {
        self.defaults = defaults
        command = AIAppConnections.serverCommand(executable: (executable ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath())
    }

    func usePreview(_ states: [AIApp: AIAppConnectionState], failure: Failure? = nil) {
        discovers = false
        self.states = states
        self.failure = failure
    }

    /// Whether a connected app can read synced meetings while Record meetings is off. Off until turned on here, so
    /// apps connected earlier don't silently gain access when Sync Meetings is enabled.
    var readsSyncedMeetings: Bool {
        get { defaults.bool(forKey: MCPLibraryAccess.syncedMeetingsKey) }
        set {
            objectWillChange.send()
            defaults.set(newValue, forKey: MCPLibraryAccess.syncedMeetingsKey)
        }
    }

    /// Whether a connected app can read recordings. Off until someone turns it on here, also for apps connected before
    /// there was a choice. The server asks on every call, so turning it off stops a session that's already running.
    var readsRecordings: Bool {
        get { defaults.bool(forKey: MCPLibraryAccess.recordingsKey) }
        set {
            objectWillChange.send()
            defaults.set(newValue, forKey: MCPLibraryAccess.recordingsKey)
            // Adding was a yes on top of this one, so it's asked for again rather than coming back by itself.
            if !newValue { defaults.set(false, forKey: MCPLibraryAccess.importsKey) }
        }
    }

    /// Whether a connected app can also add recordings, which takes reading them.
    var addsRecordings: Bool {
        get { readsRecordings && defaults.bool(forKey: MCPLibraryAccess.importsKey) }
        set {
            objectWillChange.send()
            defaults.set(newValue && readsRecordings, forKey: MCPLibraryAccess.importsKey)
        }
    }

    func refresh() async {
        guard discovers else { return }
        let command = command
        await withTaskGroup(of: (AIApp, AIAppConnectionState).self) { group in
            for app in AIApp.allCases where !busy.contains(app) {
                group.addTask { (app, await AIAppConnections.state(app, command: command)) }
            }
            for await (app, state) in group where !Task.isCancelled { states[app] = state }
        }
        // The page went away or was replaced: a lookup cut short reads as not connected, and the next page looks again.
        guard !Task.isCancelled else { return }
        claudeSessions = claudeSessions.filter { NSRunningApplication(processIdentifier: $0)?.isTerminated == false }
        // Put right elsewhere (in the app, or by hand) since it failed here.
        if let failure, let state = states[failure.app], failure.connecting ? state == .connected : !state.isRegistered { self.failure = nil }
    }

    func connect(_ app: AIApp) { change(app, connecting: true) }
    func disconnect(_ app: AIApp) { change(app, connecting: false) }

    private func change(_ app: AIApp, connecting: Bool) {
        guard discovers, !busy.contains(app) else { return }
        busy.insert(app)
        failure = nil
        let command = command
        Task {
            do {
                if connecting { try await AIAppConnections.connect(app, command: command) } else { try await AIAppConnections.disconnect(app) }
                if app == .claudeDesktop {
                    claudeSessions.formUnion(NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleIdentifier ?? "").map(\.processIdentifier))
                }
            } catch {
                failure = Failure(app: app, connecting: connecting, message: error.localizedDescription)
            }
            states[app] = await AIAppConnections.state(app, command: command)
            busy.remove(app)
        }
    }
}

/// Settings › Meeting Recording › AI apps.
struct AIAppsSettingsSection: View {
    @ObservedObject var model: AIAppsModel
    /// Meetings are readable while Record meetings is on, or while Sync Meetings and the sync-only opt-in are both on.
    let recordMeetings: Bool
    let syncMeetings: Bool
    @State private var confirmingAdds = false

    private var meetingsOn: Bool {
        MCPLibraryAccess.meetingsReadable(recordMeetings: recordMeetings, syncMeetings: syncMeetings,
                                          syncedMeetingsShared: model.readsSyncedMeetings)
    }

    var body: some View {
        Section {
            ForEach(AIApp.allCases) { app in
                LabeledContent {
                    control(app)
                } label: {
                    HStack(spacing: 8) {
                        AppIcon(bundleIdentifier: app.bundleIdentifier, size: 18, symbol: "terminal")
                        Text(app.title)
                    }
                    Text(line(app)).rowDetail()
                    if app == .codex { Text("Codex, the Codex app and ChatGPT for Mac share one setting, so this connects all three.") }
                }
            }
            if !recordMeetings && syncMeetings {
                Toggle(isOn: Binding(get: { model.readsSyncedMeetings }, set: { model.readsSyncedMeetings = $0 })) {
                    Text("Let AI apps read meetings")
                    Text("All meetings on this Mac, including those synced via iCloud. Connected apps can send what they read to their providers.").rowDetail()
                    Text("Transcripts, notes, marks and the text on shared screens for every meeting on this Mac, while Record meetings is off and Sync Meetings is on. It goes for every app with gob.lin added, including ones you add yourself, and never includes audio or shared screen images. Turning it off works at once, even in a session that's already open; what an app has read stays with it.")
                }
            }
            Toggle(isOn: Binding(get: { model.readsRecordings }, set: { model.readsRecordings = $0 })) {
                Text("Let AI apps read recordings")
                Text("Transcripts, summaries and pictures. Connected apps can send what they read to their providers.").rowDetail()
                Text("Every recording, with its title, link and the names you gave its voices, but never the audio or video. It goes for every app with gob.lin added, including ones you add yourself. Turning it off works at once, even in a session that's already open; what an app has read stays with it.")
            }
            Toggle(isOn: Binding(get: { model.addsRecordings }, set: { on in
                if on { confirmingAdds = true } else { model.addsRecordings = false }
            })) {
                Text("Let AI apps add recordings")
                Text(model.readsRecordings ? "YouTube videos start right away. For files and other links, I ask you first in Recordings."
                                           : "Turn on reading recordings first.").rowDetail()
                Text("This works while gob.lin is open. What they add shows up in Recordings, where you can stop or delete it; they can't change or delete anything themselves. With Summarize new recordings on, each one's transcript and selected pictures go to your chosen notes provider, as for any new recording.")
            }
            .disabled(!model.readsRecordings)
            .confirmationDialog("Let AI apps add recordings?", isPresented: $confirmingAdds) {
                Button("Turn On") { model.addsRecordings = true }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(Self.addingMeans)
            }
            statusRow
        } header: { CapsHeader("AI apps") } footer: {
            Text("Connecting adds gob.lin to the app's MCP servers; Copy Command lets you add it to another app yourself. The app then reads whenever it chooses, usually when you ask about something, and can send what it reads to its provider: usually Anthropic or OpenAI, or the gateway you've set in that app.")
            Text("While Record meetings is on, or while Sync Meetings and Let AI apps read meetings are on, it can list and search your meetings, and read transcripts, notes and the text on shared screens. Recordings stay out until you turn them on here. It never gets the audio, and can't change or delete anything.")
            Text("Disconnect takes gob.lin out of the app's settings; quit the app to end a session it already started.")
        }
        .task { await model.refresh() }
        // Back from the app or Terminal: see whether it was connected or removed there.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refresh() }
        }
    }

    @ViewBuilder private func control(_ app: AIApp) -> some View {
        if model.busy.contains(app) {
            ProgressView().controlSize(.small).accessibilityLabel("Changing \(app.title)")
        } else {
            switch model.states[app] {
            case .connected?: Button("Disconnect") { model.disconnect(app) }
            case .connectedElsewhere?, .disabled?:
                HStack(spacing: 8) {
                    Button("Disconnect") { model.disconnect(app) }
                    Button("Connect") { model.connect(app) }
                }
            case .notConnected?: Button("Connect") { model.connect(app) }
            case .notInstalled?, nil: Button("Connect") {}.disabled(true)
            }
        }
    }

    private func line(_ app: AIApp) -> String {
        switch model.states[app] {
        case nil: return "Looking…"
        case .notInstalled?: return "Not installed on this Mac."
        case .notConnected?:
            if app == .claudeDesktop && model.claudeNeedsReopen { return "Disconnected. Quit Claude to end any session it may still have." }
            return "Not connected. Once it is, it can send what it reads to its provider, usually \(app.company)."
        case .disabled?: return "Added, but turned off in Codex. Connect turns it back on."
        case .connectedElsewhere(let path)?:
            if FileManager.default.fileExists(atPath: path) { return "Connected to another copy of gob.lin. Connect points it at this one." }
            return "Set up for a copy of gob.lin that's gone. Connect points it at this one."
        case .connected?:
            if app == .claudeDesktop && model.claudeNeedsReopen { return "Connected. Quit and reopen Claude to use it." }
            return readable.map { "Connected. It can search and read your \($0)." } ?? "Connected, but there's nothing it can read yet."
        }
    }

    /// What a connected app can read now; nil when that's nothing.
    private var readable: String? {
        switch (meetingsOn, model.readsRecordings) {
        case (true, true): "meetings and recordings"
        case (true, false): "meetings"
        case (false, true): "recordings"
        case (false, false): nil
        }
    }

    @ViewBuilder private var statusRow: some View {
        // Only entries that can start a server: another copy that's gone can't.
        let connected = AIApp.allCases.filter { app in
            switch model.states[app] {
            // Claude connected while it was open can't read until it's reopened.
            case .connected?: !(app == .claudeDesktop && model.claudeNeedsReopen)
            case .connectedElsewhere(let path)?: FileManager.default.fileExists(atPath: path)
            default: false
            }
        }
        if model.states.isEmpty {
            StatusRow(.off, Text("Looking for AI apps…")) { copyButton }
        } else if let failure = model.failure {
            StatusRow(.problem, Text("I couldn't \(failure.connecting ? "connect" : "disconnect") \(failure.app.title). \(failure.message)")) { copyButton }
        } else if connected.isEmpty {
            StatusRow(model.claudeNeedsReopen ? .waiting : .off,
                      Text(model.claudeNeedsReopen
                           ? (model.states[.claudeDesktop]?.isRegistered == true ? "Quit and reopen Claude to use the connection."
                                                                                 : "No AI app is connected. Quit Claude to end any session it may still have.")
                           : "None of these apps is connected.")) { copyButton }
        } else {
            let apps = ListFormatter.localizedString(byJoining: connected.map(\.title))
            if let readable {
                StatusRow(.ready, Text("\(apps) can read your \(readable)"
                                       + (model.addsRecordings ? ", and add recordings." : ", never change them.")
                                       + claudeReopen)) { copyButton }
            } else {
                let offReason = syncMeetings
                    ? "Meeting and recording access is off."
                    : "Record meetings and recordings are both off."
                StatusRow(.off, Text("\(apps) can't read anything: \(offReason)" + claudeReopen)) { copyButton }
            }
        }
    }

    /// What saying yes to adding allows, in the question that asks. The Recordings page asks about everything else.
    static let addingMeans = "Any app with gob.lin added can then have me fetch and transcribe YouTube videos without asking you. I'll still ask in Recordings before adding a file or fetching any other link. With Summarize new recordings on, each one's transcript and selected pictures go to your chosen notes provider, never the video itself."

    /// Claude changed while it was open: what reopening it does.
    private var claudeReopen: String {
        guard model.claudeNeedsReopen else { return "" }
        return model.states[.claudeDesktop]?.isRegistered == true ? " Claude reads it once you reopen it." : " Quit Claude to end any session it may still have."
    }

    /// For any other app that takes MCP servers.
    private var copyButton: some View {
        Button("Copy Command") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(AIAppConnections.shellCommand(model.command), forType: .string)
        }
        .help("The command that starts gob.lin's server, for another app that takes MCP servers.")
    }
}
