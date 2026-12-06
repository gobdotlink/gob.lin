#if canImport(CloudKit)
import CloudKit
#if os(macOS)
import Security
#endif

extension HistorySyncEngine {
    /// Starts History sync, or returns nil without creating anything CloudKit when the switch is off or this app isn't
    /// entitled to gob.lin's iCloud container. Call `stop()` before letting it go.
    ///
    /// `library` is what else syncs through this engine, given only while its own switch is on. With it the engine
    /// starts whether or not History's switch is on.
    public static func start(store: HistoryStore, retention: @escaping @Sendable () async -> HistoryRetention,
                             library: (any SyncedLibrary)? = nil) async -> HistorySyncEngine? {
        let historyOn = (try? await store.isSyncEnabled()) == true
        guard historyOn || library != nil, isAvailable() else { return nil }
        let engine = HistorySyncEngine(store: store, retention: retention, library: library)
        do {
            try await engine.begin { HistoryCloudKit(serialization: $0, owner: engine) }
        } catch {
            return nil
        }
        return engine
    }

    /// Whether this process may use gob.lin's iCloud container. Creating the container without the entitlement isn't
    /// safe, so local and unsigned builds, the CLI and the tests never get that far.
    public static func isAvailable() -> Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil)
        else { return false }
        return (value as? [String])?.contains(containerIdentifier) == true
        #else
        // iOS has no way to read a process's own entitlements. The iPhone app always carries them; its keyboard
        // extension must never call `start`.
        return true
        #endif
    }

    func isCurrent(_ engine: CKSyncEngine) -> Bool { (transport as? HistoryCloudKit)?.engine === engine }

    /// Every zone but the one whose switch is off, so none of its records are fetched.
    func fetchOptions() -> CKSyncEngine.FetchChangesOptions {
        let (history, library) = attached
        if history && library { return .init() }
        return .init(scope: .allExcluding([history ? HistorySync.libraryZoneID : HistorySync.zoneID]))
    }
}

extension HistorySync {
    static var zoneID: CKRecordZone.ID { CKRecordZone.ID(zoneName: "History") }
    /// Where a `SyncedLibrary`'s records live. Builds from before it existed fetch every zone and take a record for
    /// History's by its type alone, so nothing in this zone may ever be a `Dictation` or a `Settings`.
    static var libraryZoneID: CKRecordZone.ID { CKRecordZone.ID(zoneName: "Meetings") }
    static let dictationType = "Dictation"
    static let settingsType = "Settings"

    /// The library's record to save, as `record(named:_:)` makes History's.
    static func libraryRecord(named name: String, _ outgoing: SyncedOutgoingRecord) -> CKRecord {
        let record = outgoing.serverFields.flatMap(Self.record(systemFields:))
            ?? CKRecord(recordType: outgoing.type, recordID: CKRecord.ID(recordName: name, zoneID: libraryZoneID))
        record["body"] = outgoing.body
        record["format"] = outgoing.formatVersion
        return record
    }

    static func libraryRemote(_ record: CKRecord) -> SyncedRemoteRecord {
        SyncedRemoteRecord(name: record.recordID.recordName, type: record.recordType, body: record["body"] as? Data ?? Data(),
                           formatVersion: record["format"] as? Int ?? 1, serverFields: systemFields(record))
    }

    /// The record to save: iCloud's last copy of it with the body written over it, or a new one.
    static func record(named name: String, _ outgoing: HistoryOutgoingRecord) -> CKRecord {
        let record = outgoing.serverFields.flatMap(Self.record(systemFields:))
            ?? CKRecord(recordType: name == settingsName ? settingsType : dictationType,
                        recordID: CKRecord.ID(recordName: name, zoneID: zoneID))
        record["body"] = outgoing.body
        record["format"] = formatVersion
        return record
    }

    static func record(systemFields: Data) -> CKRecord? {
        guard let coder = try? NSKeyedUnarchiver(forReadingFrom: systemFields) else { return nil }
        coder.requiresSecureCoding = true
        defer { coder.finishDecoding() }
        return CKRecord(coder: coder)
    }

    static func systemFields(_ record: CKRecord) -> Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }

    /// A fetched record as History takes it, or nil for one that isn't History's. `created` stands in for the date
    /// iCloud sets, which a record made offline doesn't have.
    static func remote(_ record: CKRecord, created: Date? = nil) -> HistoryRemote? {
        let body = record["body"] as? Data ?? Data()
        let format = record["format"] as? Int ?? formatVersion
        switch record.recordType {
        case settingsType where record.recordID.recordName == settingsName:
            return .settings(HistoryRemoteSettings(body: body, formatVersion: format, serverFields: systemFields(record)))
        case dictationType:
            guard let id = UUID(uuidString: record.recordID.recordName) else { return nil }
            return .dictation(HistoryRemoteRecord(id: id, body: body, formatVersion: format, serverFields: systemFields(record),
                                                  serverCreated: created ?? record.creationDate ?? Date()))
        default:
            return nil
        }
    }

    /// What a failed save means for History. The engine retries network, account and rate-limit errors itself.
    static func failure(_ record: CKRecord, _ error: CKError) -> HistorySyncFailure {
        let name = record.recordID.recordName
        switch error.code {
        case .serverRecordChanged where record.recordID.zoneID == libraryZoneID:
            return error.serverRecord.map { .libraryConflict(libraryRemote($0)) } ?? .other(name)
        case .serverRecordChanged: return error.serverRecord.flatMap { remote($0) }.map(HistorySyncFailure.conflict) ?? .other(name)
        case .zoneNotFound: return .missingZone(name)
        case .unknownItem: return .gone(name)
        case .userDeletedZone: return .zoneDeletedByPerson
        case .quotaExceeded: return .full(name)
        case .limitExceeded: return .tooBig(name)
        default:
            HistorySyncEngine.log.error("Save failed with CloudKit error \(error.code.rawValue, privacy: .public)")
            return .other(name)
        }
    }
}

/// `CKSyncEngine` and the private database, for `HistorySyncEngine`.
struct HistoryCloudKit: HistorySyncTransport {
    let engine: CKSyncEngine
    private let container: CKContainer
    /// The engine holds its delegate weakly.
    private let delegate: Delegate

    init(serialization: Data?, owner: HistorySyncEngine) {
        container = CKContainer(identifier: HistorySyncEngine.containerIdentifier)
        delegate = Delegate(owner: owner)
        let state = serialization.flatMap { try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        engine = CKSyncEngine(CKSyncEngine.Configuration(database: container.privateCloudDatabase, stateSerialization: state, delegate: delegate))
    }

    func queue(_ changes: [HistorySyncChange]) async {
        let pending = Set(engine.state.pendingRecordZoneChanges)
        let new = changes.map(Self.pending).filter { !pending.contains($0) }
        if !new.isEmpty { engine.state.add(pendingRecordZoneChanges: new) }
    }

    func unqueue(_ changes: [HistorySyncChange]) async {
        engine.state.remove(pendingRecordZoneChanges: changes.map(Self.pending))
    }

    func queueZone() async {
        engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: HistorySync.zoneID))])
    }

    func queueLibraryZone() async {
        engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: HistorySync.libraryZoneID))])
    }

    // Started, not awaited: the engine delivers their events to the delegate, which may be waiting on this call. Only
    // this call's return says whether the fetch succeeded, after the engine has delivered all of its events.
    // Detached, because these are often asked for from inside a delegate callback: a task started there inherits the
    // engine's mark that it's in one, and the engine stops the app when it's called back with that mark.
    func fetch() async {
        Task.detached { [engine, delegate] in
            var succeeded = true
            do { try await engine.fetchChanges(await delegate.owner.fetchOptions()) } catch {
                succeeded = false
                HistorySyncEngine.log.error("Fetch failed with CloudKit error \((error as? CKError)?.code.rawValue ?? -1, privacy: .public)")
            }
            await delegate.fetchFinished(succeeded: succeeded, engine: engine)
        }
    }

    func send() async { Task.detached { [engine] in try? await engine.sendChanges() } }

    func stop() async { Task.detached { [engine] in await engine.cancelOperations() } }

    func account() async -> HistorySyncAccount? {
        let status = try? await container.accountStatus()
        HistorySyncEngine.log.info("iCloud account status \(status?.rawValue ?? -1, privacy: .public)")
        return switch status {
        case .available: (try? await container.userRecordID()).map { .signedIn($0.recordName) }
        case .noAccount: .signedOut
        default: nil
        }
    }

    func listDictations() async throws -> [String: Date] {
        var result: [String: Date] = [:], token: CKServerChangeToken?, more = true
        do {
            while more {
                let page = try await container.privateCloudDatabase.recordZoneChanges(inZoneWith: HistorySync.zoneID, since: token, desiredKeys: [])
                // A record that didn't come back fails the listing, so the purge waits for one that's complete.
                for (id, change) in page.modificationResultsByID {
                    let record = try change.get().record
                    guard record.recordType == HistorySync.dictationType, let created = record.creationDate else { continue }
                    result[id.recordName] = created
                }
                token = page.changeToken
                more = page.moreComing
            }
        } catch let error as CKError where error.code == .zoneNotFound {
            return [:]
        }
        return result
    }

    private static func pending(_ change: HistorySyncChange) -> CKSyncEngine.PendingRecordZoneChange {
        switch change {
        case .save(let name): .saveRecord(CKRecord.ID(recordName: name, zoneID: HistorySync.zoneID))
        case .delete(let name): .deleteRecord(CKRecord.ID(recordName: name, zoneID: HistorySync.zoneID))
        case .librarySave(let name): .saveRecord(CKRecord.ID(recordName: name, zoneID: HistorySync.libraryZoneID))
        case .libraryDelete(let name): .deleteRecord(CKRecord.ID(recordName: name, zoneID: HistorySync.libraryZoneID))
        }
    }

    /// The other way: nil for a change in a zone that's neither History's nor the library's.
    private static func change(_ pending: CKSyncEngine.PendingRecordZoneChange) -> HistorySyncChange? {
        switch pending {
        case .saveRecord(let id) where id.zoneID == HistorySync.libraryZoneID: .librarySave(id.recordName)
        case .deleteRecord(let id) where id.zoneID == HistorySync.libraryZoneID: .libraryDelete(id.recordName)
        case .saveRecord(let id) where id.zoneID == HistorySync.zoneID: .save(id.recordName)
        case .deleteRecord(let id) where id.zoneID == HistorySync.zoneID: .delete(id.recordName)
        default: nil
        }
    }

    /// Turns the engine's events into `HistorySyncEvent`s, ignoring an engine that has been replaced.
    final class Delegate: CKSyncEngineDelegate {
        let owner: HistorySyncEngine

        init(owner: HistorySyncEngine) { self.owner = owner }

        func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
            guard await owner.isCurrent(syncEngine) else { return }
            switch event {
            case .stateUpdate(let update):
                if let data = try? JSONEncoder().encode(update.stateSerialization) { await owner.handle(.state(data)) }
            case .accountChange(let change):
                switch change.changeType {
                case .signIn(let user): await owner.handle(.account(.signedIn(user.recordName)))
                case .signOut: await owner.handle(.account(.signedOut))
                case .switchAccounts(_, let user): await owner.handle(.account(.switched(user.recordName)))
                @unknown default: break
                }
            case .fetchedDatabaseChanges(let changes):
                let zones = changes.modifications.map(\.zoneID)
                if zones.contains(HistorySync.zoneID) { await owner.handle(.zoneFound) }
                if zones.contains(HistorySync.libraryZoneID) { await owner.handle(.libraryZoneFound) }
                for deletion in changes.deletions where [HistorySync.zoneID, HistorySync.libraryZoneID].contains(deletion.zoneID) {
                    let reason: HistorySyncZoneDeletion = switch deletion.reason {
                    case .purged: .purged
                    case .encryptedDataReset: .encryptedDataReset
                    default: .deleted
                    }
                    await owner.handle(deletion.zoneID == HistorySync.zoneID ? .zoneDeleted(reason) : .libraryZoneDeleted(reason))
                }
            case .fetchedRecordZoneChanges(let changes):
                let library = HistorySync.libraryZoneID
                await owner.handle(.fetched(changes.modifications.filter { $0.record.recordID.zoneID != library }
                                                .compactMap { HistorySync.remote($0.record) },
                                            deletions: changes.deletions
                                                .filter { $0.recordType == HistorySync.dictationType && $0.recordID.zoneID != library }
                                                .map(\.recordID.recordName)))
                let records = changes.modifications.map(\.record).filter { $0.recordID.zoneID == library }
                let deletions = changes.deletions.map(\.recordID).filter { $0.zoneID == library }
                if !records.isEmpty || !deletions.isEmpty {
                    await owner.handle(.libraryFetched(records.map(HistorySync.libraryRemote), deletions: deletions.map(\.recordName)))
                }
            case .didFetchRecordZoneChanges(let result):
                if [HistorySync.zoneID, HistorySync.libraryZoneID].contains(result.zoneID), let error = result.error {
                    HistorySyncEngine.log.error("Zone fetch failed with CloudKit error \(error.code.rawValue, privacy: .public)")
                    await owner.handle(.fetchFailed)
                }
            case .sentRecordZoneChanges(let sent):
                // A request holds one family's records, so its answer is one family's too.
                let library = HistorySync.libraryZoneID
                let ids = sent.savedRecords.map(\.recordID) + sent.deletedRecordIDs + sent.failedRecordSaves.map(\.record.recordID)
                    + sent.failedRecordDeletes.keys
                let saved = sent.savedRecords.map {
                    HistorySyncSent(name: $0.recordID.recordName, serverFields: HistorySync.systemFields($0),
                                    created: $0.creationDate ?? Date())
                }
                // iCloud having no such record, or no zone, counts as deleted.
                let deleted = sent.deletedRecordIDs.map(\.recordName)
                    + sent.failedRecordDeletes.filter { [.unknownItem, .zoneNotFound].contains($0.value.code) }.map(\.key.recordName)
                let failed = sent.failedRecordSaves.map { HistorySync.failure($0.record, $0.error) }
                await owner.handle(ids.contains { $0.zoneID == library } ? .librarySent(saved, deleted: deleted, failed: failed)
                                                                         : .sent(saved, deleted: deleted, failed: failed))
            case .didSendChanges:
                await owner.handle(.sendFinished)
            default:
                break
            }
        }

        func fetchFinished(succeeded: Bool, engine: CKSyncEngine) async {
            guard await owner.isCurrent(engine) else { return }
            await owner.handle(.fetchFinished(succeeded: succeeded))
        }

        func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
                                       syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
            guard await owner.isCurrent(syncEngine) else { return nil }
            let pending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
                .compactMap(HistoryCloudKit.change)
            guard let batch = await owner.nextBatch(pending) else { return nil }
            return CKSyncEngine.RecordZoneChangeBatch(
                recordsToSave: batch.saves.map { HistorySync.record(named: $0.name, $0.record) }
                    + batch.librarySaves.map { HistorySync.libraryRecord(named: $0.name, $0.record) },
                recordIDsToDelete: batch.deletions.map { CKRecord.ID(recordName: $0, zoneID: HistorySync.zoneID) }
                    + batch.libraryDeletions.map { CKRecord.ID(recordName: $0, zoneID: HistorySync.libraryZoneID) })
        }

        /// The fetches the engine starts by itself, on a push or its own schedule, leave out the same zone ours do.
        func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
            await owner.fetchOptions()
        }
    }
}
#endif
