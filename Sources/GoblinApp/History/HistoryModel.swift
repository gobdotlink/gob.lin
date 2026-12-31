import AVFoundation
import GoblinCore
import GoblinEngines
import SwiftUI

struct HistoryReprocessResult {
    var rawText: String
    var finalText: String
    var tone: String
    var polished: Bool
    var model: String
    var latencies: DictationTimings
    var warning: String? = nil
    var profile: String? = nil
    var profileID: String? = nil
    var screenContext: HistoryScreenContext? = nil
}

struct PendingHistoryEntry: Identifiable {
    var entry: HistoryEntry
    var audioURL: URL?
    var ownsAudioSource: Bool
    var screenContext: HistoryScreenContext?
    var id: UUID { entry.id }
}

@MainActor
final class HistoryModel: NSObject, ObservableObject, AVAudioPlayerDelegate {
    /// The entry, its audio, its chosen profile (nil: the one it used, or its app's), and its local screen context.
    typealias ReprocessAction = (HistoryEntry, URL?, String?, HistoryScreenContext?) async throws -> HistoryReprocessResult

    @Published private(set) var entries: [HistoryEntry] = []
    @Published private(set) var revision = 0
    @Published private(set) var pending: [PendingHistoryEntry] = []
    @Published private(set) var isLoading = false
    @Published private(set) var hasMore = false
    enum Section { case dictations, commands }
    @Published var section: Section = .dictations
    @Published var commandSearch = "" {
        didSet {
            guard commandSearch != oldValue else { return }
            commandRequest = UUID()
            commandLimit = 200
            requestedCommand = nil
            commandFocus = nil
            commandUnavailable = false
            commands = []
            moreCommands = false
        }
    }
    @Published var commandFocus: UUID? {
        didSet {
            if commandFocus != nil {
                requestedCommand = nil
                commandUnavailable = false
            }
        }
    }
    @Published private(set) var commandUnavailable = false
    private var requestedCommand: UUID?
    private var commandLimit = 200
    @Published private(set) var commands: [CommandResult] = []
    @Published private(set) var moreCommands = false
    @Published var searchText = ""
    @Published var filter: HistoryFilter = .all
    @Published private(set) var counts = HistoryCounts()
    @Published var errorMessage: String?
    @Published var retranscribeAction: ReprocessAction?
    @Published var rewriteAction: ReprocessAction?
    @Published private(set) var retention: HistoryRetention
    @Published private(set) var playingEntryID: UUID?
    private var playRequest: UUID?
    @Published private(set) var lastFailure: DiagnosticFailure?
    var onRecorded: ((HistoryEntry) -> Void)?
    /// Told about every write here, so iCloud hears about it.
    weak var sync: HistorySyncModel?
    private(set) var store: HistoryStore?
    private let directory: URL?
    let defaults: UserDefaults
    private var requestID = UUID()
    private var player: AVAudioPlayer?

    init(directory: URL? = nil, defaults: UserDefaults = .standard) {
        self.directory = directory
        self.defaults = defaults
        self.retention = defaults.data(forKey: "history.retention")
            .flatMap { try? JSONDecoder().decode(HistoryRetention.self, from: $0) } ?? HistoryRetention()
        super.init()
        do { store = try HistoryStore(directory: directory, retention: retention) }
        catch { lastFailure = .historyUnavailable; errorMessage = error.localizedDescription }
    }

    func refreshPendingConsent(_ settings: RewriteSettings) {
        for index in pending.indices where pending[index].screenContext?.isSaved == true {
            pending[index].screenContext = pending[index].screenContext?.authorizedForStorage(settings)
        }
    }

    /// A failed save keeps its text and original capture available for copy/retry.
    @discardableResult
    func record(_ entry: HistoryEntry, untrimmedAudioURL: URL? = nil, ownsAudioSource: Bool = false,
                screenContext: HistoryScreenContext? = nil) async -> Bool {
        // UserDefaults supports concurrent reads, including on the History store's actor.
        nonisolated(unsafe) let preferences = defaults
        let current: @Sendable () -> RewriteSettings = { RewriteSettingsStore.load(defaults: preferences) }
        let permitted = screenContext?.authorizedForStorage(current())
        do {
            if store == nil { store = try HistoryStore(directory: directory, retention: retention) }
            guard let store else { return false }
            let saved = try await store.insert(entry, untrimmedAudioURL: untrimmedAudioURL,
                                               screenContext: permitted, currentSettings: current)
            pending.removeAll { $0.id == entry.id }
            lastFailure = nil
            errorMessage = nil
            onRecorded?(saved)
            do { _ = try await store.applyRetention() }
            catch { lastFailure = .historyOperationFailed; errorMessage = "Dictation saved, but retention cleanup failed: \(error.localizedDescription)" }
            sync?.historyChanged()
            revision += 1
            await reload()
            return true
        } catch {
            if !pending.contains(where: { $0.id == entry.id }) {
                pending.append(PendingHistoryEntry(entry: entry, audioURL: untrimmedAudioURL, ownsAudioSource: ownsAudioSource,
                                                   screenContext: permitted?.authorizedForStorage(current())))
            } else {
                refreshPendingConsent(current())
            }
            errorMessage = "History could not save this dictation. Your raw text is still available below. \(error.localizedDescription)"
            lastFailure = .historySaveFailed
            return false
        }
    }

    /// Dictations a crash or force-quit cut off join History like failed ones, to transcribe again from their recording.
    func recoverDictations(in captures: URL, before launch: Date) async {
        guard let store else { return }
        let added = await Task.detached(priority: .utility) {
            await AudioCaptureService.recoverRecordings(in: captures, before: launch) { entry, audio in
                var entry = entry
                entry.processingWarning = "I quit before I finished this dictation, so I kept the recording."
                return try await store.recover(entry, untrimmedAudioURL: audio)
            }
        }.value
        guard added > 0 else { return }
        sync?.historyChanged()
        revision += 1
        await reload()
    }

    func retryPending() async {
        for item in pending {
            let saved = await record(item.entry, untrimmedAudioURL: item.audioURL, ownsAudioSource: item.ownsAudioSource,
                                     screenContext: item.screenContext)
            if saved, item.ownsAudioSource, let source = item.audioURL { try? FileManager.default.removeItem(at: source) }
        }
    }

    func saveCommand(_ result: CommandResult) async -> Bool {
        do {
            if store == nil { store = try HistoryStore(directory: directory, retention: retention) }
            guard let store, try await store.saveCommand(result) else { return false }
            revision += 1
            if section == .commands { await reloadCommands() }
            return true
        } catch {
            // The command overlay offers Copy. A dictation failure would point to unrelated pending audio.
            errorMessage = "I couldn’t save the command result. " + error.localizedDescription
            return false
        }
    }

    func deleteCommand(_ result: CommandResult) async {
        do {
            guard let store else { throw HistoryError.database("History is unavailable") }
            try await store.deleteCommand(result.id)
            revision += 1
            await reloadCommands()
        } catch { errorMessage = error.localizedDescription }
    }

    func requestCommand(_ id: UUID) {
        section = .commands
        commandSearch = ""
        commandFocus = nil
        requestedCommand = id
        commandUnavailable = false
        commandRequest = UUID()
    }

    private var commandRequest = UUID()
    func reloadCommands(limit: Int? = nil) async {
        guard let store else { return }
        if let limit { commandLimit = max(commandLimit, limit) }
        let request = UUID()
        commandRequest = request
        do {
            let page = try await store.commandPage(matching: commandSearch, limit: commandLimit,
                                                   including: requestedCommand ?? commandFocus)
            guard request == commandRequest else { return }
            let wanted = requestedCommand ?? commandFocus
            commandLimit = max(commandLimit, page.rows.count)
            commands = page.rows
            moreCommands = page.hasMore
            if let wanted {
                commandFocus = commands.contains(where: { $0.id == wanted }) ? wanted : nil
                commandUnavailable = requestedCommand != nil && commandFocus == nil
            } else if !commandUnavailable {
                commandFocus = commands.first?.id
            }
        } catch {
            guard request == commandRequest else { return }
            errorMessage = error.localizedDescription
        }
    }

    func reload() async {
        let id = UUID()
        requestID = id
        isLoading = true
        guard let store else { isLoading = false; return }
        do {
            let result = try await store.entries(matching: searchText, filter: filter, limit: 200)
            let counts = try await store.counts()
            guard id == requestID else { return }
            entries = result
            hasMore = result.count == 200
            self.counts = counts
            if section == .commands { await reloadCommands() }
        } catch {
            guard id == requestID else { return }
            errorMessage = error.localizedDescription
            lastFailure = .historyOperationFailed
        }
        if id == requestID { isLoading = false }
    }

    /// iCloud added or removed dictations.
    func remoteChanged() async {
        revision += 1
        await reload()
    }

    func loadMore() async {
        guard !isLoading, hasMore, let store else { return }
        let id = requestID
        let offset = entries.count
        isLoading = true
        do {
            let result = try await store.entries(matching: searchText, filter: filter, limit: 200, offset: offset)
            guard id == requestID else { return }
            entries.append(contentsOf: result)
            hasMore = result.count == 200
        } catch {
            guard id == requestID else { return }
            errorMessage = error.localizedDescription
            lastFailure = .historyOperationFailed
        }
        if id == requestID { isLoading = false }
    }

    /// Background write from the post-paste watcher. Failures stay silent:
    /// the dictation itself is already saved, and a deleted entry wins.
    func applyEditObservation(_ result: EditObservationResult) async {
        guard let store else { return }
        do {
            try await store.updateEditObservation(id: result.entryID, outcome: result.outcome,
                                                  editDistance: result.editDistance,
                                                  maximumEditDistance: result.maximumEditDistance,
                                                  editedText: result.editedText)
        } catch { return }
        sync?.historyChanged()
        if let index = entries.firstIndex(where: { $0.id == result.entryID }) {
            entries[index].editOutcome = result.outcome
            entries[index].editDistance = result.editDistance
            entries[index].maximumEditDistance = result.maximumEditDistance
            entries[index].editedText = result.outcome == .edited ? result.editedText : nil
            revision += 1
        }
    }

    func setStarred(_ starred: Bool, entry: HistoryEntry) async {
        do {
            try await store?.setStarred(starred, id: entry.id)
            sync?.historyChanged()
            if let index = entries.firstIndex(where: { $0.id == entry.id }) {
                if filter == .starred, !starred { entries.remove(at: index) }
                else { entries[index].starred = starred }
            } else if filter == .starred, starred {
                await reload()
            }
            if let counts = try? await store?.counts() { self.counts = counts }
        } catch { lastFailure = .historyOperationFailed; errorMessage = error.localizedDescription }
    }

    func delete(_ entry: HistoryEntry) async {
        if playingEntryID == entry.id { stopAudio() }
        do {
            try await store?.delete(id: entry.id)
            sync?.historyChanged()
            requestID = UUID()
            isLoading = false
            entries.removeAll { $0.id == entry.id }
            revision += 1
            if let counts = try? await store?.counts() { self.counts = counts }
        } catch { lastFailure = .historyOperationFailed; errorMessage = error.localizedDescription }
    }

    func saveRetention(_ policy: HistoryRetention) async {
        do {
            guard let store else { throw HistoryError.database("History is unavailable") }
            _ = try await store.applyRetention(policy)
            revision += 1
            defaults.set(try JSONEncoder().encode(policy), forKey: "history.retention")
            let raised = policy.keepsMore(than: retention)
            retention = policy
            if raised { sync?.keepRaised() } else { sync?.historyChanged() }
            await reload()
        } catch { lastFailure = .historyOperationFailed; errorMessage = error.localizedDescription }
    }

    func play(_ entry: HistoryEntry) async {
        if playingEntryID == entry.id { stopAudio(); return }
        let request = UUID()
        playRequest = request
        do {
            let file = try await store?.audioFileURL(for: entry.id)
            // Another Play, or Stop, while a just-saved recording was being made smaller.
            guard playRequest == request else { return }
            guard let audio = file else {
                errorMessage = "This dictation has no saved audio."
                lastFailure = .historyOperationFailed
                return
            }
            stopAudio()
            player = try AVAudioPlayer(contentsOf: audio)
            player?.delegate = self
            guard player?.play() == true else {
                errorMessage = "The saved audio could not be played."
                lastFailure = .historyOperationFailed
                return
            }
            playingEntryID = entry.id
        } catch { lastFailure = .historyOperationFailed; errorMessage = error.localizedDescription }
    }

    /// How far the current recording has played, 0 to 1.
    var playbackProgress: Double {
        guard let player, player.duration > 0 else { return 0 }
        return player.currentTime / player.duration
    }

    /// Loudness of the saved recording in even slices, 0 to 1, for the detail pane's waveform.
    func waveform(for entry: HistoryEntry, bars: Int = 72) async -> [Float] {
        guard entry.audioFilename != nil, let url = try? await store?.audioFileURL(for: entry.id) else { return [] }
        return await Task.detached(priority: .utility) { Self.peaks(url: url, bars: bars) }.value
    }

    nonisolated static func peaks(url: URL, bars: Int) -> [Float] {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(min(file.length, 48_000 * 600))),
              (try? file.read(into: buffer)) != nil, let samples = buffer.floatChannelData?[0] else { return [] }
        let count = Int(buffer.frameLength), slice = max(1, count / bars)
        var levels = stride(from: 0, to: count, by: slice).prefix(bars).map { start -> Float in
            let end = min(count, start + slice)
            var sum: Float = 0
            for index in start..<end { sum += samples[index] * samples[index] }
            return (sum / Float(end - start)).squareRoot()
        }
        let loudest = levels.max() ?? 0
        if loudest > 0 { levels = levels.map { $0 / loudest } }
        return levels
    }

    func stopAudio() {
        playRequest = nil
        player?.stop()
        player = nil
        playingEntryID = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let playerID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard self?.player.map(ObjectIdentifier.init) == playerID else { return }
            // A Play still waiting for its file goes on.
            let waiting = self?.playRequest
            self?.stopAudio()
            self?.playRequest = waiting
            if !flag { self?.lastFailure = .historyOperationFailed; self?.errorMessage = "Playback of the saved audio failed." }
        }
    }

    func reprocess(_ entry: HistoryEntry, transcribe: Bool, profile: String? = nil) async {
        guard let action = transcribe ? retranscribeAction : rewriteAction else {
            errorMessage = transcribe ? "Re-transcription is unavailable until a speech engine is selected." : "Enable and configure AI cleanup to rewrite this dictation."
            return
        }
        do {
            let audioURL = try await store?.audioFileURL(for: entry.id)
            let context = try await store?.screenContext(for: entry.id)
            let result = try await action(entry, audioURL, profile, context)
            let revised = HistoryEntry(rawText: result.rawText, finalText: result.finalText,
                                       tone: result.tone, polished: result.polished,
                                       targetBundleIdentifier: entry.targetBundleIdentifier,
                                       targetApplicationName: entry.targetApplicationName,
                                       dictionaryBundleIdentifier: entry.dictionaryBundleIdentifier,
                                       dictionaryProject: entry.dictionaryProject,
                                       audioDuration: entry.audioDuration, model: result.model,
                                       latencies: result.latencies, processingWarning: result.warning, profile: result.profile,
                                       profileID: result.profileID)
            let saved = await record(revised, untrimmedAudioURL: audioURL, screenContext: result.screenContext)
            if saved, let warning = result.warning { errorMessage = warning }
        } catch { lastFailure = .historyOperationFailed; errorMessage = "History reprocessing failed: \(error.localizedDescription)" }
    }
}
