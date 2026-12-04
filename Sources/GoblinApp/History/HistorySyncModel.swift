import AppKit
import GoblinCore
import os

/// History sync on the Mac: the Settings switch, its status, and the engine while the switch is on.
///
/// iCloud allows one engine, so Sync Meetings runs through this one too: the engine is up while either switch is on,
/// and `MeetingsSyncModel` says which library goes with it.
@MainActor
final class HistorySyncModel: ObservableObject {
    /// Whether this build may sync History. Without it the switch doesn't show, and Diagnostics says why.
    private(set) var isAvailable: Bool
    @Published private(set) var isOn = false { didSet { updateSyncing() } }
    @Published private(set) var status: HistorySyncStatus = .off
    /// The switch is on, the running connection says it's syncing, and iCloud has told it the same account as before
    /// is signed in. The status alone won't do: at launch it's what was saved, and the connection reads as syncing
    /// before iCloud has answered. Nor will the switch, which goes off before the connection has closed. What rides
    /// on History sync, the Hoard's copy, waits for this.
    @Published private(set) var isSyncing = false
    /// The running connection had identified the account when it last gave a status.
    private var identified = false
    var onStatus: ((DiagnosticHistorySync) -> Void)?
    private let history: HistoryModel
    private var engine: HistorySyncEngine?
    /// What else syncs through the engine, when its own switch is on.
    var library: (@MainActor () -> (any SyncedLibrary)?)?
    /// Starts, stops and switch changes, one after another, so the engine always matches the switches as they are.
    private var work: Task<Void, Never>?
    /// Keep was raised while no engine was running: fetch everything once one is.
    private var keepRaisedMeanwhile = false
    private static let log = Logger(subsystem: GoblinMetadata.bundleIdentifier + ".history-sync", category: "app")

    init(history: HistoryModel, enabled: Bool) {
        self.history = history
        isAvailable = enabled && HistorySyncEngine.isAvailable()
    }

    /// At launch: reads the switch, and syncs if it's on, or Sync Meetings is.
    func start() async {
        guard isAvailable else { onStatus?(.unsigned); return }
        guard let store = history.store else { onStatus?(.historyUnopened); return }
        isOn = (try? await store.isSyncEnabled()) == true
        show(await HistorySyncEngine.status(of: store))
        await serially { await self.connect(store) }
    }

    func setOn(_ on: Bool) async {
        guard isAvailable, let store = history.store, on != isOn else { return }
        isOn = on
        await serially {
            // Stopped before the switch turns, so nothing more goes up once it's off; then started as the switches stand.
            await self.disconnect()
            do { try await store.setSyncEnabled(on) } catch { self.isOn = !on }
            if !self.isOn { self.show(.off) }
            await self.connect(store)
        }
    }

    /// Sync Meetings' switch turned: the engine starts again with or without its library, or stops when neither is on.
    func restart() async {
        guard isAvailable, let store = history.store else { return }
        await serially {
            await self.disconnect()
            await self.connect(store)
        }
    }

    /// After every History write on this Mac.
    func historyChanged() {
        guard let engine else { return }
        Task { await engine.historyChanged() }
    }

    /// After a meeting or People changed on this Mac.
    func libraryChanged() {
        guard let engine else { return }
        Task { await engine.libraryChanged() }
    }

    /// Coming to the front, or Try Again. With a switch on and no engine, starting failed: it tries again.
    func syncNow() {
        guard let engine else {
            if let store = history.store { Task { await serially { await self.connect(store) } } }
            return
        }
        Task { await engine.syncNow() }
    }

    /// Keep was raised: what the old Keep left out comes back from iCloud.
    // ponytail: remembered until quit only, so a raise made while sync is off is lost if gob.lin quits before the
    // switch goes on. Save it with the engine's state if that matters.
    func keepRaised() {
        guard let engine else { keepRaisedMeanwhile = true; return }
        Task { await engine.fetchAll() }
    }

    /// At quit.
    func stop() async {
        await serially { await self.disconnect() }
    }

    private func serially(_ body: @escaping @MainActor () async -> Void) async {
        let previous = work
        let next = Task {
            await previous?.value
            await body()
        }
        work = next
        await next.value
    }

    private func disconnect() async {
        let engine = engine
        self.engine = nil
        identified = false
        updateSyncing()
        await engine?.stop()
    }

    private func connect(_ store: HistoryStore) async {
        guard isAvailable, engine == nil else { return }
        let library = library?()
        guard isOn || library != nil else { return }
        let started = await HistorySyncEngine.start(store: store, retention: { [history] in await history.retention }, library: library)
        guard let started else { return Self.log.error("History sync couldn't start") }
        engine = started
        if keepRaisedMeanwhile {
            keepRaisedMeanwhile = false
            Task { await started.fetchAll() }
        }
        Task { [weak self] in
            for await update in started.updates {
                switch update {
                case .status(let status):
                    let identified = await started.hasIdentifiedAccount
                    self?.show(status, identified: identified)
                case .historyChanged: await self?.history.remoteChanged()
                }
            }
            // Stopped, or History sync turned itself off and has finished cleaning up. The engine stays until the next
            // switch change or quit: it may still be syncing meetings.
        }
    }

    /// For screenshots: shows `status` as a running sync would, without CloudKit.
    func preview(_ status: HistorySyncStatus) {
        isAvailable = true
        isOn = ![.off, .purged, .differentAccount].contains(status)
        self.status = status
    }

    private func show(_ status: HistorySyncStatus, identified: Bool = false) {
        self.status = status
        self.identified = identified
        // Sync turned itself off; the status row says why.
        if status == .purged || status == .differentAccount { isOn = false }
        updateSyncing()
        onStatus?(.status(status))
    }

    private func updateSyncing() {
        let syncing = isOn && identified && [.syncing, .iCloudFull, .needsUpdate].contains(status)
        if syncing != isSyncing { isSyncing = syncing }
    }
}
