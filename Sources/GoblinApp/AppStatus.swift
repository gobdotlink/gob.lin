import GoblinCore
import SwiftUI

/// The one-line status shown with a light in the popover header and the Settings sidebar.
struct AppStatus {
    var light: LightState
    var title: String
    var detail: String
}

extension AppModel {
    var status: AppStatus {
        // "Parakeet v3" fits the sidebar foot; the full name is on the Model page.
        let model = speechModels.selectedModel.name.replacingOccurrences(of: " TDT", with: "")
        if diagnostics.hasWarning {
            let count = diagnostics.warnings.count
            return AppStatus(light: .waiting, title: "Needs attention", detail: count == 1 ? "1 thing" : "\(count) things")
        }
        switch speechModels.state {
        case .ready: return AppStatus(light: .ready, title: "Ready", detail: "\(model) · on this Mac")
        case .unloaded: return AppStatus(light: .ready, title: "Ready", detail: "\(model) wakes when you talk")
        case .preparing, .unloading, .cancelling: return AppStatus(light: .waiting, title: "Getting ready", detail: "Preparing \(model)")
        case .failed: return AppStatus(light: .problem, title: "Model failed", detail: "Retry in Advanced")
        case .notPrepared, .cancelled, .stopped: return AppStatus(light: .off, title: "Not loaded", detail: "Prepare it in Advanced")
        }
    }

    /// Opens the window that fixes a warning. Nil when there is nothing to open.
    func fix(for failure: DiagnosticFailure) -> (title: String, action: () -> Void)? {
        switch failure.area {
        case .microphone, .permissions: ("Open Setup…", { [weak self] in self?.permissions.showOnboarding() })
        case .model: ("Open Speech Models", { [weak self] in self?.openSettings(.advanced) })
        case .rewrite: ("Open AI Cleanup", { [weak self] in self?.openSettings(.cleanup) })
        case .hotkeys: ("Open General Settings", { [weak self] in self?.openSettings(.general) })
        case .history: ("Open History", { [weak self] in self?.openHistory() })
        // Their copy says the dictation is waiting in History.
        case .insertion, .trimming: ("Open History", { [weak self] in self?.openHistory(.withWarnings) })
        case .dictionary: ("Open Dictionary", { [weak self] in self?.openSettings(.dictionary) })
        case .secureInput, .settings, .application: nil
        }
    }

    /// The main window on the page it was last on, or setup while that's open.
    func showMainWindow() {
        if permissions.isSettingUp { permissions.showOnboarding() } else { openWindow?("settings") }
    }

    func openSettings(_ section: SettingsSection) {
        settingsSelection = section
        openWindow?("settings")
    }

    /// Open Speech Models at the choice for recordings, wherever the page was.
    func openRecordingModel() {
        showsRecordingModel = true
        openSettings(.advanced)
    }

    /// Open Writing with `profile` selected.
    func openProfile(_ profile: String, page: SettingsSection = .profiles) {
        cleanupProfileFocus = profile
        cleanupProfileRequest = UUID()
        openSettings(page)
    }

    /// Changes one saved profile, from the menu bar.
    func editProfile(_ id: String, _ change: (inout CleanupProfile) -> Void) {
        var profiles = profileRouter.profiles
        guard var profile = profiles.profile(id) else { return }
        change(&profile)
        profiles.put(profile)
        do { try CleanupProfileStore.save(profiles, defaults: defaults) } catch { showFailure(.settingsSaveFailed) }
    }

    /// The Meetings page, on `meetingID` when given; `askWho` opens Who's this? on its first voice without a name.
    func openMeeting(_ meetingID: String? = nil, askWho: Bool = false) {
        if let meetingID { meetings.show(meetingID: meetingID, askWho: askWho) }
        openSettings(.meetings)
    }

    /// Adds the meetings in files someone shared, from Finder, Mail or AirDrop, one after the other, and shows the last.
    func openSharedMeetings(_ files: [URL]) {
        sharedMeetingsToOpen += files
        guard openWindow != nil, !openingSharedMeetings else { return }
        openingSharedMeetings = true
        Task {
            defer { openingSharedMeetings = false }
            var added: String?
            while !sharedMeetingsToOpen.isEmpty {
                let file = sharedMeetingsToOpen.removeFirst()
                do { added = try await meetings.library.store.openSharedMeeting(file) } catch {
                    NSApp.activate()
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "I couldn't open “\(file.deletingPathExtension().lastPathComponent)”"
                    alert.informativeText = error.localizedDescription
                    alert.runModal()
                }
                // The first meeting is what puts Meetings in the Library, so there's a page to show it on only after this.
                // More files can arrive meanwhile, so it's inside the loop.
                if sharedMeetingsToOpen.isEmpty, added != nil { await meetings.refreshList().value }
            }
            guard let added else { return }
            NotificationCenter.default.post(name: .meetingsEdited, object: nil)
            openMeeting(added)
        }
    }

    /// The Recordings page, on `id` when given.
    func openRecording(_ id: UUID? = nil) {
        if let id { recordings.focusedID = id }
        openSettings(.recordings)
    }

    /// The Recordings page with the file picker or the paste sheet up, from the menu bar.
    func importRecording(link: Bool) {
        openRecording()
        // Once the window is there to hold it.
        Task { if link { recordings.linkRequest = .new } else { recordings.chooseFiles() } }
    }

    func openHistory(_ filter: HistoryFilter = .all, focus: UUID? = nil) {
        history.section = .dictations
        history.filter = filter
        if focus != nil { history.searchText = "" }
        historyFocus = focus
        openSettings(.history)
    }
}

extension DiagnosticFailure {
    /// A short title and one plain sentence for the popover's problem modules.
    var plainWords: (title: String, detail: String) {
        switch self {
        case .microphonePermissionMissing: ("Microphone access is off", "I can't hear you until you allow it.")
        case .microphoneUnavailable: ("No microphone", "Plug one in, or pick another in Audio settings.")
        case .microphoneCaptureFailed: ("The microphone stopped", "Check the device, then try again.")
        case .microphoneMuted: ("The microphone is silent", "Unmute it or raise its input volume, then try again.")
        case .requiredPermissionsMissing, .insertionPermissionMissing: ("Accessibility is off", "I can't type for you or notice the talk key until you allow it.")
        case .hotkeyUnavailable: ("The talk key isn't working", "Check it in General settings.")
        case .pasteShortcutUnavailable: ("Paste Last Dictation shortcut isn't working", "Use Paste Last Dictation in the menu bar instead.")
        case .secureInputEnabled: ("Secure Input is on", "An app is guarding a password field, so modifier-only talk keys wait until it's done.")
        case .modelUnavailable, .modelLoadFailed: ("The speech model isn't ready", "Retry it in Advanced.")
        case .transcriptionFailed: ("A dictation couldn't be transcribed", "The recording is in History.")
        case .silenceTrimmingFailed: ("A recording couldn't be prepared", "It's in History if you want to retry.")
        case .rewriteConfiguration: ("Cleanup isn't set up", "Finish it in Writing › AI Cleanup, or turn it off.")
        case .rewriteTimeout, .rewriteTransport, .rewriteHTTPStatus, .rewriteInvalidResponse:
            ("Cleanup didn't work", "Your words went in as you said them.")
        case .insertionNotAcknowledged:
            ("Check the last dictation", "The app didn't confirm delivery. Check before pasting again.")
        case .insertionTargetChanged, .insertionClipboardBusy, .insertionFailed:
            ("A dictation didn't go in", "It's waiting in History.")
        case .noTranscriptAvailable: ("Nothing to paste yet", "Dictate something first.")
        case .historyUnavailable, .historySaveFailed, .historyOperationFailed: ("History had a problem", "Open History to see what happened.")
        case .dictionaryUnavailable: ("The dictionary couldn't load", "Your entries are untouched.")
        case .settingsSaveFailed: ("A setting didn't save", "Try again in Settings.")
        case .applicationFailed: ("Something went wrong", "Diagnostics has the details.")
        }
    }
}
