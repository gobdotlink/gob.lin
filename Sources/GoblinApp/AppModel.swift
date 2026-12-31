import AppKit
import AVFoundation
import Combine
import GoblinCore
import GoblinEngines
import GoblinMeetings
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    let defaults: UserDefaults
    let servicesEnabled: Bool
    let overlay = OverlayController()
    let processor = TranscriptPostprocessor()
    private let rewriteCredentials = RewriteCredentials()
    /// Picks each take's profile: placed apps, a decision model's guesses, then Everywhere.
    let profileRouter: ProfileRouter
    private let projectDetector = ProjectDetector()
    let diagnostics: DiagnosticsModel
    let dictionary: DictionaryModel
    let history: HistoryModel
    let historySync: HistorySyncModel
    let meetingsSync: MeetingsSyncModel
    let permissions: PermissionModel
    let hotkeys: HotkeyService
    let insertion: TextInsertionService
    let pasteboard: NSPasteboard
    private let editWatcher = PostPasteWatcher()
    private var pendingEditObservationID: UUID?
    let audioPreview: AudioPreviewModel
    let microphones: MicrophonesModel
    let speechModels: SpeechModelService
    /// Dictation first: meeting chunks wait while a take runs from key-down to insertion.
    let speechPriority = SpeechPriorityGate()
    let meetings: MeetingsController
    /// Files and links brought in to read, search and play. Works with Meetings off.
    let recordings: RecordingsController
    /// Tracks incremental export revisions and `export.rev` marker for ready meetings and recordings.
    let exportLedger: LibraryExportLedger?
    private var lastExportAccess: LibraryExportAccess?
    /// Treasures found by using gob.lin, and the one a day the overlay celebrates.
    let hoard: HoardModel
    /// The meeting's overlay questions, the Sidekick and ⌃⌥M.
    private var meetingSurfaces: MeetingSurfaces?
    /// ⌃⌥B, which brings the menu-bar icon back into view.
    private var menuBarHotkey: MeetingHotkey?
    let updates = UpdateChecker()
    @Published var mascotState: MascotState = .idle
    @Published var settingsSelection: SettingsSection? = .general
    /// Where the Meetings or Recordings page should open, once it's there; see `openLibrary`.
    @Published var libraryMoment: LibraryMoment?
    private(set) lazy var librarySearch = LibrarySearchModel(library: LibrarySearch(meetings: meetings.library.store, recordings: recordings.store),
                                                             notes: meetings.notes, servicesEnabled: servicesEnabled) { [weak self] in self?.showsMeetings ?? false }
    /// The profile the Cleanup page opens on; see `openProfile`.
    @Published var cleanupProfileFocus: String?
    /// New for each request, so asking for the same profile again reopens it on that profile.
    @Published var cleanupProfileRequest = UUID()
    /// Speech Models should open at the choice for recordings; see `openRecordingModel`.
    @Published var showsRecordingModel = false
    @Published var lastTranscript: String?
    /// Keep the output out of Paste Last, menu snapshots and the overlay's notice queue.
    @Published private var unsavedCommand: CommandResult?
    var unsavedCommandID: UUID? { unsavedCommand?.id }
    /// A dictation History should select when it opens, e.g. from a popover row.
    @Published var historyFocus: UUID?
    /// Set by the app scene: opens a window by id and brings gob.lin forward.
    var openWindow: ((String) -> Void)? {
        didSet { if !sharedMeetingsToOpen.isEmpty { openSharedMeetings([]) } }
    }
    /// Files opened before there was a window to show them in: opening one launches gob.lin.
    var sharedMeetingsToOpen: [URL] = []
    var openingSharedMeetings = false
    /// Set by the popover while it's open, so the right-click menu can close it first.
    var closePopover: (() -> Void)?
    weak var practice: DictationPractice?
    private var pressedInSetup = false
    private var subscriptions: Set<AnyCancellable> = []
    private var pastePanel: PasteHistoryPanel?
    private var insertionTask: Task<Void, Never>?
    private let processingQueue = DictationProcessingQueue()
    /// Counts insertions, so a take can tell whether an earlier one pasted after it read its field.
    private var insertions = 0
    private var dictationSessions: [UUID: DictationSession] = [:]
    private let capture = AudioCaptureService.shared
    private let captureDirectory: URL?
    private let feedback: FeedbackSounds?
    private var activeCapture: ActiveDictation?
    /// Selection at command key-down, shared by tap and hold until recording starts.
    private var commandAtKeyDown: DictationSession?
    private var liveSessions: [UUID: ActiveDictation] = [:]
    private var captureDrainTask: Task<Void, Never>?
    private var shuttingDown = false
    private var appliedConfiguration: Configuration?
    private var warmTask: Task<Void, Never>?
    /// When the talk key went down for a take that hasn't begun yet; the take's audio can start from here.
    private var keyDownAt: Date?
    /// That take's, if it's a dictation.
    private var probe: RewriteProbe?
    /// The microphone the last take opened, kept across launches so the next take can say when it changes.
    private var lastMicrophoneUID: String? {
        get { defaults.string(forKey: "audio.lastMicrophoneUID") }
        set { defaults.set(newValue, forKey: "audio.lastMicrophoneUID") }
    }

    init(dataDirectory: URL? = nil, defaults: UserDefaults = .standard, servicesEnabled: Bool = true,
         diagnosticEnvironment: DiagnosticEnvironment? = nil) {
        let launch = Date()
        self.defaults = defaults
        self.servicesEnabled = servicesEnabled
        profileRouter = ProfileRouter(defaults: defaults)
        Self.saveFirstProfiles(defaults)
        captureDirectory = dataDirectory?.appendingPathComponent("Captures", isDirectory: true)
        feedback = servicesEnabled ? GoblinBrand.assetDirectory.map { FeedbackSounds(directory: $0) } : nil
        speechModels = SpeechModelService(defaults: defaults)
        let meetingsRoot = dataDirectory?.appendingPathComponent("Meetings", isDirectory: true) ?? MeetingStorage.root
        let recordingsRoot = dataDirectory?.appendingPathComponent("Recordings", isDirectory: true) ?? RecordingStore.defaultRoot
        let exportDataDirectory = dataDirectory ?? LibraryExportLedger.defaultDataDirectory
        let exportMeetingsFlag = DefaultsFlag(defaults, key: MeetingsController.enabledKey)
        let exportSyncedMeetingsFlag = DefaultsFlag(defaults, key: MCPLibraryAccess.syncedMeetingsKey)
        let exportRecordingsFlag = DefaultsFlag(defaults, key: MCPLibraryAccess.recordingsKey)
        let exportLedger: LibraryExportLedger? = servicesEnabled ? LibraryExportLedger(
            dataDirectory: exportDataDirectory,
            meetingsRoot: meetingsRoot,
            recordingsRoot: recordingsRoot,
            access: {
                let meetingsAllowed = exportMeetingsFlag.value
                    || (exportSyncedMeetingsFlag.value && LibraryExportAccess.meetingsSyncEnabled(in: meetingsRoot))
                return LibraryExportAccess(meetings: meetingsAllowed, recordings: exportRecordingsFlag.value)
            }
        ) : nil
        self.exportLedger = exportLedger
        meetings = MeetingsController(defaults: defaults, servicesEnabled: servicesEnabled, speechModels: speechModels,
                                      gate: speechPriority, root: meetingsRoot, exportLedger: exportLedger)
        let remembersRecordings = DefaultsFlag(defaults, key: RecordingsController.rememberVoicesKey)
        recordings = RecordingsController(defaults: defaults, servicesEnabled: servicesEnabled,
                                          store: RecordingStore(root: recordingsRoot,
                                                                voices: meetings.library.voices, remembersVoices: { remembersRecordings.value },
                                                                exportLedger: exportLedger),
                                          notes: meetings.notes, speechModels: speechModels, gate: speechPriority)
        diagnostics = DiagnosticsModel(environment: diagnosticEnvironment, logDirectory: dataDirectory?.appendingPathComponent("logs", isDirectory: true))
        history = HistoryModel(directory: dataDirectory, defaults: defaults)
        historySync = HistorySyncModel(history: history, enabled: servicesEnabled)
        history.sync = historySync
        meetingsSync = MeetingsSyncModel(meetings: meetings, host: historySync)
        let dictionaryRepository = dataDirectory.map { DictionaryRepository(url: $0.appendingPathComponent("dictionary.json")) } ?? .applicationDefault
        dictionary = DictionaryModel(repository: dictionaryRepository, defaults: defaults)
        hoard = HoardModel(defaults: defaults, history: history, meetings: meetings, dictionary: dictionary, recordings: recordings)
        // Meeting transcripts read the same words when they're shown, from disk, so an edit applies to the next render.
        MeetingVocabulary.dictionary = { (try? dictionaryRepository.load()) ?? [] }
        meetings.vocabulary = { [dictionary] in dictionary.entries.map(\.spelling) }
        recordings.vocabulary = meetings.vocabulary
        recordings.meetingIsRecording = { [meetings] in meetings.isRecording }
        recordings.peopleChanged = { [meetings] in
            let before = meetings.people
            meetings.refreshPeople()
            if meetings.people != before { meetings.recheckVoices() }
        }
        meetings.$people.dropFirst().sink { [recordings] _ in recordings.lookAgainAtVoices() }.store(in: &subscriptions)
        meetings.forgetRecordingVoices = { [recordings] in try await recordings.forgetVoices() }
        permissions = PermissionModel(snapshot: servicesEnabled ? nil : .init(microphone: .notDetermined, accessibility: false, inputMonitoring: false), monitorSystem: servicesEnabled, diagnostics: diagnostics)
        pasteboard = servicesEnabled ? .general : .withUniqueName()
        insertion = TextInsertionService(pasteboard: pasteboard, defaults: defaults, registerShortcuts: servicesEnabled)
        hotkeys = HotkeyService(permissions: permissions, insertion: insertion, defaults: defaults, monitorSystem: servicesEnabled, diagnostics: diagnostics)
        audioPreview = AudioPreviewModel(monitorSystem: servicesEnabled, diagnostics: diagnostics)
        microphones = servicesEnabled ? MicrophonesModel(defaults: defaults, diagnostics: diagnostics)
            : MicrophonesModel(devices: [InputDevice(id: 0, uid: "preview-input", name: "MacBook Pro Microphone", kind: .builtIn),
                                         InputDevice(id: 1, uid: "preview-webcam", name: "Desk Webcam", kind: .usb)],
                               defaultUID: "preview-webcam", defaults: defaults)
        // Views observe the child models they show. Forwarding every child change here re-rendered
        // each open window whole, many times a second.
        diagnostics.$activeFailures.sink { [weak self] _ in
            Task { @MainActor in self?.synchronizeMascot() }
        }.store(in: &subscriptions)
        overlay.model.$phase.removeDuplicates().sink { [weak self] _ in
            Task { @MainActor in self?.synchronizeMascot() }
        }.store(in: &subscriptions)
        // The poll publishes only changes, but it is also how a microphone coming or going shows in
        // diagnostics and how the warm microphone follows a new default device.
        permissions.onRefresh = { [weak self] in
            guard let self, !self.shuttingDown else { return }
            self.microphones.checkLid()
            self.refreshDiagnostics()
            self.applyWarmMicrophone()
        }
        permissions.$snapshot.sink { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshDiagnostics()
                self.applyWarmMicrophone()
            }
        }.store(in: &subscriptions)
        speechModels.$state.sink { [weak self] state in
            Task { @MainActor in
                guard let self, !self.shuttingDown else { return }
                self.refreshDiagnostics()
                self.hotkeys.engineConnected = state == .ready
                if case .failed = state { self.showFailure(.modelLoadFailed) }
                else if state == .ready { self.diagnostics.resolve(.model) }
            }
        }.store(in: &subscriptions)
        hotkeys.$secureInput.sink { [weak self] secure in
            Task { @MainActor in
                guard let self, !self.shuttingDown else { return }
                self.refreshDiagnostics()
                // A keyed talk key still works while another app has Secure Input on; only refused takes say so.
                if secure, !self.hotkeys.shortcut.worksUnderSecureInput { self.showFailure(.secureInputEnabled) }
            }
        }.store(in: &subscriptions)
        hotkeys.$lastFailure.combineLatest(insertion.$shortcutFailure).map { $0 ?? $1 }.removeDuplicates().sink { [weak self] failure in
            Task { @MainActor in
                guard let self, !self.shuttingDown else { return }
                if let failure { self.showFailure(failure) }
                else { self.diagnostics.resolve(.hotkeys) }
            }
        }.store(in: &subscriptions)
        insertion.$watchEdits.sink { [weak self] watchEdits in
            Task { @MainActor in
                if !watchEdits {
                    self?.pendingEditObservationID = nil
                    self?.editWatcher.cancel()
                }
            }
        }.store(in: &subscriptions)
        insertion.$outcome.sink { [weak self] outcome in
            // Command Mode reports its own errors. Dictation recovery would point at unrelated History.
            guard self?.insertion.insertingCommand != true else { return }
            let recovery: OverlayNotice.PasteRecovery = self?.insertion.pastingFromHistory == true ? .pasteSelection : .pasteLast
            Task { @MainActor in
                guard let self, !self.shuttingDown else { return }
                switch outcome {
                case .failure(.pasteShortcutUnavailable): break
                case .failure(let failure): self.showFailure(failure, pasteRecovery: recovery)
                case .success, .unverified, .readyToPaste, .replacedWithClipboardRecovery: self.diagnostics.resolve(.insertion)
                case .idle, .pending: break
                }
            }
        }.store(in: &subscriptions)
        history.$lastFailure.sink { [weak self] failure in
            Task { @MainActor in
                guard let self, !self.shuttingDown else { return }
                if let failure { self.showFailure(failure) }
                else if self.history.pending.isEmpty { self.diagnostics.resolve(.history) }
            }
        }.store(in: &subscriptions)
        dictionary.$lastFailure.sink { [weak self] failure in
            Task { @MainActor in
                guard let self, !self.shuttingDown else { return }
                if let failure { self.showFailure(failure) }
                else if self.dictionary.available { self.diagnostics.resolve(.dictionary) }
            }
        }.store(in: &subscriptions)
        // Posted on whichever thread changed a default, and CloudKit changes some off the main one.
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.refreshConfiguration()
            self?.syncExportAccessIfChanged()
        }.store(in: &subscriptions)
        hotkeys.$commandShortcut.sink { [weak self] shortcut in
            self?.overlay.model.commandKey = shortcut
        }.store(in: &subscriptions)
        hotkeys.$recording.sink { [weak self] recording in
            Task { @MainActor in self?.overlay.model.handsFree = recording?.isHandsFree == true }
        }.store(in: &subscriptions)
        insertion.$customPasteKey.combineLatest(insertion.$shortcutFailure).sink { [weak self] binding, failure in
            self?.overlay.model.pasteLabel = failure == nil ? (binding?.label ?? HotkeyShortcut.defaultPasteLabel) : nil
        }.store(in: &subscriptions)
        hotkeys.$shortcut.sink { [weak self] shortcut in
            self?.overlay.model.talkKey = shortcut
        }.store(in: &subscriptions)
        speechModels.$selectedModel.sink { [weak self] model in
            self?.overlay.model.modelName = model.shortName
        }.store(in: &subscriptions)
        if servicesEnabled {
            microphones.onNewMicrophone = { [weak self] device in
                self?.overlay.showCompletion(.newMicrophone(name: device.name, uid: device.uid), session: UUID())
            }
            // A microphone arriving, leaving or becoming the default moves the warm one at once, not at the next poll.
            microphones.$devices.combineLatest(microphones.$defaultUID).dropFirst().sink { [weak self] _ in
                Task { @MainActor in self?.applyWarmMicrophone() }
            }.store(in: &subscriptions)
        }
        overlay.model.applicationName = { DictionaryApps.name($0) }
        dictionary.loadProjectUses = { [history] in (try? await history.store?.dictionaryProjectUses()) ?? [] }
        dictionary.loadFixes = { [history] in try? await history.store?.editedDictations() }
        Task { [dictionary] in await dictionary.refreshFixes() }
        overlay.model.perform = { [weak self] action in
            guard let self else { return }
            switch action {
            case .openCommand(let id):
                self.overlay.withdraw { $0 == .commandSaved(id) }
                self.historyFocus = nil
                self.history.requestCommand(id)
                Task { await self.history.reloadCommands() }
                self.openSettings(.history)
            case .copyCommand(let id): self.copyCommandResult(id)
            case .setup: self.permissions.showOnboarding()
            case .audioSettings: self.openSettings(.audio)
            case .cleanupSettings: self.openSettings(.cleanup)
            case .useMicrophone(let uid):
                self.microphones.pick(uid)
                self.overlay.hide()
            case .dismiss: self.overlay.hide()
            case .addTerm(let suggestion):
                self.dictionary.accept(suggestion)
                self.overlay.confirmAdded(suggestion)
            case .dismissTerm(let suggestion):
                self.dictionary.dismiss(suggestion)
                self.overlay.hide()
            case .placeApp(let question, let profile):
                if let profile { self.profileRouter.place(question.bundleIdentifier, in: profile) }
                self.overlay.hide()
            case .recordMeeting, .dismissMeetingOffer, .systemAudioSettings, .openMeeting, .recordRest, .dismissInterruption,
                 .keepGoing, .stopMeeting:
                self.meetingSurfaces?.perform(action)
            case .openRecording(let id):
                self.overlay.hide()
                self.recordings.focusedID = id
                self.openSettings(.recordings)
            }
        }
        // Notes can be written for a meeting whenever its page shows.
        meetings.notes.meetingsEnabled = { [weak self] in self?.showsMeetings ?? false }
        recordings.onReady = { [weak self] recording in
            guard let self, !self.shuttingDown else { return }
            // The page shows it already, unless another is selected, the filter just let it go, or its window is closed,
            // minimized or behind another.
            if NSApp.isActive, self.settingsSelection == .recordings, self.recordings.isShowing(recording.id),
               NSApp.mainWindow?.identifier?.rawValue.hasPrefix("settings") == true { return }
            let part = recording.transcript.canRetry ? "pictures only" : recording.pictures.canRetry ? "transcript only" : nil
            let ready = MeetingReady(meetingID: "", recordingID: recording.id, title: recording.title,
                                     detail: part ?? MeetingTimeline.length(recording.media?.duration ?? 0))
            self.overlay.showCompletion(.meetingReady(ready), session: UUID())
        }
        recordings.onHoardChange = { [weak hoard] id in hoard?.recordingChanged(id) }
        recordings.onOpenedSearchPicture = { [weak hoard] in hoard?.notice(.iSpy) }
        recordings.start()
        // Screenshots set meeting states by hand; with no surfaces, none of them reach the real overlay.
        meetingSurfaces = servicesEnabled ? MeetingSurfaces(meetings: meetings, overlay: overlay, defaults: defaults) { [weak self] id in
            self?.openMeeting(id)
        } : nil
        if servicesEnabled {
            menuBarHotkey = MeetingHotkey(.menuBar) { [weak self] in self?.showInMenuBar() }
            menuBarHotkey?.register()
        }
        if permissions.snapshot.ready { defaults.set(true, forKey: "setup.permissionsGranted") }
        permissions.onSetupExit = { [weak self] in self?.cancelPracticeRecording() }
        permissions.onboardingContent = { [weak self] in
            guard let self else { return AnyView(EmptyView()) }
            return AnyView(OnboardingView(model: self, repair: self.defaults.bool(forKey: "setup.permissionsGranted") || self.lastMicrophoneUID != nil))
        }
        hotkeys.onAction = { [weak self] action in self?.handleHotkey(action) }
        hotkeys.allowsCancellation = { [weak self] input, time in self?.allowsCancellation(input, at: time) ?? true }
        hotkeys.onShortcutsSuspendedChange = { [weak self] suspended in
            guard let self, !self.shuttingDown else { return }
            self.meetingSurfaces?.shortcutsSuspended = suspended
            if suspended { self.menuBarHotkey?.unregister() } else { self.menuBarHotkey?.register() }
        }
        insertion.onPasteRequested = { [weak self] action in
            guard let self, self.pastePanel == nil else { return }
            switch action {
            case .pasteLast: self.pasteLastTranscript()
            case .browse: self.browseDictations()
            }
        }
        history.onRecorded = { [weak self] entry in
            if !entry.finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { self?.lastTranscript = entry.finalText }
            self?.diagnostics.recordTimings(entry.latencies)
        }
        refreshConfiguration()
        refreshDiagnostics()
        updates.blocker = { [weak self] in
            guard let self else { return .quitting }
            return self.updateBlocker
        }
        updates.beforeRelaunch = { [weak self] in self?.insertion.releaseRecoveryForRelaunch() }
        updates.onFailure = { [weak self] step, kind in
            var details = DevelopmentDetails()
            details.updateStep = step
            details.updateFailure = kind
            self?.diagnostics.developmentLog.record(.updateFailed, area: .application, severity: .warning, details: details)
        }
        if servicesEnabled { speechModels.preload(); updates.start() }
        Task { [weak self] in
            guard let self else { return }
            await self.history.reload()
            if self.lastTranscript == nil {
                // The newest can be one that failed, or that a crash cut off, with no text.
                self.lastTranscript = self.history.entries.first { !$0.finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?.finalText
            }
            if servicesEnabled, let captures = try? self.captureDirectory ?? AudioCaptureService.defaultDirectory() {
                await self.history.recoverDictations(in: captures, before: launch)
            }
        }
        // The first count files everything already in History, Meetings, People and the dictionary quietly; after it,
        // every change counts as it happens, and a treasure waits for the next dictation's moment.
        hoard.start()
        historySync.onStatus = { [diagnostics] in diagnostics.setHistorySync($0) }
        meetingsSync.onEnabledChanged = { [weak self] in self?.syncExportAccessIfChanged(force: true) }
        Task { [weak self, historySync, meetingsSync] in
            // Sync Meetings' switch is read first, so the one engine starts with or without it.
            await meetingsSync.start()
            self?.syncExportAccessIfChanged(force: true)
            await historySync.start()
        }
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification).sink { [weak self] _ in
            Task { @MainActor in self?.historySync.syncNow() }
        }.store(in: &subscriptions)
    }

    var canPasteLastTranscript: Bool { lastTranscript.map { !$0.isEmpty } ?? false }

    private func syncExportAccessIfChanged(force: Bool = false) {
        guard let exportLedger else { return }
        let recordOn = defaults.bool(forKey: MeetingsController.enabledKey)
        let syncedShared = defaults.bool(forKey: MCPLibraryAccess.syncedMeetingsKey)
        let meetingsAllowed = recordOn || (syncedShared && (meetingsSync.isOn
            || LibraryExportAccess.meetingsSyncEnabled(in: meetings.library.store.root)))
        let current = LibraryExportAccess(
            meetings: meetingsAllowed,
            recordings: defaults.bool(forKey: MCPLibraryAccess.recordingsKey)
        )
        guard force || current != lastExportAccess else { return }
        lastExportAccess = current
        Task.detached(priority: .utility) { exportLedger.noteAccessChanged() }
    }

    private func browseDictations() {
        guard !shuttingDown, !hotkeys.recorderActive else { return }
        guard activeCapture == nil, dictationSessions.isEmpty, hotkeys.pendingCommand == nil, hotkeys.recording == nil,
              insertionTask == nil, !insertion.busy else {
            overlay.showCompletion(.error(OverlayNotice(message: "Finish the current dictation before choosing another.")), session: UUID())
            return
        }
        guard AXIsProcessTrusted() else { showFailure(.insertionPermissionMissing); return }
        guard let target = FocusedText.capture(), target.pid != getpid(), !target.applicationFallback else {
            showFailure(.insertionTargetChanged, pasteRecovery: .openPicker); return
        }
        guard !target.secure, !SecureInput.guards(target.pid) else { showFailure(.secureInputEnabled); return }
        guard target.hasEditableRange, target.isStillFocused() else { showFailure(.insertionTargetChanged, pasteRecovery: .openPicker); return }
        let panel = PasteHistoryPanel(history: history) { [weak self] selection in
            guard let self else { return }
            self.pastePanel = nil
            self.hotkeys.choosingPaste = false
            if let selection { self.pasteTranscript(selection.text, requiring: target, verbatim: selection.verbatim) }
        }
        pastePanel = panel
        hotkeys.choosingPaste = true
        panel.makeKeyAndOrderFront(nil)
        if !panel.isKeyWindow { panel.dismiss() }
    }

    func pasteLastTranscript() {
        guard let text = lastTranscript, !text.isEmpty else { showFailure(.noTranscriptAvailable); return }
        pasteTranscript(text)
    }

    private func pasteTranscript(_ text: String, requiring target: FocusedText? = nil, verbatim: Bool = false) {
        guard !shuttingDown else { return }
        if insertion.insertingCommand {
            overlay.showCompletion(.error(OverlayNotice(message: "I skipped Paste Last Dictation while finishing a command.")), session: UUID())
            return
        }
        guard insertionTask == nil, !insertion.busy else { showFailure(.insertionNotAcknowledged); return }
        finishEditObservation()
        insertionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let operation = UUID()
            self.diagnostics.developmentLog.record(.insertionStarted, area: .insertion, operation: operation)
            self.finishEditObservation()
            await self.insertion.insert(text, requiring: target, verbatim: verbatim)
            if verbatim, case .unverified = self.insertion.outcome, !self.shuttingDown {
                // The picker has already closed. Never retry an edit the app may have accepted.
                self.overlay.showCompletion(.error(OverlayNotice(.insertionNotAcknowledged)), session: UUID())
            }
            var details = DevelopmentDetails()
            if case .failure(let failure) = self.insertion.outcome { details.failure = failure; details.succeeded = false }
            else if case .success = self.insertion.outcome { details.succeeded = true }
            details.insertion(self.insertion)
            self.diagnostics.developmentLog.record(.insertionFinished, area: .insertion, operation: operation, details: details)
            self.insertionTask = nil
        }
    }

    private func finishEditObservation() {
        // A new action also supersedes an observation still awaiting its History save.
        pendingEditObservationID = nil
        editWatcher.finish()
    }

    /// Every preferences write lands here, window frames included, so it returns early unless a
    /// preference it reads has changed.
    func refreshConfiguration() {
        guard !shuttingDown else { return }
        let configuration = Configuration(defaults)
        guard configuration != appliedConfiguration else { return }
        // Profile edits land here too, a keystroke at a time; only a change to cleanup itself warms the model again.
        let cleanupChanged = configuration.rewriteSettings != appliedConfiguration?.rewriteSettings
        if cleanupChanged { hotkeys.pendingCommand?.cancel() }
        appliedConfiguration = configuration
        overlay.position = OverlayPosition(rawValue: defaults.string(forKey: "overlayPosition") ?? "") ?? .bottom
        let settings = RewriteSettingsStore.load(defaults: defaults)
        if servicesEnabled {
            do { try rewriteCredentials.prepare(for: settings) }
            catch { showFailure(.rewriteConfiguration) }
        }
        if cleanupChanged { history.refreshPendingConsent(settings) }
        if cleanupChanged, settings.provider.runsOnDevice, settings.enabled { OnDeviceCleanup.prewarm() }
        if settings.enabled {
            history.rewriteAction = { [weak self] entry, _, profile, context in
                guard let self, !self.shuttingDown else { throw CancellationError() }
                let inputs = self.processingInputs(self.profile(for: entry, choosing: profile))
                let result = await self.processTranscript(entry.rawText, scope: entry.dictionaryContext,
                                                          context: context?.replay(for: inputs.settings), savedContext: true, inputs: inputs)
                return HistoryReprocessResult(rawText: result.rawText, finalText: result.finalText,
                    tone: result.tone.rawValue, polished: result.polished, model: entry.model,
                    latencies: result.timings, warning: result.warning?.message, profile: inputs.profile.name, profileID: inputs.profile.id,
                    screenContext: result.screenContext)
            }
        } else { history.rewriteAction = nil }
        history.retranscribeAction = servicesEnabled ? { [weak self] entry, audioURL, _, context in
            guard let self, !self.shuttingDown, let audioURL else { throw RecordedAudioError.invalidFile }
            let lease = try self.speechModels.beginSession(
                vocabulary: self.dictionary.entries.vocabulary(in: entry.dictionaryContext))
            // A re-transcription is someone waiting too, so meeting chunks hold off like they do for a take. Nobody is
            // speaking, so nothing the meeting's mic hears meanwhile is left out.
            let priority = UUID()
            self.meetings.dictationBegan(priority, recordsSpan: false)
            defer { self.speechModels.endSession(lease); self.meetings.dictationEnded(priority) }
            let engine = try await self.speechModels.readyEngine(for: lease)
            let run = try await RecordedAudioPipeline(engine: engine, options: lease.options).transcribe(audioURL)
            try Task.checkCancellation()
            let inputs = self.processingInputs(self.profile(for: entry))
            let result = await self.processTranscript(run.rawText, scope: entry.dictionaryContext,
                                                      context: context?.replay(for: inputs.settings), savedContext: true, inputs: inputs)
            try Task.checkCancellation()
            var timings = run.timings
            timings.rewriteMilliseconds = result.timings.rewriteMilliseconds
            return HistoryReprocessResult(rawText: run.rawText, finalText: result.finalText,
                tone: result.tone.rawValue, polished: result.polished, model: engine.identifier,
                latencies: timings, warning: result.warning?.message, profile: inputs.profile.name, profileID: inputs.profile.id,
                screenContext: result.screenContext)
        } : nil
        applyWarmMicrophone()
        objectWillChange.send()
    }

    func reloadRewriteCredentials() {
        rewriteCredentials.reset()
        hotkeys.pendingCommand?.cancel()
        appliedConfiguration = nil
        refreshConfiguration()
    }

    /// The preferences refreshConfiguration reads.
    private struct Configuration: Equatable {
        var overlayPosition: String?
        var rewriteSettings: Data?
        var profiles: Data?
        var rewriteKeys: [String: String]?
        var keepMicrophoneWarm: Bool
        var microphoneRanking: Data?

        init(_ defaults: UserDefaults) {
            overlayPosition = defaults.string(forKey: "overlayPosition")
            rewriteSettings = defaults.data(forKey: RewriteSettingsStore.preferenceKey)
            profiles = defaults.data(forKey: CleanupProfiles.preferenceKey)
            rewriteKeys = defaults.dictionary(forKey: RewriteKeyStore.preferenceKey) as? [String: String]
            keepMicrophoneWarm = defaults.bool(forKey: "audio.keepMicrophoneWarm")
            microphoneRanking = defaults.data(forKey: MicrophoneRanking.preferenceKey)
        }
    }

    /// `scope` is the app and project dictated into; it selects their dictionary terms. `context` is where the text lands.
    /// `reportsOutcome: false` leaves a provider failure unshown, for a draft cleanup that may be discarded.
    /// `inputs` are the take's profile applied to the saved settings; see `processingInputs(_:dictation:)`.
    func processTranscript(_ raw: String, scope: DictionaryScope, context: DictationContext? = nil, probe: RewriteProbe? = nil,
                           savedContext: Bool = false, reportsOutcome: Bool = true, inputs: ProcessingInputs) async -> TranscriptProcessingResult {
        let operation = UUID()
        diagnostics.developmentLog.record(.processingStarted, area: .application, operation: operation)
        var completed = DevelopmentDetails()
        defer { diagnostics.developmentLog.record(.processingFinished, area: .application, severity: completed.failure == nil ? .info : .warning, operation: operation, details: completed) }
        let settings = inputs.settings, tone = inputs.profile.tone
        func failed(_ failure: DiagnosticFailure) -> TranscriptProcessingResult {
            completed.failure = failure
            showFailure(failure)
            return TranscriptProcessingResult(rawText: raw, finalText: raw, tone: tone, polished: false, warning: failure,
                                              screenContext: HistoryScreenContext(context, settings: settings))
        }
        guard dictionary.available else { return failed(.dictionaryUnavailable) }
        var key = ""
        if settings.enabled, settings.cleanup != .none, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard servicesEnabled else { return failed(.rewriteConfiguration) }
            do { key = try rewriteCredentials.key(for: settings) }
            catch { return failed(.rewriteConfiguration) }
        }
        let rewriting = settings.enabled && settings.cleanup != .none && !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if rewriting { diagnostics.developmentLog.record(.rewriteStarted, area: .rewrite, operation: operation) }
        // An automatic retry is another disclosure, even when the first request was authorized.
        nonisolated(unsafe) let preferences = defaults
        let result = await processor.process(raw, dictionaryEntries: inputs.entries.active(in: scope), tone: tone,
                                             rewriteSettings: settings, apiKey: key, context: context,
                                             customPrompt: inputs.profile.prompt, formatsTone: inputs.profile.formatsTone, probe: probe,
                                             allowsContext: {
            let current = RewriteSettingsStore.load(defaults: preferences)
            return current.authorizesContext(for: settings, saved: savedContext)
        })
        // A draft's cleanup cancelled for the final transcript is not a provider failure.
        let cancelled = Task.isCancelled
        completed.failure = cancelled ? nil : result.warning
        completed.timings = result.timings
        completed.succeeded = cancelled ? nil : result.warning == nil
        if rewriting {
            diagnostics.developmentLog.record(cancelled ? .rewriteCancelled : .rewriteFinished, area: .rewrite,
                                              severity: cancelled || result.warning == nil ? .info : .warning, operation: operation, details: completed)
        }
        if reportsOutcome { reportProcessingOutcome(result) }
        return result
    }

    /// What processing reads besides the transcript and where it lands. A draft's cleanup stands only while these are
    /// unchanged, so changing Cleanup, the profile or the dictionary mid-take, or a take moving to an app with another
    /// profile, never pastes a result made with the old ones.
    func processingInputs(_ profile: CleanupProfile, dictation: String? = nil) -> ProcessingInputs {
        ProcessingInputs(settings: RewriteSettingsStore.load(for: profile, dictation: dictation, defaults: defaults), profile: profile,
                         entries: dictionary.entries)
    }

    /// The profile a take is written with. Text typed into the focused field lands wherever focus is now, so a take
    /// that moved to another app is routed again for that app. A guess still out after a moment gives way to Everywhere.
    private func profileRoute(for session: DictationSession) async -> ProfileRoute {
        if session.destination == .currentField, let now = NSWorkspace.shared.frontmostApplication,
           now.processIdentifier != getpid(), now.processIdentifier != session.routedProcess {
            session.route = profileRouter.route(now)
            session.routedProcess = now.processIdentifier
        }
        guard let route = session.route else { return ProfileRoute(profile: profileRouter.profiles.everywhere) }
        // Chosen at key-down; a long take reads the profile again, so edits made meanwhile apply.
        return profileRouter.current(await DictationSession.value(of: route, within: .milliseconds(400))
            ?? ProfileRoute(profile: profileRouter.profiles.everywhere, processID: session.routedProcess))
    }

    /// A History dictation's profile: the one chosen, else the one it was written with, else its app's.
    private func profile(for entry: HistoryEntry, choosing id: String? = nil) -> CleanupProfile {
        let profiles = profileRouter.profiles
        return (id ?? entry.profileID).flatMap(profiles.profile) ?? profileRouter.knownProfile(for: entry.targetBundleIdentifier)
    }

    /// Whether a take may clean up, for starting cleanup before the final transcript: the switch is on, and the profile
    /// of the app it started in, when that's settled already, isn't None. Text typed into the current field may land
    /// anywhere, so it always may.
    private func mayClean(_ session: DictationSession, _ settings: RewriteSettings) -> Bool {
        guard session.practice == nil, session.commandSettings == nil, servicesEnabled, settings.enabled else { return false }
        guard session.destination == .originalField else { return true }
        let profiles = profileRouter.profiles
        guard let known = profiles.placedProfile(for: session.target?.bundleIdentifier) ?? (profiles.sortsApps ? nil : profiles.everywhere) else {
            return true
        }
        return known.applied(to: settings).cleanup != .none
    }

    /// Saves the profiles once, so a new install's starters come with the apps it has, and an update keeps the level,
    /// formatting and tone set before profiles as Everywhere's.
    private static func saveFirstProfiles(_ defaults: UserDefaults) {
        guard defaults.object(forKey: CleanupProfiles.preferenceKey) == nil else { return }
        var profiles = CleanupProfileStore.load(defaults: defaults)
        if CleanupProfileStore.isNewInstall(defaults: defaults) {
            for (profile, apps) in CleanupProfile.suggestedApps {
                for app in apps where NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) != nil {
                    profiles.apps[app] = AppPlacement(profile: profile, automatic: true)
                }
            }
        }
        try? CleanupProfileStore.save(profiles, defaults: defaults)
    }

    private func reportProcessingOutcome(_ result: TranscriptProcessingResult) {
        if let warning = result.warning { showFailure(warning) }
        else { diagnostics.resolve(.rewrite) }
    }

    func handleHotkey(_ action: HotkeyStateMachine.Action) {
        guard !shuttingDown else { return }
        switch action {
        case .beginRecording(let mode):
            defer { commandAtKeyDown = nil }
            hotkeys.pendingCommand?.cancel()
            let setup = pressedInSetup
            pressedInSetup = false
            if !mode.isCommand, setup || permissions.onboardingIsKey {
                guard setup, permissions.onboardingIsKey, let practice,
                      speechModels.state == .ready, practice.accepts(mode) else {
                    hotkeys.cancelRecording()
                    keyDownAt = nil
                    endPreparation()
                    return
                }
            }
            diagnostics.developmentLog.record(.hotkeyBegin, area: .hotkeys, operation: UUID())
            let failure: DiagnosticFailure?
            if permissions.snapshot.microphone != .authorized { failure = .microphonePermissionMissing }
            else if !permissions.snapshot.accessibility { failure = .requiredPermissionsMissing }
            else if permissions.tapFailure != nil { failure = .hotkeyUnavailable }
            else if hotkeys.secureInput, secureTarget() { failure = .secureInputEnabled }
            else if !servicesEnabled { failure = .modelUnavailable }
            else { failure = nil }
            if let failure { hotkeys.cancelRecording(); showFailure(failure) }
            else if mode.isCommand { beginCommand() }
            else { beginDictation(practice: setup ? practice : nil) }
        case .finishRecording:
            diagnostics.developmentLog.record(.hotkeyFinish, area: .hotkeys)
            if let active = activeCapture { finishDictation(active, counted: true) }
            else { endPreparation(); hotkeys.processingCompleted() }
        case .cancelRecording:
            diagnostics.developmentLog.record(.hotkeyCancel, area: .hotkeys)
            if let active = activeCapture {
                if hotkeys.isSuspending && active.session.commandSettings == nil { suspendDictation(active) }
                else { cancelDictation(active) }
            } else {
                // A take refused at the threshold never started: the microphone its key-down opened closes.
                keyDownAt = nil
                endPreparation()
            }
        case .prepareRecording, .prepareCommand:
            let isCommand = action == .prepareCommand
            pressedInSetup = !isCommand && permissions.onboardingIsKey
            keyDownAt = Date()
            if isCommand || !pressedInSetup || (practice?.state.busy == false && speechModels.state == .ready) {
                prepareDictation(command: isCommand)
            }
            if isCommand { commandAtKeyDown = captureCommand() }
        case .abandonPreparation:
            pressedInSetup = false
            commandAtKeyDown = nil
            keyDownAt = nil
            endPreparation()
        }
    }

    /// Key-down, before tap or hold is known. Both end in a take, so the cleanup provider's connection and the
    /// microphone open now; the overlay, sounds, media and the session itself still wait for `beginRecording`.
    private func prepareDictation(command: Bool) {
        guard servicesEnabled, activeCapture == nil else { return }
        if !command && !pressedInSetup { probe = prewarmCleanup() }
        // Without the grants the take is refused, and opening would only blink the microphone indicator. The same while
        // Secure Input is on, when the take is usually refused at a password field: it opens the microphone itself if not.
        guard permissions.snapshot.microphone == .authorized, permissions.snapshot.accessibility, !hotkeys.secureInput else { return }
        let ranking = microphones.ranking
        // In order with warm-mode changes on the capture thread: opening a device can block. An input warm mode or a
        // preview holds is left alone, and a take that begins first opens the microphone itself, as it always has.
        warmTask = Task { @CaptureActor [previous = warmTask, capture] in
            await previous?.value
            // A microphone that won't open is the take's to report, when it tries.
            try? capture.prepareForTake(ranking: ranking)
        }
    }

    private func prewarmCleanup() -> RewriteProbe {
        let cleanup = RewriteSettingsStore.load(defaults: defaults), probe = RewriteProbe()
        Task { [processor] in await processor.prewarm(cleanup, probe: probe) }
        return probe
    }

    /// The key-down ended without a take. Warm mode and the settings preview keep the input they own.
    private func endPreparation() {
        probe?.end()
        probe = nil
        guard servicesEnabled else { return }
        warmTask = Task { [previous = warmTask, capture] in
            await previous?.value
            await capture.endPreparation()
        }
    }

    /// A menu can stay open across release or even the start of the next take.
    var cancellableTake: (id: UUID, command: Bool)? {
        if let session = activeCapture?.session { return (session.id, session.commandSettings != nil) }
        if let pending = hotkeys.pendingCommand { return (pending.id, true) }
        return nil
    }

    func cancelRecording() {
        if let take = cancellableTake { cancelTake(take.id) }
    }

    func cancelTake(_ id: UUID) {
        if let activeCapture, activeCapture.session.id == id {
            if allowsCancellation(.button, at: .now) { cancelDictation(activeCapture) }
        } else if let pending = hotkeys.pendingCommand, pending.id == id { pending.cancel() }
    }

    /// Only user gestures go through confirmation. A forced stop must always close the mic.
    private func allowsCancellation(_ input: DictationCancellation.Input, at time: ContinuousClock.Instant) -> Bool {
        guard let active = activeCapture, active.session.practice == nil, active.session.commandSettings == nil,
              let start = active.captureReadyAt, let id = active.session.overlayID else { return true }
        guard overlay.owns(id) else { return false }
        switch active.cancellation.request(input, startedAt: start, at: time, recorded: active.recordedDuration) {
        case .discard: return true
        case .keepRecording: return false
        case .confirm(let deadline):
            overlay.confirmDiscard(until: deadline, session: id)
            return false
        }
    }

    /// Include released takes still waiting for recognition, never an ordinary take in another app.
    func cancelPracticeRecording() {
        if pressedInSetup { hotkeys.cancelRecording() }
        for active in Array(liveSessions.values) where active.session.practice != nil && !active.session.cancelled {
            // A released take may still be queued behind a previous dictation. Its stop already owns the
            // capture drain. Cancelling the transcript must not disturb the next take’s microphone.
            if active.stopping, active.captureStop != nil || active.audio != nil {
                processingQueue.cancel(active.session)
                active.finalTranscript?.cancel()
                if let id = active.session.overlayID { overlay.hide(session: id) }
                if let practice = active.session.practice, practice.state.busy { practice.state = .idle }
            } else { cancelDictation(active) }
        }
    }

    /// Whether the app or field a take would type into is guarded by Secure Input. Another app's password field isn't.
    private func secureTarget() -> Bool {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return true }
        return SecureInput.guards(pid) || FocusedText.capture(timeout: 0.1)?.secure == true
    }

    private func commandApplication(prepareTree: Bool = true) -> NSRunningApplication? {
        guard permissions.snapshot.accessibility, let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != getpid(), !SecureInput.guards(app.processIdentifier) else { return nil }
        let quirks = AppInsertionQuirks.forBundle(app.bundleIdentifier ?? "", at: prepareTree ? app.bundleURL : nil)
        guard !quirks.credentialManager, !quirks.remoteDesktop else { return nil }
        if prepareTree, quirks.requestsAccessibilityTree { _ = FocusedText.requestAccessibilityTree(pid: app.processIdentifier) }
        return app
    }

    private func captureCommand() -> DictationSession? {
        let settings = RewriteSettingsStore.load(defaults: defaults)
        guard servicesEnabled, settings.enabled, let app = commandApplication() else { return nil }
        let session = DictationSession(target: app, commandSettings: .init(cleanup: settings, credentialRevision: rewriteCredentials.revision))
        // Only for a command that can run, so with text selected and a provider that's set up.
        if session.commandSource != nil, permissions.snapshot.microphone == .authorized, commandCleanupProblem(settings) == nil {
            session.commandConnection = VoiceCommand.prewarm(settings)
        }
        return session
    }

    /// Settings and the shortcut check the same prepared credential without prompting.
    func commandCleanupProblem(_ settings: RewriteSettings) -> String? {
        guard settings.enabled else { return "Turn on AI cleanup to use Command Mode." }
        guard let key = try? rewriteCredentials.key(for: settings) else { return "Check your provider in Cleanup settings." }
        return cleanupSetupProblem(settings, hasKey: !key.isEmpty)
    }

    private func beginCommand() {
        func refuse(_ message: String) {
            hotkeys.cancelRecording()
            overlay.showCompletion(.error(OverlayNotice(message: message)), session: UUID())
        }
        let settings = RewriteSettingsStore.load(defaults: defaults)
        if let problem = commandCleanupProblem(settings) {
            refuse(problem)
            return
        }
        if let command = commandAtKeyDown?.commandSettings,
           command.cleanup != settings || command.credentialRevision != rewriteCredentials.revision {
            refuse("Cleanup settings changed, so I left the selection alone.")
            return
        }
        guard let session = commandAtKeyDown, session.commandSource != nil else {
            refuse("I couldn’t read selected text here. Try selecting it again or copying it into another app.")
            return
        }
        finishEditObservation()
        startCapture(session, cleanup: settings)
    }

    private func beginDictation(practice: DictationPractice? = nil) {
        guard activeCapture == nil else { return }
        finishEditObservation()
        let frontmost = practice == nil ? NSWorkspace.shared.frontmostApplication : nil
        let quirks = frontmost.map { AppInsertionQuirks.forBundle($0.bundleIdentifier ?? "", at: $0.bundleURL) }
        let treeRequested = quirks?.requestsAccessibilityTree == true && frontmost.map { FocusedText.requestAccessibilityTree(pid: $0.processIdentifier) } == true
        let session = DictationSession(target: frontmost, destination: insertion.destination, practice: practice)
        // The profile is picked while the user speaks, for the app the take started in; typing into the focused field
        // picks again if focus moves.
        if practice == nil { session.route = profileRouter.route(session.target) }
        session.routedProcess = session.target?.processIdentifier
        let cleanup = RewriteSettingsStore.load(defaults: defaults)
        // Normally opened at key-down already.
        if practice == nil, servicesEnabled { session.probe = probe ?? prewarmCleanup() }
        if let target = session.target, quirks?.credentialManager == false, cleanup.enabled, cleanup.usesScreenContext {
            let pid = target.processIdentifier
            session.nearbyReading = Task.detached(priority: .userInitiated) {
                // A tree asked for just now arrives a moment later, while the user is still talking.
                if treeRequested { try? await Task.sleep(for: .milliseconds(400)) }
                return FocusedText.nearbyText(pid: pid)
            }
        }
        if let target = session.target, dictionary.suggestsTerms || dictionary.entries.contains(where: { !$0.projects.isEmpty }) {
            // Runs while the user speaks; recognition starts with app-scoped terms and never waits for it.
            let pid = target.processIdentifier, bundle = target.bundleIdentifier
            session.projectDetection = Task { [projectDetector] in await projectDetector.detect(pid: pid, bundleIdentifier: bundle) }
        }
        startCapture(session, cleanup: cleanup)
    }

    private func startCapture(_ session: DictationSession, cleanup: RewriteSettings) {
        let lease: SpeechModelLease
        do { lease = try speechModels.beginSession(vocabulary: dictionary.entries.vocabulary(in: DictionaryScope(application: session.dictionaryScope))) }
        catch {
            hotkeys.cancelRecording()
            if let practice = session.practice { practice.state = .hint("Speech recognition isn’t ready. Try again in a moment.") }
            else { showFailure(.modelUnavailable) }
            return
        }
        // From here until the text is inserted, no meeting chunk starts on the speech model. The take's audio can
        // start at key-down, from the microphone opened then, so that's where its span in a meeting starts.
        meetings.dictationBegan(session.id, at: keyDownAt ?? Date())
        keyDownAt = nil
        probe = nil
        let readiness = Task<any PCMSpeechEngine, Error> { [speechModels] in
            try await speechModels.readyEngine(for: lease)
        }
        let active = ActiveDictation(session: session, lease: lease, readiness: readiness)
        dictationSessions[session.id] = session
        liveSessions[session.id] = active
        activeCapture = active
        session.practice?.state = .listening
        overlay.model.commandKey = hotkeys.commandShortcut?.onCurrentLayout
        session.overlayID = overlay.begin(commandMode: session.commandSettings != nil) { [weak self, id = session.id] in
            self?.cancelTake(id)
        }
        active.textTask = Task { @MainActor [weak self] in
            var previousRecovery: LiveRecoveryReason?
            for await text in active.live.updates {
                guard let self, !session.cancelled, !active.stopping, let overlayID = session.overlayID else { continue }
                if text.recoveryReason != previousRecovery {
                    var details = DevelopmentDetails()
                    switch text.recoveryReason {
                    case .windowLimit: details.reason = .liveWindowLimit
                    case .decodeFailed: details.reason = .liveDecodeFailed
                    case .decodeUnavailable, .modelPreviewUnavailable: details.reason = .liveDecodeUnavailable
                    case .overlapMismatch: details.reason = .liveOverlapMismatch
                    case .timingUnavailable: details.reason = .liveTimingUnavailable
                    case .inputDiscontinuity: details.reason = .liveInputDiscontinuity
                    case .invalidSamples: details.reason = .liveInvalidSamples
                    case nil: break
                    }
                    self.diagnostics.developmentLog.record(text.recoveryReason == nil ? .livePreviewRecovered : .livePreviewDegraded,
                        area: .application, severity: text.recoveryReason == nil || text.recoveryReason == .modelPreviewUnavailable ? .info : .warning,
                        operation: session.id, details: details)
                    previousRecovery = text.recoveryReason
                }
                self.overlay.update(.listening,
                    committed: text.committedText, tentative: text.tentativeText,
                    previewUnavailable: text.recoveryReason == .decodeUnavailable || text.recoveryReason == .modelPreviewUnavailable, session: overlayID)
            }
        }
        if mayClean(session, cleanup) {
            // Each pause settles text; its AI cleanup starts while the talk key is still held. At key-up it is kept only
            // when the final transcript has the same words, so a take that ends at a pause pastes almost at once.
            active.earlyCleanupTask = Task { @MainActor [weak self, weak active] in
                guard let stream = active?.live.settledTexts else { return }
                for await text in stream {
                    guard let self, let active, !session.cancelled, !active.stopping else { break }
                    if let current = active.earlyCleanup, DraftTranscriptMatch(draft: current.text, final: text) == .same { continue }
                    active.earlyCleanup?.cancel()
                    active.earlyCleanup = session.probe?.unreachable == true ? nil : self.draftCleanup(text, session: session, showsProgress: false)
                }
            }
        }
        let previousDrain = captureDrainTask
        active.startTask = Task { @MainActor [weak self] in
            await previousDrain?.value
            guard let self, !session.cancelled, !Task.isCancelled else { active.finishEvents(); return }
            do {
                if self.defaults.object(forKey: "feedbackSoundsEnabled") as? Bool ?? true {
                    active.sounds = self.feedback
                    active.sounds?.begin(sessionID: session.id)
                    if active.stopping { active.sounds?.cancelStart(sessionID: session.id) }
                }
                let frames = active.frames, live = active.live
                active.frameTask = Task.detached {
                    for await frame in frames { await live.append(frame.samples, at: frame.samplePosition) }
                }
                active.levelTask = Task { @MainActor [weak self] in
                    for await rms in active.levels {
                        guard !session.cancelled, !active.stopping, let overlayID = session.overlayID else { continue }
                        self?.overlay.update(.listening, level: AudioInputDevices.displayLevel(rms: rms), session: overlayID)
                        do { try await Task.sleep(for: .milliseconds(50)) } catch { break }
                    }
                }
                active.captureID = try await self.capture.start(ranking: self.microphones.ranking,
                    directory: session.practiceDirectory ?? self.captureDirectory, feedback: self.feedback, feedbackSessionID: session.id,
                    note: session.practice == nil && session.commandSettings == nil ? Self.untranscribed(session, model: lease.modelID) : nil,
                    onEvent: active.onEvent)
                active.captureReadyAt = .now
                active.eventTask = Task { @MainActor [weak self] in
                    for await event in active.events { await self?.consume(event, for: active) }
                }
            } catch {
                active.sounds?.end(sessionID: session.id, playStop: false)
                await active.audioReduction?.finish()
                active.failure = error as? AudioCaptureFailure ?? AudioCaptureFailure(.startFailed)
                active.finishEvents()
                if !active.stopping && !session.cancelled { self.suspendDictation(active) }
            }
        }
        if let source = session.commandSource, let original = session.originalText, let id = session.overlayID {
            active.commandHintTask = Task { [weak self] in
                await self?.showCommandHint(source: source, original: original, overlayID: id)
            }
        }
    }

    private func showCommandHint(source: String, original: FocusedText, overlayID: UUID) async {
        let summary = await original.commandSummary(source: source)
        guard !Task.isCancelled, overlay.owns(overlayID) else { return }
        overlay.model.commandSelectionWords = summary.words
        // Focus and the selection can change within the same app. Keep at most one metadata read in flight.
        while !Task.isCancelled, overlay.owns(overlayID) {
            let app = commandApplication(prepareTree: false)
            var focus: FocusedText.CommandFocus?
            if let app {
                focus = await original.commandFocus(pid: app.processIdentifier, originalLength: summary.fieldLength)
                guard !Task.isCancelled, overlay.owns(overlayID) else { return }
                if commandApplication(prepareTree: false)?.processIdentifier != app.processIdentifier { focus = nil }
            }
            let hint = CommandDestinationHint(focus: focus, application: app?.localizedName,
                replacementRange: summary.replacementRange, savesCommands: history.retention.maximumUnstarredCount != 0)
            if overlay.model.commandDestination != hint { overlay.model.commandDestination = hint }
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
        }
    }

    private func consume(_ event: AudioCaptureEvent, for active: ActiveDictation) async {
        let session = active.session
        guard !session.cancelled else { return }
        switch event {
        case .ready(let id, let input):
            guard id == active.captureID, !active.stopping, let overlayID = session.overlayID else { return }
            // A switch is never silent: the first take on a different microphone names it.
            if let previous = lastMicrophoneUID, previous != input.device.uid {
                overlay.setMicrophoneLine("Using \(input.device.name)", session: overlayID)
            }
            lastMicrophoneUID = input.device.uid
            if active.audioReduction == nil {
                let pauseMedia = defaults.bool(forKey: "audio.pauseMediaWhileDictating")
                let muteAudio = defaults.bool(forKey: "audio.muteWhileDictating")
                // Pausing or muting would cut into a call: with Meetings on, leave the sound alone while a meeting records
                // or a call app holds the mic. With Meetings off this is false and nothing changes.
                let inCall = (pauseMedia || muteAudio) && meetings.callInProgress
                active.audioReduction = AudioReductionSession(pauseMedia: pauseMedia && !inCall, muteAudio: muteAudio && !inCall)
            }
            diagnostics.resolve(.microphone)
            diagnostics.developmentLog.record(.firstBuffer, area: .microphone, operation: session.id)
            overlay.update(.listening, session: overlayID)
        case .switched(let id, let from, let to):
            guard id == active.captureID else { return }
            lastMicrophoneUID = to.device.uid
            var details = DevelopmentDetails(reason: .configurationChanged)
            details.resolvedDevice = diagnostics.developmentLog.deviceID(to.device.uid)
            diagnostics.developmentLog.record(.deviceResolved, area: .microphone, operation: session.id, details: details)
            // A reopened device needs no words; a different one does.
            guard from.uid != to.device.uid, !active.stopping, let overlayID = session.overlayID else { return }
            overlay.setMicrophoneLine("\(from.name) dropped out · now \(to.device.name)", session: overlayID)
        case .silence(let id, let cause):
            guard id == active.captureID, !active.stopping, let overlayID = session.overlayID else { return }
            overlay.setMicrophoneNotice(cause?.message, session: overlayID)
        case .frame, .level: break
        case .failed(let id, let failure):
            guard id == active.captureID else { return }
            active.failure = failure
            if !active.stopping { suspendDictation(active) }
        case .finished(let audio):
            if audio.sessionID == active.captureID { active.audio = audio }
        case .cancelled: break
        }
    }

    private func suspendDictation(_ active: ActiveDictation) {
        guard !shuttingDown else { return }
        if active.session.commandSettings != nil {
            let failure = active.failure.map(Self.diagnostic) ?? .microphoneCaptureFailed
            cancelDictation(active)
            diagnostics.report(failure, operation: active.session.id)
            overlay.showCompletion(.error(OverlayNotice(failure)), session: UUID())
            return
        }
        active.session.historyOnly = true
        finishDictation(active, counted: false)
    }

    private func finishDictation(_ active: ActiveDictation, counted: Bool) {
        guard !active.stopping else { return }
        active.stopping = true
        active.commandHintTask?.cancel()
        active.session.practice?.state = .transcribing
        active.countedForProcessing = counted
        // Startup can be waiting for the preceding take's media helper. The key
        // was already up even if capture opened during the repeat grace period.
        if active.session.commandSettings != nil {
            guard let ready = active.captureReadyAt, let released = hotkeys.commandReleasedAt, ready <= released else {
                cancelDictation(active)
                endPreparation()
                overlay.showCompletion(.error(OverlayNotice(message: "I wasn’t ready. Wait for the mic before you finish.")), session: UUID())
                return
            }
            active.commandReleasedAt = released
        }
        // Key-up: what a meeting's mic hears from here on is no longer the dictation.
        meetings.dictationCaptureEnded(active.session.id)
        active.sounds?.cancelStart(sessionID: active.session.id)
        if activeCapture === active {
            activeCapture = nil
            if !counted { hotkeys.cancelRecording() }
        }
        if let overlayID = active.session.overlayID { overlay.update(.transcribing, session: overlayID) }
        // The audio received so far is decoded at once and its AI cleanup starts while capture closes, instead of after.
        // People stop talking before they let go, so it usually has the final transcript's words; see `completeDictation`.
        let settings = RewriteSettingsStore.load(defaults: defaults)
        let session = active.session
        if session.commandSettings != nil {
            hotkeys.pendingCommand = (session.id, { [weak self, weak active] in
                guard let active else { return }
                self?.cancelDictation(active)
            })
        }
        let speculates = mayClean(session, settings)
        active.releaseCleanup = Task { @MainActor [weak self] in
            guard speculates, let text = await active.live.releaseText(), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let self, !session.cancelled else { return nil }
            return self.draftCleanup(text, session: session)
        }
        // Capture closes and the final transcript starts off the main actor. The overlay's change to Transcribing renders
        // there meanwhile, and capture's close used to wait behind it twice, about 45 ms, before decoding could start.
        // A take whose capture is still opening keeps the stop task's own path.
        if let captureID = active.captureID, !active.session.cancelled {
            let live = active.live, capture = self.capture, frames = active.frameTask
            let closing = Task.detached { () async throws -> CapturedAudio in
                async let stopped = capture.stop(sessionID: captureID)
                await live.stopPreview()
                return try await stopped
            }
            active.captureStop = closing
            // Capture's terminal event ends the frame stream, so the transcriber has every frame once its consumer returns.
            active.finalTranscript = Task.detached { () async throws -> LiveEnding in
                _ = try await closing.value
                await frames?.value
                return try await live.finishWithDraft()
            }
        }
        // Stop audio first, then pin the destination before transcription or cleanup can change where we paste.
        if let source = session.commandSource, let original = session.originalText, let app = commandApplication(),
           let field = FocusedText.capture(timeout: 0.05), field.pid == app.processIdentifier,
           field.acceptsCommand(from: original, source: source) {
            session.commandDestination = field
        }
        active.stopTask = Task { @MainActor [weak self] in
            if active.captureStop == nil { await active.live.stopPreview() }
            await active.startTask?.value
            guard let self else { throw CancellationError() }
            defer {
                active.captureMilliseconds = Self.milliseconds(since: active.session.captureStarted)
                active.finishEvents()
            }
            // A close already under way is always collected: once it has finished, the capture service no longer owns its
            // recording, so a cancelled take deletes it through `active.audio` when it completes.
            if active.captureStop == nil { try active.session.checkCancellation() }
            guard let captureID = active.captureID else { throw active.failure ?? AudioCaptureFailure(.startFailed) }
            let audio: CapturedAudio
            do {
                if let closing = active.captureStop { audio = try await closing.value }
                else { audio = try await self.capture.stop(sessionID: captureID) }
            } catch {
                // The failure event can still be on its way; the take's message and kept audio come from this error.
                if active.failure == nil { active.failure = error as? AudioCaptureFailure }
                active.sounds?.end(sessionID: active.session.id, playStop: false)
                await active.audioReduction?.finish()
                throw error
            }
            var stopped = DevelopmentDetails(reason: audio.stopTiming?.withoutClock == true ? .stopWithoutClock : nil)
            stopped.sealMilliseconds = audio.stopTiming?.seal
            stopped.fileMilliseconds = audio.stopTiming?.file
            stopped.bufferMilliseconds = audio.stopTiming?.buffer
            self.diagnostics.developmentLog.record(.captureStopped, area: .microphone, operation: active.session.id, details: stopped)
            active.audioReduction?.end()
            active.sounds?.end(sessionID: active.session.id, playStop: !active.session.cancelled)
            active.audio = audio
            await active.frameTask?.value
            await active.eventTask?.value
            self.applyWarmMicrophone()
            return audio
        }
        let stop = active.stopTask
        // Media and output restore when capture ends; only the next capture waits for their helpers to exit.
        captureDrainTask = Task { @MainActor in
            _ = try? await stop?.value
            await active.audioReduction?.finish()
        }
        enqueueDictation(active)
    }

    private func enqueueDictation(_ active: ActiveDictation) {
        guard !active.enqueued else { return }
        active.enqueued = true
        active.session.probe?.end()
        processingQueue.enqueue(active.session, operation: { [weak self] in
            guard let self else { return }
            var drafts: [DraftCleanup] = []
            defer { for draft in drafts { draft.cancel() } }
            do {
                guard let stop = active.stopTask else { throw CancellationError() }
                let audio = try await stop.value
                await active.frameTask?.value
                try active.session.checkCancellation()
                if active.session.commandSettings != nil {
                    let allowed = active.commandReleasedAt.flatMap { released in
                        audio.cutoffAt.map { Self.commandCutoffAllowed(released: released, cutoff: $0, bufferMilliseconds: audio.stopTiming?.buffer) }
                    } ?? false
                    guard allowed else {
                        active.finalTranscript?.cancel()
                        active.discardCommandAudio()
                        if let id = active.session.overlayID {
                            self.overlay.showCompletion(.error(OverlayNotice(message: "I couldn’t stop listening in time, so I kept your text.")), session: id)
                        }
                        return
                    }
                }
                // AI cleanup starts before the final transcript: at the last pause while the key was held, at key-up
                // for anything said since, then from the window's draft if the recording itself is recognized. A
                // draft's cleanup is kept only when the final transcript has the same words; see `completeDictation`.
                let settings = RewriteSettingsStore.load(defaults: self.defaults)
                let session = active.session
                let speculates = self.mayClean(session, settings)
                active.earlyCleanupTask?.cancel()
                if let early = active.earlyCleanup { drafts.append(early); active.earlyCleanup = nil }
                @MainActor func startDraftCleanup(_ text: String) {
                    guard speculates, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          !drafts.contains(where: { DraftTranscriptMatch(draft: $0.text, final: text) == .same }) else { return }
                    drafts.append(self.draftCleanup(text, session: session))
                }
                var release = await active.releaseCleanup?.value
                // An earlier take that pasted after this one read its field leaves that reading stale, and every
                // cleanup built on it, as does moving to another field when text goes to the current one: read the
                // field again now that it's this take's turn.
                let moved = session.destination == .currentField && session.contextField?.isStillFocused() == false
                if let read = session.contextInsertions, read != self.insertions || moved {
                    for draft in drafts + [release].compactMap({ $0 }) { draft.cancel() }
                    drafts.removeAll()
                    release = nil
                    session.completionContext = nil
                    session.contextInsertions = nil
                    session.contextField = nil
                }
                if let release {
                    if drafts.contains(where: { DraftTranscriptMatch(draft: $0.text, final: release.text) == .same }) { release.cancel() }
                    else { drafts.append(release) }
                } else if speculates { startDraftCleanup(await active.live.speculativeText()) }
                // The clipboard is saved while the text is prepared, so pasting only rereads it if it changed.
                if session.practice == nil, session.commandSettings == nil { self.insertion.prepareClipboard() }
                let ending: LiveEnding
                if let final = active.finalTranscript {
                    ending = try await withTaskCancellationHandler { try await final.value } onCancel: { final.cancel() }
                } else { ending = try await active.live.finishWithDraft() }
                await active.textTask?.value
                try active.session.checkCancellation()
                var timings = DictationTimings(captureMilliseconds: active.captureMilliseconds,
                                               asrMilliseconds: await active.live.computeMilliseconds)
                let raw: String
                if let result = ending.result {
                    raw = result.text
                    if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, result.speechPresence == .notDetected {
                        self.diagnostics.developmentLog.record(.speechNotDetected, area: .application, operation: active.session.id)
                    }
                }
                else {
                    self.diagnostics.developmentLog.record(.liveFinalRecovery, area: .application, operation: active.session.id)
                    if let draft = ending.draft { startDraftCleanup(draft) }
                    let engine = try await active.readiness.value
                    try active.session.checkCancellation()
                    let run = try await RecordedAudioPipeline(engine: engine, options: active.lease.options).transcribe(audio.fileURL)
                    raw = run.rawText
                    timings.asrMilliseconds += run.timings.asrMilliseconds
                }
                self.diagnostics.developmentLog.record(.transcriptReady, area: .application, operation: active.session.id)
                try session.checkCancellation()
                if let practice = session.practice {
                    practice.finish(raw, interrupted: session.historyOnly)
                    if let id = session.overlayID { self.overlay.hide(session: id) }
                    return
                }
                if let command = session.commandSettings {
                    await self.completeCommand(raw, command: command, session: session, captureMilliseconds: active.captureMilliseconds)
                    return
                }
                try await self.completeDictation(raw, model: active.lease.modelID, audioURL: audio.fileURL,
                    duration: audio.duration, timings: timings, session: active.session, drafts: drafts)
            } catch is CancellationError {
                if !active.session.cancelled, let practice = active.session.practice {
                    practice.state = .idle
                    if let id = active.session.overlayID { self.overlay.hide(session: id) }
                }
            } catch {
                await active.frameTask?.value
                guard !active.session.cancelled else { return }
                await self.recordFailedDictation(active, failure: active.failure == nil ? .transcriptionFailed : Self.diagnostic(active.failure!))
            }
        }, completed: { [weak self] in
            guard let self else { return }
            await active.cancelTask?.value
            await active.startTask?.value
            _ = try? await active.stopTask?.value
            active.discardCommandAudio()
            active.finishEvents()
            await active.frameTask?.value
            await active.eventTask?.value
            await active.levelTask?.value
            await active.live.cancel()
            active.earlyCleanupTask?.cancel()
            active.earlyCleanup?.cancel()
            // A take that ended before its operation took the key-up cleanup leaves it to cancel here.
            active.releaseCleanup?.cancel()
            if let release = await active.releaseCleanup?.value { release.cancel() }
            await active.textTask?.value
            _ = try? await active.readiness.value
            if active.session.practice != nil {
                active.session.discardPracticeAudio()
            } else if active.session.commandSettings != nil {
                self.hotkeys.commandFinished(active.session.id)
            } else if active.session.cancelled, !active.session.audioOwnedByHistory, let audio = active.audio {
                try? FileManager.default.removeItem(at: audio.fileURL)
            }
            active.audio?.unlock()
            self.speechModels.endSession(active.lease)
            self.meetings.dictationEnded(active.session.id)
            self.liveSessions[active.session.id] = nil
            self.dictationSessions[active.session.id] = nil
            if active.countedForProcessing { self.hotkeys.processingCompleted() }
            self.applyWarmMicrophone()
        })
    }

    private func cancelDictation(_ active: ActiveDictation) {
        guard !active.session.cancelled else { return }
        active.commandHintTask?.cancel()
        // Cancelling closes the take's mic now; what a meeting hears after it is the meeting's, even while the take
        // still waits for a loading model before it ends.
        meetings.dictationCaptureEnded(active.session.id)
        if let practice = active.session.practice, practice.state.busy { practice.state = .idle }
        hotkeys.commandFinished(active.session.id)
        processingQueue.cancel(active.session)
        if let id = active.captureID, let directory = try? active.session.practiceDirectory ?? captureDirectory ?? AudioCaptureService.defaultDirectory() {
            AudioCaptureService.discardRecording(id, in: directory)
        }
        active.startTask?.cancel()
        // A close already under way is settled by the capture service's cancel below; its transcript isn't needed.
        active.finalTranscript?.cancel()
        active.sounds?.end(sessionID: active.session.id, playStop: false)
        active.readiness.cancel()
        if let overlayID = active.session.overlayID { overlay.hide(session: overlayID) }
        if activeCapture === active { activeCapture = nil; hotkeys.cancelRecording() }
        active.cancelTask = Task { @MainActor [weak self] in
            await active.startTask?.value
            if let self, let captureID = active.captureID, await self.capture.activeSessionID == captureID {
                do { try await self.capture.cancel(sessionID: captureID) }
                catch { self.diagnostics.report(.microphoneCaptureFailed, operation: active.session.id) }
            }
            if active.session.commandSettings != nil {
                if let closing = active.captureStop {
                    do { active.audio = try await closing.value }
                    catch let failure as AudioCaptureFailure { active.failure = failure }
                    catch {}
                }
                active.discardCommandAudio()
            }
            await active.audioReduction?.finish()
            active.finishEvents()
            await active.frameTask?.value
            await active.eventTask?.value
        }
        let cancellation = active.cancelTask
        captureDrainTask = Task { await cancellation?.value }
        enqueueDictation(active)
    }

    private func recordFailedDictation(_ active: ActiveDictation, failure: DiagnosticFailure) async {
        if let practice = active.session.practice {
            if let id = active.session.overlayID { overlay.hide(session: id) }
            practice.state = .hint(active.failure == nil ? "I couldn’t transcribe that. Try again." : "I couldn’t hear you. Check the microphone in Audio settings.")
            return
        }
        diagnostics.report(failure, operation: active.session.id,
                           captureFailure: active.failure.map { [$0.kind.rawValue, $0.site].compactMap(\.self).joined(separator: " at ") })
        if let overlayID = active.session.overlayID {
            let notice = active.session.commandSettings != nil && failure == .transcriptionFailed
                ? OverlayNotice(message: "I couldn’t make out the command. I kept your text.")
                : OverlayNotice(failure)
            overlay.update(.error(notice), session: overlayID)
            overlay.hide(after: 4, session: overlayID)
        }
        guard active.session.commandSettings == nil, let url = active.audio?.fileURL ?? active.failure?.recoveryURL,
              FileManager.default.isReadableFile(atPath: url.path) else { return }
        let session = active.session
        // Retranscribing from History should still use project terms detected while recording.
        await session.resolveProject()
        let duration = (try? AVAudioFile(forReading: url)).map { Double($0.length) / $0.processingFormat.sampleRate } ?? 0
        var entry = Self.untranscribed(session, model: active.lease.modelID)
        entry.audioDuration = active.audio?.duration ?? duration
        entry.latencies = DictationTimings(captureMilliseconds: active.captureMilliseconds,
                                           asrMilliseconds: await active.live.computeMilliseconds)
        entry.processingWarning = failure.message
        let saved = await history.record(entry, untrimmedAudioURL: url, ownsAudioSource: true)
        session.audioOwnedByHistory = true
        if saved { try? FileManager.default.removeItem(at: url) }
    }

    /// A dictation with no text yet, as History keeps one that fails and as its recording is noted from the start.
    private static func untranscribed(_ session: DictationSession, model: String) -> HistoryEntry {
        HistoryEntry(id: session.id, rawText: "", finalText: "", targetBundleIdentifier: session.target?.bundleIdentifier,
                     targetApplicationName: session.target?.localizedName, dictionaryBundleIdentifier: session.dictionaryScope,
                     dictionaryProject: session.dictionaryProject?.name, createdAt: session.createdAt, model: model)
    }

    /// Applied in order on the capture thread: opening a device can block.
    private func applyWarmMicrophone() {
        guard servicesEnabled, !shuttingDown, activeCapture == nil else { return }
        let enabled = permissions.snapshot.microphone == .authorized && defaults.bool(forKey: "audio.keepMicrophoneWarm")
        let ranking = microphones.ranking
        let highStereo = defaults.object(forKey: "audio.bluetoothHighStereo") as? Bool ?? true
        warmTask = Task { [previous = warmTask, capture, weak self] in
            await previous?.value
            await capture.setHighStereo(enabled: highStereo)
            do { try await capture.setWarmMicrophone(enabled: enabled, ranking: ranking) }
            // A dictation took the microphone first; it reapplies this when it finishes.
            catch let failure as AudioCaptureFailure where failure.kind == .alreadyRecording {}
            catch { self?.diagnostics.report(Self.diagnostic(error as? AudioCaptureFailure ?? AudioCaptureFailure(.startFailed))) }
        }
    }

    private static func diagnostic(_ failure: AudioCaptureFailure) -> DiagnosticFailure {
        switch failure.kind {
        case .permissionMissing: .microphonePermissionMissing
        case .deviceUnavailable: .microphoneUnavailable
        case .allZeroStream: .microphoneMuted
        default: .microphoneCaptureFailed
        }
    }

    func showFailure(_ failure: DiagnosticFailure, pasteRecovery: OverlayNotice.PasteRecovery = .pasteLast) {
        guard !shuttingDown else { return }
        diagnostics.report(failure)
        mascotState = .warning
        // A background operation must not replace the current dictation's text.
        guard dictationSessions.isEmpty else { return }
        let session = overlay.begin { [weak self] in self?.overlay.hide() }
        var notice = OverlayNotice(failure)
        notice.pasteRecovery = pasteRecovery
        overlay.update(.error(notice), session: session)
        overlay.hide(after: 4, session: session)
    }

    /// A held recovery clipboard doesn't block an update: once the installer is running it's let go, as Quit Anyway does
    /// (see `releaseRecoveryForRelaunch`).
    var updateBlocker: UpdateBlocker? {
        UpdateBlocker.first(quitting: shuttingDown,
                            dictating: !dictationSessions.isEmpty || activeCapture != nil || insertionTask != nil || insertion.busy,
                            unsavedHistory: !history.pending.isEmpty,
                            notInstalled: Self.runsFromDiskImage)
    }

    /// Where gob.lin runs from doesn't change while it runs.
    static let runsFromDiskImage = UpdateInstaller.runsFromDiskImage()

    /// A stalled input can hold up the capture drain past the quit deadline.
    func discardPendingPracticeAudio() {
        for active in liveSessions.values { active.session.discardPracticeAudio() }
    }

    func shutdown() async {
        guard !shuttingDown else { return }
        shuttingDown = true
        unsavedCommand = nil
        pastePanel?.dismiss()
        updates.stop()
        // First, since a fetch from a link can take a couple of seconds to stop its tools. Its work uses the speech model too.
        let recordingsShutdown = Task { [recordings] in await recordings.shutdown() }
        diagnostics.developmentLog.record(.shutdownRequested, area: .application)
        hotkeys.shutdown()
        menuBarHotkey?.unregister()
        permissions.stop()
        insertionTask?.cancel()
        await insertionTask?.value
        insertionTask = nil
        for active in Array(liveSessions.values) { cancelDictation(active) }
        // The meeting's last chunks use the speech model, so it closes before the model shuts down.
        meetingSurfaces?.shutdown()
        await meetings.shutdown()
        await recordingsShutdown.value
        let modelShutdown = Task { [speechModels] in await speechModels.shutdown() }
        await processingQueue.shutdown()
        await captureDrainTask?.value
        if servicesEnabled { await capture.shutdown() }
        dictationSessions.removeAll()
        await modelShutdown.value
        editWatcher.cancel()
        insertion.shutdown()
        history.stopAudio()
        await historySync.stop()
        audioPreview.stop(reason: .shutdown)
        overlay.shutdown()
        subscriptions.removeAll()
        rewriteCredentials.reset()
        diagnostics.developmentLog.record(.appStopped, area: .application)
    }

    /// Repeat-pair grace (15 ms) plus one input buffer (at least the capture pipeline's 120 ms ceiling).
    static func commandCutoffAllowed(released: ContinuousClock.Instant, cutoff: ContinuousClock.Instant, bufferMilliseconds: Double?) -> Bool {
        let buffer = max(120, bufferMilliseconds ?? 120)
        let limit = Duration.milliseconds(15 + Int(buffer.rounded(.up)))
        return cutoff >= released && released.duration(to: cutoff) <= limit
    }

    func storeCommandResult(_ result: CommandResult) async -> OverlayPhase? {
        let saved = await history.saveCommand(result)
        guard !shuttingDown else { return nil }
        if saved { return .commandSaved(result.id) }
        keepUnsavedCommand(result)
        return .commandUnsaved(result.id)
    }

    func keepUnsavedCommand(_ result: CommandResult) {
        if let previous = unsavedCommandID { overlay.withdraw { $0 == .commandUnsaved(previous) } }
        unsavedCommand = result
    }

    func discardCommandResult(_ id: UUID) {
        guard unsavedCommandID == id else { return }
        unsavedCommand = nil
        overlay.withdraw { $0 == .commandUnsaved(id) }
    }

    func copyCommandResult(_ id: UUID) {
        guard let result = unsavedCommand, result.id == id, !insertion.busy, insertionTask == nil else { return }
        pasteboard.clearContents()
        guard pasteboard.setString(result.text, forType: .string) else {
            overlay.withdraw { $0 == .commandUnsaved(id) }
            let notice = OverlayNotice(message: "I couldn’t copy the command result. Try again from the menu bar.")
            overlay.showCompletion(.error(notice), session: UUID())
            return
        }
        discardCommandResult(id)
    }

    /// Only an undelivered result can enter Commands. Never record the selection, instruction or audio.
    private func completeCommand(_ raw: String, command: DictationSession.CommandSettings, session: DictationSession, captureMilliseconds: Double) async {
        guard let id = session.overlayID, !session.cancelled else { return }
        let settings = command.cleanup
        func settingsUnchanged() -> Bool {
            rewriteCredentials.revision == command.credentialRevision && RewriteSettingsStore.load(defaults: defaults) == settings
        }
        func refuse(_ message: String) {
            guard !session.cancelled else { return }
            overlay.showCompletion(.error(OverlayNotice(message: message)), session: id)
        }
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            refuse("I didn’t hear a command. Try saying “Make it shorter.”")
            return
        }
        guard let selection = session.commandSource else { return }
        let changed = "Cleanup settings changed, so I left the selection alone."
        guard hotkeys.permitsCommand(session.id), !Task.isCancelled else { return }
        guard settingsUnchanged(),
              let key = try? rewriteCredentials.key(for: settings) else { refuse(changed); return }
        if overlay.owns(id) {
            overlay.model.cleanupLabel = settings.providerDisplayName
            overlay.update(.polishing, committed: raw, tentative: "", session: id)
        }
        let replacement: String
        do {
            replacement = try await VoiceCommand.apply(raw, to: selection, settings: settings, apiKey: key,
                                                          connection: session.commandConnection)
        } catch {
            guard !Task.isCancelled else { return }
            if error as? RewriteFailure == .timeout { refuse("The command took too long, so I kept your text.") }
            else { refuse("I couldn’t apply that command with \(settings.providerDisplayName). I kept your text.") }
            return
        }
        guard !session.cancelled, !Task.isCancelled else { return }
        guard settingsUnchanged() else { refuse(changed); return }
        func keepResult() async {
            guard !session.cancelled, !Task.isCancelled, hotkeys.permitsCommand(session.id) else { return }
            guard settingsUnchanged() else { refuse(changed); return }
            hotkeys.commandFinished(session.id)
            let result = CommandResult(text: replacement, applicationName: session.target?.localizedName,
                                       bundleIdentifier: session.target?.bundleIdentifier)
            if let notice = await storeCommandResult(result) { overlay.showCompletion(notice, session: id) }
        }
        guard let field = session.commandDestination, insertionTask == nil, !insertion.busy else {
            await keepResult()
            return
        }
        finishEditObservation()
        var sent = false
        let outcome = await insertion.insertCommand(replacement, in: field, whileAllowed: {
            settingsUnchanged() && self.hotkeys.permitsCommand(session.id)
        }) { [weak self] in
            // The editor owns the edit now. Let clipboard verification finish even if the next take starts.
            guard let self else { return }
            sent = true
            self.hotkeys.commandFinished(session.id)
            if self.overlay.owns(id) { self.overlay.model.commandSent = true }
        }
        insertions += 1
        guard !session.cancelled else { return }
        switch outcome {
        case .success:
            let seconds = (Self.milliseconds(since: session.captureStarted) - captureMilliseconds) / 1000
            let result = OverlayResult(application: NSRunningApplication(processIdentifier: field.pid)?.localizedName,
                                       words: replacement.split(whereSeparator: \.isWhitespace).count, seconds: max(0, seconds))
            overlay.update(.inserted(result), session: id)
            overlay.hide(after: 0.6, session: id)
        case .replacedWithClipboardRecovery:
            refuse(overlay.owns(id)
                ? "I applied the command. Choose Restore Previous Clipboard in the menu bar to get your clipboard back."
                : "I applied the command, but couldn’t restore your clipboard automatically.")
        case .failure where !sent: await keepResult()
        default: refuse("I couldn’t confirm the edit. Check the text before trying again.")
        }
    }

    private func completeDictation(_ raw: String, model: String, audioURL: URL,
                                  duration: Double, timings: DictationTimings,
                                  session: DictationSession, drafts: [DraftCleanup] = []) async throws {
        try session.checkCancellation()
        // A draft whose words match, processed with the current settings and the profile for where the text lands now,
        // stands for the final transcript; exact matches are tried first.
        let route = await profileRoute(for: session)
        let inputs = processingInputs(route.profile, dictation: raw)
        var candidates: [(draft: DraftCleanup, match: DraftTranscriptMatch)] = []
        for draft in drafts {
            // Words first: a draft of other words is never waited for.
            let match = DraftTranscriptMatch(draft: draft.text, final: raw)
            guard match != .different else { draft.cancel(); continue }
            let inputsTask = draft.inputs
            guard await withTaskCancellationHandler(operation: { await inputsTask.value }, onCancel: { draft.cancel() }) == inputs else { continue }
            if match == .same { candidates.insert((draft, match), at: 0) } else { candidates.append((draft, match)) }
        }
        var drafted: TranscriptProcessingResult?
        for (draft, match) in candidates {
            // Cancelling the take stops the provider request instead of waiting out its deadline.
            let task = draft.task
            let value = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            try session.checkCancellation()
            guard let result = value else { continue }
            if match.keeps(result) {
                // History keeps the final transcript, not the draft's spelling of the same words.
                drafted = result.withFinalTranscript(raw)
                break
            }
            if let fallback = match.providerFallback(result, final: raw) { drafted = fallback; break }
        }
        for draft in drafts { draft.cancel() }
        try session.checkCancellation()
        if let drafted {
            diagnostics.developmentLog.record(.draftCleanupUsed, area: .rewrite, severity: drafted.warning == nil ? .info : .warning,
                                              operation: session.id)
            reportProcessingOutcome(drafted)
        } else if !drafts.isEmpty {
            diagnostics.developmentLog.record(.draftCleanupDiscarded, area: .rewrite, operation: session.id)
        }
        let result: TranscriptProcessingResult
        if let drafted { result = drafted }
        else { result = await cleanup(raw, session: session, inputs: inputs, reportsOutcome: true) }
        try await finishDictation(result, model: model, audioURL: audioURL, duration: duration, timings: timings, session: session,
                                  route: route)
    }

    /// A cleanup started before the final transcript, with the profile for where the text would land now.
    private func draftCleanup(_ text: String, session: DictationSession, showsProgress: Bool = true) -> DraftCleanup {
        let inputs = Task { @MainActor [weak self] () -> ProcessingInputs? in
            guard let self, !Task.isCancelled, !session.cancelled else { return nil }
            return self.processingInputs(await self.profileRoute(for: session).profile, dictation: text)
        }
        return DraftCleanup(text: text, inputs: inputs, task: Task { @MainActor [weak self] in
            // A draft replaced or cancelled while its profile was being picked never starts cleanup.
            guard let used = await inputs.value, !Task.isCancelled, !session.cancelled else { return nil }
            return await self?.cleanup(text, session: session, inputs: used, reportsOutcome: false, showsProgress: showsProgress)
        })
    }

    /// Shows the transcript being polished, then processes it with the take's project and landing-field context.
    /// `showsProgress: false` leaves the overlay alone, for a cleanup started while the user is still talking.
    private func cleanup(_ raw: String, session: DictationSession, inputs: ProcessingInputs, reportsOutcome: Bool,
                         showsProgress: Bool = true) async -> TranscriptProcessingResult {
        let settings = inputs.settings
        if showsProgress, let overlayID = session.overlayID, overlay.owns(overlayID), !session.cancelled, settings.enabled, settings.cleanup != .none,
           !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            overlay.model.cleanupLabel = Self.cleanupLabel(inputs)
            overlay.update(.polishing, committed: raw, tentative: "", session: overlayID)
        }
        let context = await completionContext(for: session)
        return await processTranscript(raw, scope: session.dictionaryContext, context: context, probe: session.probe, reportsOutcome: reportsOutcome, inputs: inputs)
    }

    /// "Light · Cerebras" for Everywhere, "Code · Light · Cerebras" for a profile, "Code · Custom · Cerebras" for its own prompt.
    static func cleanupLabel(_ inputs: ProcessingInputs) -> String {
        let profile = inputs.profile
        let parts = (profile.isEverywhere ? [] : [profile.name])
            + [profile.prompt == nil ? profile.cleanup.title : "Custom", inputs.settings.provider.title]
        return parts.joined(separator: " · ")
    }

    /// Settles the project and reads where the text lands, once per take.
    private func completionContext(for session: DictationSession) async -> DictationContext? {
        if let settled = session.completionContext { return await settled.value }
        let task = Task { @MainActor [weak self] () -> DictationContext? in
            guard let self else { return nil }
            // Without project terms only suggestions need the project, and they can wait for slow detection in the background.
            let needsProject = dictionary.entries.contains { !$0.projects.isEmpty }
            await session.resolveProject(within: .milliseconds(needsProject ? 300 : 20))
            dictionary.lastContext = (session.target?.localizedName, session.dictionaryScope, session.dictionaryProject)
            if let project = session.dictionaryProject { dictionary.offerTerms(from: project) }
            else if !needsProject, session.projectDetection != nil {
                Task { [weak self] in
                    await session.resolveProject(within: .milliseconds(1500))
                    guard let self, let project = session.dictionaryProject else { return }
                    // A later dictation may have finished first; its context stays.
                    if dictionary.lastContext?.bundleIdentifier == session.dictionaryScope, dictionary.lastContext?.project == nil {
                        dictionary.lastContext = (session.target?.localizedName, session.dictionaryScope, project)
                    }
                    dictionary.offerTerms(from: project)
                }
            }
            session.contextInsertions = insertions
            // Read with the field, so a take that pastes in between makes both stale together.
            let previous = insertion.lastTake
            let context = await session.currentContext()?.following(previous, in: session.contextField?.pid)
            var read = DevelopmentDetails()
            read.succeeded = context != nil
            read.fieldCharacters = context.map { ($0.textBefore + $0.selectedText + $0.textAfter).count }
            read.nearbyCharacters = context?.nearbyText.count
            read.nearbyElements = session.nearby?.elements
            read.nearbyMilliseconds = session.nearby?.milliseconds
            diagnostics.developmentLog.record(.screenContextRead, area: .application, operation: session.id, details: read)
            return context
        }
        session.completionContext = task
        return await task.value
    }

    /// Shared completion path, including successful cleanup that leaves nothing to insert.
    /// `route` names the profile in the chip and History, and may ask about the app the text landed in.
    func finishDictation(_ result: TranscriptProcessingResult, model: String, audioURL: URL,
                         duration: Double, timings: DictationTimings, session: DictationSession, route: ProfileRoute? = nil) async throws {
        try session.checkCancellation()
        var result = result
        var timings = timings
        timings.rewriteMilliseconds = result.timings.rewriteMilliseconds
        var warning = result.warning?.message
        var warningFailure = result.warning
        let text = result.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        var insertionAttempted = false
        var insertionAnchor: InsertionAnchor?
        var chipShown = false
        var delivered = false
        var deliverySeconds = 0.0
        var readyToPaste = false
        var pasteUnverifiable = false
        var deliveryApplication = session.destination == .originalField ? session.target : nil
        let shownProfile = route.flatMap { $0.profile.isEverywhere ? nil : $0.profile.name }
        if !text.isEmpty {
            lastTranscript = result.finalText
            if let overlayID = session.overlayID {
                overlay.update(.transcribing, committed: result.finalText, tentative: "", session: overlayID)
            }
            if !session.historyOnly {
                let insertionStart = ContinuousClock.now
                if !insertion.busy && insertionTask == nil {
                    insertionAttempted = true
                    let insertionTarget: FocusedText?
                    if session.destination == .currentField {
                        let focused = FocusedText.capture(timeout: 0.05)
                        deliveryApplication = focused.flatMap { $0.pid == getpid() ? nil : NSRunningApplication(processIdentifier: $0.pid) }
                        insertionTarget = deliveryApplication == nil ? nil : focused
                    } else {
                        insertionTarget = session.target?.isTerminated == false ? session.originalText : nil
                    }
                    var started = DevelopmentDetails()
                    // No DOM class here: that read would add an Accessibility round trip before delivery.
                    started.field(insertionTarget?.shape())
                    diagnostics.developmentLog.record(.insertionStarted, area: .insertion, operation: session.id, details: started)
                    let showChip = { [weak self] in
                        guard !chipShown, result.warning == nil, let self, let overlayID = session.overlayID else { return }
                        chipShown = true
                        // Key-up is when capture ended; the chip reports key-up to text.
                        let seconds = (Self.milliseconds(since: session.captureStarted) - timings.captureMilliseconds) / 1000
                        self.overlay.update(.inserted(OverlayResult(application: deliveryApplication?.localizedName,
                            words: result.finalText.split(whereSeparator: \.isWhitespace).count,
                            seconds: seconds.isFinite ? max(0, seconds) : 0, profile: shownProfile)), session: overlayID)
                        self.overlay.hide(after: 0.6, session: overlayID)
                    }
                    // Pastes report as soon as they're sent; direct Accessibility writes once verified.
                    finishEditObservation()
                    pendingEditObservationID = session.id
                    result = await insertion.insert(result, into: insertionTarget, onPasteSent: { [weak self] in
                        self?.diagnostics.developmentLog.record(.pasteSent, area: .insertion, operation: session.id)
                        showChip()
                    })
                    lastTranscript = result.finalText
                    insertions += 1
                    insertionAnchor = insertion.takeLastAnchor()
                    var details = DevelopmentDetails()
                    if case .failure(let failure) = insertion.outcome {
                        details.failure = failure
                        details.succeeded = false
                        if warning == nil { warning = failure.message; warningFailure = failure }
                    } else if case .success = insertion.outcome {
                        delivered = true
                        details.succeeded = true
                        deliverySeconds = (Self.milliseconds(since: session.captureStarted) - timings.captureMilliseconds) / 1000
                    }
                    else if case .readyToPaste = insertion.outcome {
                        readyToPaste = true
                        details.succeeded = false
                        warning = insertion.status
                        warningFailure = nil
                    }
                    else if case .unverified = insertion.outcome {
                        pasteUnverifiable = insertion.unverifiable
                        warning = warning ?? insertion.status
                    }
                    details.insertion(insertion)
                    diagnostics.developmentLog.record(.insertionFinished, area: .insertion, operation: session.id, details: details)
                } else {
                    let failure: DiagnosticFailure = .insertionNotAcknowledged
                    diagnostics.report(failure, operation: session.id)
                    if warning == nil { warning = failure.message; warningFailure = failure }
                }
                timings.insertionMilliseconds = Self.milliseconds(since: insertionStart)
            }
        } else if !result.intentionallyEmpty, warning == nil {
            warning = DiagnosticFailure.noTranscriptAvailable.message
            warningFailure = .noTranscriptAvailable
        }
        // Once insertion starts, retain its text/audio even if cancellation interrupts acknowledgement.
        if !insertionAttempted { try session.checkCancellation() }
        let entry = HistoryEntry(id: session.id, rawText: result.rawText, finalText: result.finalText,
            tone: result.tone.rawValue, polished: result.polished,
            targetBundleIdentifier: deliveryApplication?.bundleIdentifier,
            targetApplicationName: deliveryApplication?.localizedName, dictionaryBundleIdentifier: session.dictionaryScope,
            dictionaryProject: session.dictionaryProject?.name, createdAt: session.createdAt, completedAt: Date(), audioDuration: duration, model: model, latencies: timings,
            processingWarning: warning, profile: route?.profile.name, profileID: route?.profile.id)
        let saved = await history.record(entry, untrimmedAudioURL: audioURL, ownsAudioSource: true, screenContext: result.screenContext)
        if saved, pendingEditObservationID == session.id, insertion.watchEdits, !shuttingDown,
           let anchor = insertionAnchor {
            let dictated = result.finalText, scope = session.dictionaryContext
            editWatcher.start(entryID: entry.id, anchor: anchor) { [weak self] observation in
                Task { @MainActor in
                    await self?.history.applyEditObservation(observation)
                    if observation.outcome == .edited, let edited = observation.editedText, let self {
                        let offers = self.dictionary.offerCorrection(dictated: dictated, edited: edited, scope: scope)
                        // One at a time: the overlay queues each offer behind the one on screen.
                        if self.defaults.object(forKey: "overlay.termSuggestions") as? Bool ?? true {
                            offers.forEach(self.overlay.showSuggestion)
                        }
                    }
                }
            }
        }
        if pendingEditObservationID == session.id { pendingEditObservationID = nil }
        session.audioOwnedByHistory = true
        if saved { try? FileManager.default.removeItem(at: audioURL) }
        if let overlayID = session.overlayID, !session.cancelled, !Task.isCancelled {
            if readyToPaste {
                overlay.showCompletion(.readyToPaste(application: deliveryApplication?.localizedName), session: overlayID)
            } else if delivered {
                let notice = warning.map { OverlayNotice(message: $0, failure: warningFailure) }
                if !chipShown || warning != nil {
                    overlay.showCompletion(.inserted(OverlayResult(application: deliveryApplication?.localizedName,
                        words: entry.wordCount, seconds: deliverySeconds.isFinite ? max(0, deliverySeconds) : 0, notice: notice,
                        profile: shownProfile)), session: overlayID)
                }
                // Only about the app the text landed in, never one glanced at mid-take.
                if let question = route?.question, deliveryApplication?.bundleIdentifier == question.bundleIdentifier,
                   defaults.object(forKey: "overlay.profileQuestions") as? Bool ?? true, profileRouter.didAsk(question) {
                    overlay.showCompletion(.profileQuestion(question), session: UUID())
                }
                if saved, warning == nil { await celebrateTreasure(after: overlayID) }
            } else if let warning {
                overlay.update(.error(OverlayNotice(message: warning, failure: warningFailure)), session: overlayID)
                overlay.hide(after: 4, session: overlayID)
                // An app that doesn't expose its text can't confirm a paste, but it landed, so a treasure follows the
                // notice. One whose check ran out may not have landed, so it waits.
                if saved, pasteUnverifiable, result.warning == nil { await celebrateTreasure(after: overlayID) }
            } else {
                overlay.hide(after: 0.8, session: overlayID)
                if saved, insertionAttempted { await celebrateTreasure(after: overlayID) }
            }
        }
    }

    /// Celebrates at most one treasure a day after a dictation lands. The save's own recount files the dictation; this
    /// waits for it. The count can outlast the inserted chip, so the treasure replaces the chip if it's still up and
    /// otherwise shows once the overlay is free. It's picked, and the day's moment spent, only when it can show, so
    /// nothing is celebrated while a meeting records or after celebrations are turned off.
    private func celebrateTreasure(after overlayID: UUID) async {
        if meetings.isRecording { hoard.notice(.lurker); return }
        guard hoard.celebrates else { return }
        await hoard.refresh()
        guard !Task.isCancelled, !shuttingDown else { return }
        overlay.showTreasure(after: overlayID) { [weak self] in
            guard let self, !self.shuttingDown, !self.meetings.isRecording else { return nil }
            return self.hoard.celebration()
        }
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: .now).components
        return Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
    }

    /// Microphones are listed off the main thread, then everything else is read fresh on return.
    private func refreshDiagnostics() {
        guard !shuttingDown, servicesEnabled else { return applyDiagnostics(microphones: nil) }
        Task { [weak self] in
            let microphones = await Task.detached(priority: .utility) { DiagnosticsModel.discoverMicrophones() }.value
            self?.applyDiagnostics(microphones: microphones)
        }
    }

    private func applyDiagnostics(microphones: DiagnosticsModel.Microphones?) {
        guard !shuttingDown else { return }
        let engineStatus: DiagnosticEngineStatus
        switch speechModels.state {
        case .ready: engineStatus = .ready
        case .preparing, .unloading, .cancelling: engineStatus = .loading
        default: engineStatus = .unavailable
        }
        diagnostics.refresh(permissions: permissions.snapshot, secureInput: hotkeys.secureInput, engineStatus: engineStatus, microphones: microphones)
    }

    private func synchronizeMascot() {
        let state: MascotState
        if diagnostics.hasWarning { state = .warning }
        else {
            switch overlay.model.phase {
            case .arming, .listening: state = .recording
            case .transcribing, .polishing: state = .transcribing
            case .error, .readyToPaste, .commandUnsaved: state = .warning
            case .commandSaved: state = .idle
            case .hidden, .inserted, .treasure, .newMicrophone, .termSuggestion, .termAdded, .profileQuestion, .meetingOffer, .meetingRecording,
                 .meetingReady, .meetingInterrupted, .meetingQuiet: state = .idle
            }
        }
        if mascotState != state { mascotState = state }
    }
}

/// An AI cleanup started before the final transcript, from the text the live path had so far.
struct DraftCleanup {
    let text: String
    /// Settled first, once the take's profile is known.
    let inputs: Task<ProcessingInputs?, Never>
    let task: Task<TranscriptProcessingResult?, Never>

    func cancel() { inputs.cancel(); task.cancel() }
}

/// The settings, profile and dictionary processing used, besides the transcript. The settings have the profile's
/// level and formatting.
struct ProcessingInputs: Equatable {
    let settings: RewriteSettings
    let profile: CleanupProfile
    let entries: [DictionaryEntry]
}
