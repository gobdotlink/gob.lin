import Foundation
import os

/// What History sync is doing, for each app to word in its own voice.
public enum HistorySyncStatus: Sendable, Equatable {
    /// The switch is off.
    case off
    /// On, and sending and fetching as it can.
    case syncing
    /// There's no iCloud account to sync with, or iCloud can't say who's signed in right now. Nothing here is removed
    /// and nothing is sent while waiting.
    case waitingForAccount
    /// iCloud refused a dictation for lack of space. Sending waits for the next launch or `syncNow()`.
    case iCloudFull
    /// Some dictations or settings come from a newer gob.lin and are left out until this one is updated.
    case needsUpdate
    /// gob.lin's data was deleted from iCloud. History here stays as it was, and sync has turned itself off.
    case purged
    /// A different iCloud account signed in. Other devices' dictations went with the old account, and sync has turned
    /// itself off, so this device's History never joins someone else's account silently.
    case differentAccount
}

public enum HistorySyncUpdate: Sendable, Equatable {
    case status(HistorySyncStatus)
    /// Dictations arrived or went because of iCloud: reload whatever shows History.
    case historyChanged
}

/// Syncs History with the person's private iCloud database through `CKSyncEngine`.
///
/// Create it with `start(store:retention:)`, which touches CloudKit only when this app is entitled to and the switch is
/// on. Tell it about every local write with `historyChanged()`. The engine sends nothing until a fetch has finished
/// since its last send, so a Delete All made elsewhere is applied here before any of this device's dictations go up.
///
/// iCloud allows one engine for a database, so a `SyncedLibrary` with a switch of its own syncs through this one, in
/// its own zone. The engine runs while either switch is on, and each works without the other: with History's off no
/// dictation is fetched or sent, and `updates` reports `.off`.
public actor HistorySyncEngine {
    public static let containerIdentifier = "iCloud.app.goblin.dictation"
    /// iCloud refuses a record over 1 MB; this leaves room for the record's own fields.
    static let maximumBody = 900_000
    /// The smaller of the per-request limits Apple documents.
    static let maximumItems = 250
    /// Counts and states only: never dictation text, device names or account identifiers.
    static let log = Logger(subsystem: GoblinMetadata.bundleIdentifier + ".history-sync", category: "engine")

    /// Status changes and remote History changes. An `AsyncStream` has one consumer: an app that needs several fans
    /// it out. It ends after `stop()`, or by itself when History sync turns itself off (`purged`, `differentAccount`),
    /// after the History changes that makes, so keep listening until it ends. A library still syncing goes on after
    /// that, so call `stop()` all the same.
    public nonisolated let updates: AsyncStream<HistorySyncUpdate>
    private let continuation: AsyncStream<HistorySyncUpdate>.Continuation
    private let store: HistoryStore
    private let retention: @Sendable () async -> HistoryRetention
    /// What else syncs through this engine, until its sync turns itself off.
    private var library: (any SyncedLibrary)?
    /// History's switch was on when this engine began, and History sync hasn't turned itself off since.
    private var historyOn = true
    /// History sync turned itself off on this engine; `updates` ends once the cleanup that follows has been reported.
    private var historyLeft = false
    private var lastLibraryStatus: HistorySyncStatus?
    private var libraryFetched: Set<String> = []
    private var libraryZoneMissing = false
    /// Which zones this connection's fetches have reported. A fetch from no state reports every zone iCloud has.
    private var zoneFound = false, libraryZoneFound = false
    private var libraryRevisions: [String: Int] = [:]
    private var connect: (@Sendable (Data?) -> any HistorySyncTransport)?
    private(set) var transport: (any HistorySyncTransport)?
    private var saved = Saved()
    private var lastStatus: HistorySyncStatus?
    private var account: Bool? = true
    /// iCloud has said who's signed in on this connection, and it's the person History syncs with. The status is
    /// published again when it does, even if it reads the same: what waits on this hears only statuses.
    private var identified = false { didSet { if identified, !oldValue { lastStatus = nil } } }
    private var full = false
    /// The transport started from no saved state and its first fetch hasn't finished: when it does, whatever iCloud
    /// didn't return was deleted elsewhere.
    private var fullFetch = false
    private var fetched: Set<UUID> = []
    /// Opens when a fetch finishes, closes when a send that sent something finishes.
    private var fetchedSinceSend = false
    private var fetchFailed = false
    private var sending = false
    private var zoneMissing = false
    private var attempted: Set<HistorySyncChange> = []
    private var revisions: [String: Int] = [:]
    private var lastBatchCount = 0
    /// Bytes of bodies per request; halved when iCloud says a request is too big.
    var byteBudget = 1_000_000

    /// What the engine keeps between launches, in History's database.
    struct Saved: Codable {
        var serialization: Data?
        /// The iCloud user record name last signed in, to tell a returning account from a different one.
        var account: String?
        /// The highest record format left out for being newer than this build.
        var newerFormat: Int?
        var purged = false
        var differentAccount = false
        /// Fetched changes were lost (a full fetch quit early, or a page couldn't be applied): start over from no state.
        var refetch = false
        // What the library added is optional, so state saved before it still reads.
        /// Whether History and the library were syncing at the last connection. One that joins later missed what was
        /// fetched meanwhile, so everything is fetched again. Nil for History means it was.
        var historyAttached: Bool?
        var libraryAttached: Bool?
        /// The iCloud user the library last synced with. Each remembers its own, so one that was off through an
        /// account change still notices when it's turned on.
        var libraryAccount: String?
        var libraryNewerFormat: Int?
    }

    init(store: HistoryStore, retention: @escaping @Sendable () async -> HistoryRetention, library: (any SyncedLibrary)? = nil) {
        self.store = store
        self.retention = retention
        self.library = library
        (updates, continuation) = AsyncStream.makeStream()
    }

    /// The status of an engine that isn't running, read from History without CloudKit.
    public static func status(of store: HistoryStore) async -> HistorySyncStatus {
        let saved = (try? await store.engineState()).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
        guard (try? await store.isSyncEnabled()) == true else {
            return saved.purged ? .purged : saved.differentAccount ? .differentAccount : .off
        }
        return (saved.newerFormat ?? 0) > HistorySync.formatVersion ? .needsUpdate : .syncing
    }

    /// Loads the saved state and connects. `connect` makes the transport, resuming from the state it's given; nil means
    /// start over with a full fetch. It runs on this actor without suspending, so the transport is current before its
    /// engine can deliver anything.
    func begin(connect: @escaping @Sendable (Data?) -> any HistorySyncTransport) async throws {
        self.connect = connect
        historyOn = try await store.isSyncEnabled()
        if let data = try await store.engineState() { saved = (try? JSONDecoder().decode(Saved.self, from: data)) ?? Saved() }
        if historyOn {
            // The switch is on, so the person turned sync back on after it turned itself off.
            saved.purged = false
            saved.differentAccount = false
            // This build reads the format it once left out: fetch everything again to pick those records up.
            if let newer = saved.newerFormat, newer <= HistorySync.formatVersion { saved.newerFormat = nil; saved.refetch = true }
        }
        if let library, let newer = saved.libraryNewerFormat, newer <= library.formatVersion { saved.libraryNewerFormat = nil; saved.refetch = true }
        if (historyOn && saved.historyAttached == false) || (library != nil && saved.libraryAttached != true) { saved.refetch = true }
        saved.historyAttached = historyOn
        saved.libraryAttached = library != nil
        if saved.refetch || saved.serialization == nil { saved.serialization = nil; saved.refetch = true }
        try await persist()
        try await reconnect(from: saved.serialization)
    }

    private func reconnect(from serialization: Data?) async throws {
        guard let connect else { return }
        await transport?.stop()
        fetchedSinceSend = false
        sending = false
        attempted = []
        fullFetch = serialization == nil
        fetched = []
        libraryFetched = []
        (zoneFound, libraryZoneFound) = (false, false)
        let transport = connect(serialization)
        self.transport = transport
        identified = false
        Self.log.info("Connected, \(self.fullFetch ? "fetching everything" : "resuming", privacy: .public)")
        // Only a family iCloud has confirmed nothing for makes its zone. One that had records finds its zone in the
        // fetch, or learns it was deleted; a zone made before the fetch looks would hide that.
        if fullFetch, historyOn, try await !store.hasConfirmedRecords() { await transport.queueZone() }
        if fullFetch, let library, try await !library.hasConfirmedRecords() { await transport.queueLibraryZone() }
        _ = try await identify()
        // A different person is signed in, and sync has turned itself off.
        guard self.transport != nil else { return }
        await queuePending()
        publish()
        await transport.fetch()
    }

    /// Call after every local History write: insert, delete, star, edit observation, Keep, Delete All.
    public func historyChanged() async {
        await queuePending(library: false)
    }

    /// Call after a local change to what the library holds.
    public func libraryChanged() async {
        if await libraryNeedsEverything() { return await fetchAll() }
        await queuePending(history: false)
    }

    /// Fetches, then sends. For launch, coming to the foreground, or the person asking; it also retries after iCloud
    /// was full.
    public func syncNow() async {
        full = false
        publish()
        if await libraryNeedsEverything() { return await fetchAll() }
        await queuePending()
        await transport?.fetch()
    }

    /// Not while a fetch of everything is already on its way.
    private func libraryNeedsEverything() async -> Bool {
        guard transport != nil, !fullFetch, let library else { return false }
        return await library.needsEverything()
    }

    /// Fetches everything in iCloud again, from no saved state. Call when this device's Keep was raised: what the
    /// earlier Keep left out comes back.
    public func fetchAll() async {
        guard transport != nil else { return }
        saved.refetch = true
        try? await persist()
        try? await reconnect(from: nil)
        publish()
    }

    /// Stops syncing. The saved state stays, so starting again resumes. Safe at any time: once sync has turned itself
    /// off, `updates` ends only after the cleanup that follows has been reported.
    public func stop() async {
        await shutDown()
        if historyLeft { return }
        continuation.finish()
    }

    private func shutDown() async {
        await transport?.stop()
        transport = nil
        connect = nil
        publish()
    }

    /// Whether iCloud has said who's signed in on this connection, and it's the person History syncs with. `status`
    /// reads as syncing before iCloud has answered, so anything else bound for that person's iCloud asks this. False
    /// while only the library syncs: the account it identified is the library's, and History syncs with no one.
    public var hasIdentifiedAccount: Bool { transport != nil && identified && historyOn }

    var status: HistorySyncStatus {
        if saved.purged { return .purged }
        if saved.differentAccount { return .differentAccount }
        if transport == nil || !historyOn { return .off }
        if account != true { return .waitingForAccount }
        if full { return .iCloudFull }
        if (saved.newerFormat ?? 0) > HistorySync.formatVersion { return .needsUpdate }
        return .syncing
    }

    /// Which of the two is syncing now.
    var attached: (history: Bool, library: Bool) { (historyOn, library != nil) }

    /// What sync is doing for the library while it's attached; it hears `.purged` and `.differentAccount` as it leaves.
    private func libraryStatus(_ library: any SyncedLibrary) -> HistorySyncStatus {
        if transport == nil { return .off }
        if account != true { return .waitingForAccount }
        if full { return .iCloudFull }
        if (saved.libraryNewerFormat ?? 0) > library.formatVersion { return .needsUpdate }
        return .syncing
    }

    private func publish() {
        if let library {
            let status = libraryStatus(library)
            if status != lastLibraryStatus {
                lastLibraryStatus = status
                Self.log.info("Library status: \(String(describing: status), privacy: .public)")
                library.statusChanged(status)
            }
        }
        let status = status
        guard status != lastStatus else { return }
        lastStatus = status
        Self.log.info("Status: \(String(describing: status), privacy: .public)")
        continuation.yield(.status(status))
    }

    // MARK: - Events

    func handle(_ event: HistorySyncEvent) async {
        guard transport != nil else { return }
        do {
            switch event {
            case .state(let serialization):
                saved.serialization = serialization
                try await persist()
            case .account(let change): try await accountChanged(change)
            case .zoneDeleted(let reason): if historyOn { try await zoneDeleted(reason) }
            case .libraryZoneDeleted(let reason): try await libraryZoneDeleted(reason)
            case .zoneFound: zoneFound = true
            case .libraryZoneFound: libraryZoneFound = true
            case .fetched(let changes, let deletions):
                guard historyOn else { break }
                do { try await apply(changes, deletions: deletions) } catch { try await pageLost() }
            case .libraryFetched(let records, let deletions):
                do { try await applyLibrary(records, deletions: deletions) } catch { try await pageLost() }
            case .fetchFailed: fetchFailed = true
            case .fetchFinished(let succeeded): try await fetchFinished(succeeded)
            case .sent(let sent, let deleted, let failed): if historyOn { try await self.sent(sent, deleted: deleted, failed: failed) }
            case .librarySent(let sent, let deleted, let failed): try await librarySent(sent, deleted: deleted, failed: failed)
            case .sendFinished:
                if sending { fetchedSinceSend = false }
                sending = false
                attempted = []
            }
        } catch {
            // ponytail: a store error leaves the change pending in History, and the next fetch or send tries again.
            Self.log.error("History couldn't take a sync event: \(error.localizedDescription)")
        }
        publish()
    }

    /// A page couldn't be applied, and the engine counts it as delivered. Send nothing on this fetch, and start over
    /// from no state.
    private func pageLost() async throws {
        fetchFailed = true
        fullFetch = false
        saved.refetch = true
        try await persist()
    }

    private func applyLibrary(_ records: [SyncedRemoteRecord], deletions: [String]) async throws {
        guard let library else { return }
        libraryFetched.formUnion(records.map(\.name))
        if let newest = records.map(\.formatVersion).max(), newest > library.formatVersion {
            saved.libraryNewerFormat = max(saved.libraryNewerFormat ?? 0, newest)
            try await persist()
        }
        try await library.applyRemote(saves: records.filter { $0.formatVersion <= library.formatVersion }, deletions: deletions)
        Self.log.info("Fetched \(records.count) library records and \(deletions.count) deletions")
        // A merge can leave this device's side to send.
        await queuePending()
    }

    private func apply(_ changes: [HistoryRemote], deletions: [String]) async throws {
        var saves: [HistoryRemoteRecord] = [], settings: HistoryRemoteSettings?
        for change in changes {
            switch change {
            case .dictation(let record): saves.append(record); fetched.insert(record.id)
            case .settings(let remote): settings = remote
            }
        }
        if let newest = changes.map(\.formatVersion).max(), newest > HistorySync.formatVersion {
            saved.newerFormat = max(saved.newerFormat ?? 0, newest)
            try await persist()
        }
        let result = try await store.applyRemote(saves: saves, deletions: deletions.compactMap(UUID.init(uuidString:)),
                                                 settings: settings, retention: await retention())
        Self.log.info("Fetched \(saves.count) dictations and \(deletions.count) deletions: \(result.saved) saved, \(result.deleted) deleted, \(result.skippedNewer) newer, \(result.unreadable) unreadable")
        if result.saved + result.deleted > 0 { continuation.yield(.historyChanged) }
        // A page can drop records from before a Delete All, whose deletions go out. The library isn't asked: a page of
        // dictations changes nothing of its own. A full fetch has many pages, and everything else pending was queued as
        // it began and is again as it ends, before anything is sent, so only the page's own dictations are asked about.
        await queuePending(library: false, among: fullFetch ? Set(saves.map(\.id)) : nil)
    }

    /// A fetch this engine asked for has returned. Unless it succeeded, with every zone and page applied, this device
    /// may not know about a Delete All or a deletion, so nothing is reconciled here and nothing goes up.
    private func fetchFinished(_ succeeded: Bool) async throws {
        let complete = succeeded && !fetchFailed
        fetchFailed = false
        guard complete else { Self.log.error("Fetch didn't finish; sending nothing"); return }
        // Against someone else's iCloud, reconciling would remove this device's dictations, the purge would delete
        // theirs, and sending would hand them this device's. So all of it waits until iCloud says who's signed in.
        guard try await identify() else { Self.log.info("Fetched, waiting for iCloud to say who's signed in"); return }
        if saved.refetch && !fullFetch { try await reconnect(from: nil); return }
        if fullFetch {
            // A zone the fetch didn't find, where iCloud had confirmed records, was deleted while its switch was off
            // or the engine was away; the deletion itself isn't reported to a fetch from no state. Taken as
            // anything else, every confirmed record would read as deleted elsewhere.
            if historyOn, !zoneFound, try await store.hasConfirmedRecords() { try await zoneDeleted(.purged) }
            if let library, !libraryZoneFound, try await library.hasConfirmedRecords() { try await libraryZoneDeleted(.purged) }
            guard transport != nil else { return }
            if historyOn {
                let missing = try await store.deleteMissing(fetched: fetched)
                Self.log.info("Full fetch done; \(missing) deleted elsewhere")
                if missing > 0 { continuation.yield(.historyChanged) }
            }
            try await library?.deleteMissing(fetched: libraryFetched)
            fullFetch = false
            saved.refetch = false
            try await persist()
        }
        fetched = []
        libraryFetched = []
        if historyOn {
            try await store.markJoined()
            try? await purgeIfNeeded()
            // A save found no zone, or its deletion took nothing from here: make it. Only now, as the engine may drop
            // a save of a zone it reports deleted.
            if zoneMissing { zoneMissing = false; await transport?.queueZone() }
        }
        if libraryZoneMissing, library != nil { libraryZoneMissing = false; await transport?.queueLibraryZone() }
        fetchedSinceSend = true
        await queuePending()
        await transport?.send()
    }

    /// A Delete All made here: every dictation iCloud saved at or before it goes, whoever holds it. The zone is listed
    /// from the start of its history with no fields, which needs no index; once a listing finds none left, it's done.
    private func purgeIfNeeded() async throws {
        guard let transport, let through = try await store.pendingChanges().purgeThrough else { return }
        let stale = try await transport.listDictations().filter { $0.value <= through }.keys
        Self.log.info("Delete All: \(stale.count) dictations left in iCloud")
        if stale.isEmpty {
            try await store.markPurged(through: through)
        } else {
            await transport.queue(stale.map(HistorySyncChange.delete))
        }
    }

    private func sent(_ sent: [HistorySyncSent], deleted: [String], failed: [HistorySyncFailure]) async throws {
        Self.log.info("Sent \(sent.count) saves and \(deleted.count) deletions; \(failed.count) failed")
        for failure in failed { Self.log.error("Save failed: \(failure.kind, privacy: .public)") }
        var confirmed: [(id: UUID, serverFields: Data, serverCreated: Date, revision: Int)] = []
        for record in sent {
            let revision = revisions.removeValue(forKey: record.name) ?? -1
            if record.name == HistorySync.settingsName {
                try await store.markSettingsSent(serverFields: record.serverFields, revision: revision)
            } else if let id = UUID(uuidString: record.name) {
                confirmed.append((id, record.serverFields, record.created, revision))
            }
        }
        if !confirmed.isEmpty { try await store.markSent(confirmed) }
        if !sent.isEmpty { full = false }
        try await store.markDeleted(ids: deleted.compactMap(UUID.init(uuidString:)))
        // A change made while its record was on its way is still pending here, but the engine has just let go of the
        // record, so it goes back in the queue.
        let names = Set(sent.map(\.name))
        if !names.isEmpty {
            let pending = try await store.pendingChanges(among: Set(confirmed.map(\.id)))
            var again = pending.saves.map { HistorySyncChange.save($0.uuidString) }
            if pending.settings, names.contains(HistorySync.settingsName) { again.append(.save(HistorySync.settingsName)) }
            if !again.isEmpty { await transport?.queue(again) }
        }
        // Failures this device can resolve go out again with the engine's next send. Others wait for a later fetch,
        // `syncNow()` or the next launch, so a send that keeps failing never becomes a loop.
        var resolved = false, halved = false
        for failure in failed {
            switch failure {
            case .conflict(.dictation(let server)):
                try await store.applyRemote(saves: [server], retention: await retention())
                continuation.yield(.historyChanged)
                resolved = true
            case .conflict(.settings(let server)):
                try await store.applyRemote(settings: server)
                resolved = true
            case .missingZone:
                zoneMissing = true
            case .gone(let name):
                // Deleted on another device while this one changed it: the deletion wins.
                if let id = UUID(uuidString: name), try await store.applyRemote(deletions: [id]).deleted > 0 {
                    continuation.yield(.historyChanged)
                }
            case .zoneDeletedByPerson:
                try await zoneDeleted(.purged)
                return
            case .full:
                full = true
            case .tooBig(let name):
                if lastBatchCount > 1 {
                    // Once for the request, however many of its records it names.
                    if !halved { byteBudget = max(byteBudget / 2, 1); halved = true; Self.log.info("Request too big; now \(self.byteBudget) bytes") }
                    resolved = true
                } else if let id = UUID(uuidString: name) {
                    try await store.markLocalOnly(id: id)
                    await transport?.unqueue([.save(name)])
                }
            case .libraryConflict, .other: break
            }
        }
        if resolved { await queuePending() }
    }

    /// `sent` for the library's records: the same rules, kept by the library.
    private func librarySent(_ sent: [HistorySyncSent], deleted: [String], failed: [HistorySyncFailure]) async throws {
        guard let library else { return }
        Self.log.info("Sent \(sent.count) library saves and \(deleted.count) deletions; \(failed.count) failed")
        for failure in failed { Self.log.error("Library save failed: \(failure.kind, privacy: .public)") }
        if !sent.isEmpty {
            let confirmed = sent.map { ($0.name, $0.serverFields, libraryRevisions.removeValue(forKey: $0.name) ?? -1) }
            try await library.markSent(confirmed)
            full = false
        }
        try await library.markDeleted(named: deleted)
        let names = Set(sent.map(\.name))
        if !names.isEmpty {
            let again = try await library.pendingChanges().saves.filter(names.contains).map(HistorySyncChange.librarySave)
            if !again.isEmpty { await transport?.queue(again) }
        }
        var resolved = false, halved = false
        for failure in failed {
            switch failure {
            case .libraryConflict(let server):
                try await applyLibrary([server], deletions: [])
                resolved = true
            case .missingZone:
                libraryZoneMissing = true
            case .gone(let name):
                // Deleted on another device while this one changed it: the deletion wins.
                try await library.applyRemote(saves: [], deletions: [name])
            case .zoneDeletedByPerson:
                try await libraryZoneDeleted(.purged)
                return
            case .full:
                full = true
            case .tooBig(let name):
                if lastBatchCount > 1 {
                    if !halved { byteBudget = max(byteBudget / 2, 1); halved = true; Self.log.info("Request too big; now \(self.byteBudget) bytes") }
                    resolved = true
                } else {
                    try await library.markLocalOnly(named: name)
                    await transport?.unqueue([.librarySave(name)])
                }
            case .conflict, .other: break
            }
        }
        if resolved { await queuePending() }
    }

    private func accountChanged(_ change: HistorySyncAccount) async throws {
        let user: String, switched: Bool
        switch change {
        case .signedOut:
            Self.log.info("iCloud signed out")
            account = false
            identified = false
            if historyOn, try await store.removeOtherDevices() > 0 { continuation.yield(.historyChanged) }
            try await library?.signedOut()
            return
        case .signedIn(let name): (user, switched) = (name, false)
        case .switched(let name): (user, switched) = (name, true)
        }
        guard try await settleAccount(user, strangers: switched) else { return }
        Self.log.info("iCloud signed in, the same account")
        // The engine dropped its pending changes when the account changed. Unless this transport is already on its
        // first full fetch, start a fresh one, so deletions made while signed out are applied here too.
        if fullFetch { await queuePending() } else { saved.refetch = true; try await persist(); try await reconnect(from: nil) }
        // The engine has said who's signed in, so this connection needn't ask.
        account = true
        identified = true
    }

    /// `user` is signed in. History, and the library, each turn themselves off if they last synced with someone else,
    /// so this device's data never joins another account silently; the first person each syncs with is remembered.
    /// With `strangers`, one that hasn't learned who it syncs with counts as someone else's too. Returns whether
    /// anything still syncs.
    private func settleAccount(_ user: String, strangers: Bool) async throws -> Bool {
        func differs(_ known: String?) -> Bool { known.map { $0 != user } ?? strangers }
        let historyLeaves = historyOn && differs(saved.account)
        let libraryLeaves = library != nil && differs(saved.libraryAccount)
        if historyLeaves || libraryLeaves { Self.log.info("A different iCloud account; turning sync off") }
        // Stop first, so nothing more goes to the new account even if the cleanup below fails.
        let leaving = libraryLeaves ? await libraryTurnsItselfOff(account: user) : nil
        if historyLeaves {
            await historyTurnsItselfOff(account: user, differentAccount: true)
            defer { continuation.finish() }
            try await store.setSyncEnabled(false)
            try await store.forgetServerState(keepingOthers: false)
            continuation.yield(.historyChanged)
        }
        if let leaving {
            try await leaving.forgetServerState(keepingOthers: false)
            try await leaving.turnedOff(.differentAccount)
        }
        if historyOn { saved.account = user }
        if library != nil { saved.libraryAccount = user }
        try await persist()
        return historyOn || library != nil
    }

    /// History sync turns itself off, for the reason given. With no library syncing the engine stops; with one, it goes
    /// on for the library alone.
    private func historyTurnsItselfOff(account: String?, purged: Bool = false, differentAccount: Bool = false) async {
        let before = saved
        saved = Saved(account: account, purged: purged, differentAccount: differentAccount, historyAttached: false,
                      libraryAttached: before.libraryAttached, libraryAccount: before.libraryAccount,
                      libraryNewerFormat: before.libraryNewerFormat)
        historyOn = false
        historyLeft = true
        guard library != nil else { return await shutDown() }
        saved.serialization = before.serialization
        saved.refetch = before.refetch
        publish()
    }

    /// The library's sync turns itself off. The engine goes on for History, or stops when History isn't syncing.
    /// Returns the library, for the cleanup that follows.
    private func libraryTurnsItselfOff(account: String?) async -> (any SyncedLibrary)? {
        guard let leaving = library else { return nil }
        library = nil
        lastLibraryStatus = nil
        saved.libraryAttached = false
        saved.libraryAccount = account
        saved.libraryNewerFormat = nil
        if !historyOn {
            await shutDown()
            continuation.finish()
        }
        return leaving
    }

    /// Asks iCloud who's signed in, without waiting for the engine to say, until this connection knows. The first
    /// person is remembered; a different one turns sync off before anything moves. False while iCloud can't say.
    private func identify() async throws -> Bool {
        guard !identified else { return true }
        guard let transport else { return false }
        let current = await transport.account()
        account = current.map { $0 != .signedOut }
        guard case .signedIn(let user)? = current else { return false }
        guard try await settleAccount(user, strangers: false) else { return false }
        identified = true
        return true
    }

    enum ZoneOutcome: Equatable { case keepAndTurnOff, uploadAgain }

    /// What this device does when iCloud's copy of History is deleted, decided in one place.
    static func outcome(of deletion: HistorySyncZoneDeletion) -> ZoneOutcome {
        switch deletion {
        // The person deleted gob.lin's data in Settings, or a gob.lin deleted the zone. History is local-first, so
        // it stays here; sync turns off rather than upload it again.
        case .purged, .deleted: .keepAndTurnOff
        // Keys were reset during account recovery, and the dictations are still theirs.
        case .encryptedDataReset: .uploadAgain
        }
    }

    private func zoneDeleted(_ deletion: HistorySyncZoneDeletion) async throws {
        Self.log.info("iCloud's History zone was deleted: \(String(describing: deletion), privacy: .public)")
        switch Self.outcome(of: deletion) {
        case .keepAndTurnOff:
            // With nothing confirmed, it took nothing from here. iCloud reports a zone's deletion to every fetch from no
            // state while the zone is gone, so a device new to an account that once had it makes it again. A key reset
            // below still starts over, so what was queued before it, such as an offline Delete All, never goes up.
            guard try await store.hasConfirmedRecords() else { zoneMissing = true; return }
            // Stop first, so nothing more goes up even if the cleanup below fails.
            await historyTurnsItselfOff(account: saved.account, purged: true)
            defer { continuation.finish() }
            try await store.setSyncEnabled(false)
            try await store.forgetServerState(keepingOthers: true)
            try await persist()
        case .uploadAgain:
            // Start over from no engine state, so only what History says is pending goes up, not what was queued.
            try await store.forgetServerState(keepingOthers: true)
            saved.serialization = nil
            saved.refetch = true
            try await persist()
            try await reconnect(from: nil)
        }
    }

    /// The same for the library's zone: what it holds stays here either way.
    private func libraryZoneDeleted(_ deletion: HistorySyncZoneDeletion) async throws {
        guard let library else { return }
        Self.log.info("iCloud's library zone was deleted: \(String(describing: deletion), privacy: .public)")
        switch Self.outcome(of: deletion) {
        case .keepAndTurnOff:
            guard try await library.hasConfirmedRecords() else { libraryZoneMissing = true; return }
            guard let leaving = await libraryTurnsItselfOff(account: saved.libraryAccount) else { return }
            try await leaving.forgetServerState(keepingOthers: true)
            try await leaving.turnedOff(.purged)
            try await persist()
        case .uploadAgain:
            try await library.forgetServerState(keepingOthers: true)
            saved.serialization = nil
            saved.refetch = true
            try await persist()
            try await reconnect(from: nil)
        }
    }

    // MARK: - Sending

    /// The next records to send from the engine's pending list, or nil to send nothing now.
    func nextBatch(_ pending: [HistorySyncChange]) async -> HistorySyncBatch? {
        guard let transport, !full else { return nil }
        guard fetchedSinceSend else {
            // One fetch for each send the engine attempts, so the engine's own backoff still paces one that keeps failing.
            await transport.fetch()
            return nil
        }
        var batch = HistorySyncBatch(), bytes = 0
        var libraryDeletions: Set<String>?
        var settled: [HistorySyncChange] = []
        scan: for change in pending where !attempted.contains(change) {
            if batch.count == Self.maximumItems { break }
            // One family to a request, so its answer is one family's too. The other's go in the next.
            if batch.count > 0, change.isLibrary != batch.isLibrary { continue }
            // A change queued before its switch was turned off isn't sent.
            guard change.isLibrary ? library != nil : historyOn else { await transport.unqueue([change]); continue }
            switch change {
            case .librarySave(let name):
                guard let library, let record = try? await library.outgoingRecord(named: name) else { await transport.unqueue([change]); continue }
                if record.alreadySynced { settled.append(change); continue }
                if record.body.count > Self.maximumBody {
                    try? await library.markLocalOnly(named: name)
                    await transport.unqueue([change])
                    continue
                }
                if batch.count > 0, bytes + record.body.count > byteBudget { break scan }
                bytes += record.body.count
                batch.librarySaves.append((name, record))
                libraryRevisions[name] = record.revision
            case .libraryDelete(let name):
                // Only while the library still means it: one it let go of since, such as People's after Remember
                // voices went off, would delete a record whose other half isn't on its way.
                if libraryDeletions == nil { libraryDeletions = Set((try? await library?.pendingChanges().deletions) ?? []) }
                guard libraryDeletions?.contains(name) == true else { await transport.unqueue([change]); continue }
                batch.libraryDeletions.append(name)
            case .save(let name):
                let record: HistoryOutgoingRecord
                do {
                    guard let current = try await outgoing(name) else { settled.append(change); continue }
                    record = current
                } catch { await transport.unqueue([change]); continue }
                if record.body.count > Self.maximumBody, let id = UUID(uuidString: name) {
                    try? await store.markLocalOnly(id: id)
                    await transport.unqueue([change])
                    continue
                }
                if batch.count > 0, bytes + record.body.count > byteBudget { break scan }
                bytes += record.body.count
                batch.saves.append((name, record))
                revisions[name] = record.revision
            case .delete(let name):
                batch.deletions.append(name)
            }
            attempted.insert(change)
        }
        if !settled.isEmpty {
            // A fetch may have settled an already queued save. Check again after removing it:
            // a concurrent edit could have tried to queue the same name while it was still there.
            await transport.unqueue(settled)
            await queuePending(history: settled.contains { !$0.isLibrary }, library: settled.contains(where: \.isLibrary))
        }
        lastBatchCount = batch.count
        guard batch.count > 0 else { return nil }
        sending = true
        return batch
    }

    private func outgoing(_ name: String) async throws -> HistoryOutgoingRecord? {
        if name == HistorySync.settingsName { return try await store.outgoingSettings() }
        guard let id = UUID(uuidString: name) else { return nil }
        return try await store.outgoingRecord(id: id, pendingOnly: true)
    }

    /// With `ids`, only what those dictations leave to send, besides the settings.
    private func queuePending(history asksHistory: Bool = true, library asksLibrary: Bool = true, among ids: Set<UUID>? = nil) async {
        guard let transport else { return }
        var changes: [HistorySyncChange] = []
        if asksHistory, historyOn {
            let found = if let ids { try? await store.pendingChanges(among: ids) } else { try? await store.pendingChanges() }
            guard let pending = found else { return }
            changes = pending.saves.map { HistorySyncChange.save($0.uuidString) } + pending.deletions.map { .delete($0.uuidString) }
            if pending.settings { changes.append(.save(HistorySync.settingsName)) }
        }
        if asksLibrary, let library, let pending = try? await library.pendingChanges() {
            changes += pending.saves.map(HistorySyncChange.librarySave) + pending.deletions.map(HistorySyncChange.libraryDelete)
        }
        if !changes.isEmpty { await transport.queue(changes) }
    }

    private func persist() async throws {
        try await store.setEngineState(JSONEncoder().encode(saved))
    }
}

/// One change waiting to go to iCloud, by record name: an entry's UUID, or `HistorySync.settingsName`, in History's
/// zone; whatever the library names its records, in the library's.
enum HistorySyncChange: Hashable, Sendable {
    case save(String), delete(String), librarySave(String), libraryDelete(String)

    var isLibrary: Bool {
        switch self {
        case .save, .delete: false
        case .librarySave, .libraryDelete: true
        }
    }
}

enum HistorySyncAccount: Sendable, Equatable { case signedIn(String), signedOut, switched(String) }

enum HistorySyncZoneDeletion: Sendable { case deleted, purged, encryptedDataReset }

/// A record fetched from iCloud, or returned by it in a conflict.
enum HistoryRemote: Sendable, Equatable {
    case dictation(HistoryRemoteRecord), settings(HistoryRemoteSettings)

    var formatVersion: Int {
        switch self {
        case .dictation(let record): record.formatVersion
        case .settings(let settings): settings.formatVersion
        }
    }
}

struct HistorySyncSent: Sendable, Equatable {
    var name: String
    var serverFields: Data
    var created: Date
}

enum HistorySyncFailure: Sendable, Equatable {
    /// iCloud has a newer copy than the one this save was based on.
    case conflict(HistoryRemote)
    case libraryConflict(SyncedRemoteRecord)
    case missingZone(String)
    /// iCloud no longer has the record this save changes.
    case gone(String)
    /// The person deleted gob.lin's data in Settings.
    case zoneDeletedByPerson
    case full(String)
    case tooBig(String)
    case other(String)

    /// What went wrong, for a log line, without the record.
    var kind: String {
        switch self {
        case .conflict, .libraryConflict: "conflict"
        case .missingZone: "no zone"
        case .gone: "record gone"
        case .zoneDeletedByPerson: "zone deleted by the person"
        case .full: "iCloud full"
        case .tooBig: "too big"
        case .other: "other"
        }
    }
}

/// What `CKSyncEngine` reports, as plain values.
enum HistorySyncEvent: Sendable {
    case state(Data)
    case account(HistorySyncAccount)
    case zoneDeleted(HistorySyncZoneDeletion)
    case libraryZoneDeleted(HistorySyncZoneDeletion)
    /// A fetch reported the zone, as one from no state does for every zone that exists.
    case zoneFound, libraryZoneFound
    case fetched([HistoryRemote], deletions: [String])
    case libraryFetched([SyncedRemoteRecord], deletions: [String])
    case fetchFailed
    /// A fetch this engine asked for returned. The engine's own end-of-fetch event carries no error, so only this says
    /// whether it succeeded.
    case fetchFinished(succeeded: Bool)
    case sent([HistorySyncSent], deleted: [String], failed: [HistorySyncFailure])
    case librarySent([HistorySyncSent], deleted: [String], failed: [HistorySyncFailure])
    case sendFinished
}

/// One request's worth: History's records, or the library's, never both.
struct HistorySyncBatch: Sendable {
    var saves: [(name: String, record: HistoryOutgoingRecord)] = []
    var deletions: [String] = []
    var librarySaves: [(name: String, record: SyncedOutgoingRecord)] = []
    var libraryDeletions: [String] = []
    var count: Int { saves.count + deletions.count + librarySaves.count + libraryDeletions.count }
    var isLibrary: Bool { !librarySaves.isEmpty || !libraryDeletions.isEmpty }
}

/// What the engine asks of CloudKit. `HistoryCloudKit` is the real one; the tests use a fake.
protocol HistorySyncTransport: Sendable {
    /// Adds changes the engine doesn't already have pending. The real engine schedules a send.
    func queue(_ changes: [HistorySyncChange]) async
    func unqueue(_ changes: [HistorySyncChange]) async
    func queueZone() async
    /// The same for the library's zone.
    func queueLibraryZone() async
    /// Starts a fetch. Its changes arrive as events, then `.fetchFinished` once the fetch has returned.
    func fetch() async
    /// Starts a send; batches come from `nextBatch`, results arrive as events, ending with `.sendFinished`.
    func send() async
    /// Every dictation record in the zone, by name, with when iCloud first saved it.
    func listDictations() async throws -> [String: Date]
    /// Who's signed in: their user record name, `.signedOut` with no account, nil when iCloud can't say right now.
    func account() async -> HistorySyncAccount?
    func stop() async
}
