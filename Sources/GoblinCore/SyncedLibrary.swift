import Foundation

/// A second family of records that syncs beside History. `CKSyncEngine` allows one engine for a database, so anything
/// else gob.lin keeps in the person's private iCloud database joins History's engine, in its own zone, through this.
///
/// It has its own switch: hand the library to `HistorySyncEngine.start` only while that switch is on. Either switch
/// works without the other. Record names are the library's own and are told from History's by their zone.
///
/// The rules are History's: nothing is sent until a fetch has finished, a deletion wins over a concurrent change, and
/// a record too big for iCloud stays on this device.
public protocol SyncedLibrary: Sendable {
    /// The highest body format this build reads. A record with a higher one is left out until gob.lin is updated.
    var formatVersion: Int { get }

    /// What this device still has to send, by record name. Asked after every local change, so it should be cheap when
    /// nothing changed.
    func pendingChanges() async throws -> SyncedLibraryPending
    /// Whether the library needs every record from iCloud again, because it couldn't keep up with fetched changes for
    /// a while. Answered true until `deleteMissing` has run.
    func needsEverything() async -> Bool
    /// The record to send, or nil when it's gone or not ready to go.
    func outgoingRecord(named name: String) async throws -> SyncedOutgoingRecord?
    /// iCloud saved the record `outgoingRecord` built at `revision`. Changes made since stay pending.
    func markSent(named name: String, serverFields: Data, revision: Int) async throws
    /// Confirm one CloudKit response together, so a file-backed library can write its ledger once.
    func markSent(_ records: [(name: String, serverFields: Data, revision: Int)]) async throws
    /// iCloud deleted these records, or had no such record, which counts the same.
    func markDeleted(named names: [String]) async throws
    /// The record is too big for iCloud: it's never sent again.
    func markLocalOnly(named name: String) async throws
    /// Fetched records and deletions, or the record iCloud holds when a save conflicted, or a deletion for a record a
    /// save found gone. What the merge leaves to send shows up in `pendingChanges`.
    func applyRemote(saves: [SyncedRemoteRecord], deletions: [String]) async throws
    /// After a fetch of everything: a record iCloud had confirmed that wasn't among `fetched` was deleted elsewhere.
    func deleteMissing(fetched: Set<String>) async throws
    /// Whether iCloud has confirmed any of the library's records, so its zone existed.
    func hasConfirmedRecords() async throws -> Bool
    /// iCloud signed out. What came from other devices belongs to the account that left.
    func signedOut() async throws
    /// Forget what iCloud knew, after a different account signed in or iCloud's copy was deleted. What this device made
    /// stays, to upload again; what came from other devices stays only with `keepingOthers`.
    func forgetServerState(keepingOthers: Bool) async throws
    /// Sync has turned itself off for this library, with `.purged` or `.differentAccount`: turn its switch off and
    /// remember why.
    func turnedOff(_ status: HistorySyncStatus) async throws
    /// What sync is doing for this library now. Called on the engine, so return at once.
    func statusChanged(_ status: HistorySyncStatus)
}

public extension SyncedLibrary {
    func markSent(_ records: [(name: String, serverFields: Data, revision: Int)]) async throws {
        for record in records {
            try await markSent(named: record.name, serverFields: record.serverFields, revision: record.revision)
        }
    }
}

public struct SyncedLibraryPending: Sendable, Equatable {
    public var saves: [String]
    public var deletions: [String]

    public init(saves: [String] = [], deletions: [String] = []) {
        self.saves = saves
        self.deletions = deletions
    }
}

/// A library record fetched from iCloud, or returned by it when a save conflicts.
public struct SyncedRemoteRecord: Sendable, Equatable {
    public var name: String
    /// The record type, which says what the body holds.
    public var type: String
    public var body: Data
    public var formatVersion: Int
    /// The record's archived system fields, which later saves are sent against.
    public var serverFields: Data

    public init(name: String, type: String, body: Data, formatVersion: Int, serverFields: Data) {
        self.name = name; self.type = type; self.body = body
        self.formatVersion = formatVersion; self.serverFields = serverFields
    }
}

/// A library record to send, built from what the library holds now.
public struct SyncedOutgoingRecord: Sendable {
    public var type: String
    public var body: Data
    public var formatVersion: Int
    /// Nil until iCloud has confirmed the record once: the save creates it.
    public var serverFields: Data?
    /// Handed back to `markSent`, so changes made while this was on its way are sent too.
    public var revision: Int
    /// A fetch or save already confirmed this revision after the engine queued it.
    public var alreadySynced = false

    public init(type: String, body: Data, formatVersion: Int, serverFields: Data?, revision: Int) {
        self.type = type; self.body = body; self.formatVersion = formatVersion
        self.serverFields = serverFields; self.revision = revision
    }
}
