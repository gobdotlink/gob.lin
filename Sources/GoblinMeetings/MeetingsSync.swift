import Foundation
import GoblinCore

public enum MeetingsSyncUpdate: Sendable, Equatable {
    case status(HistorySyncStatus)
    /// Meetings arrived, changed or went because of iCloud: reload whatever shows them.
    case meetingsChanged
    /// The same for People.
    case peopleChanged
}

/// Sync Meetings: a person's meetings and the voices they've named, shared between their devices through History's
/// iCloud engine, with a switch of its own that is off until turned on.
///
/// A meeting goes up once its transcript is ready, as one record: title and star, the transcript without word timings
/// with its speakers' names and spelling corrections, and the notes. No audio and no shared screens. On another
/// device it becomes an ordinary meeting folder with no recording. Each of those three parts follows its last edit;
/// deleting a meeting deletes it everywhere. People go up one record each, and only while Remember voices is on.
///
/// Hand it to `HistorySyncEngine.start(store:retention:library:)` while `isEnabled()`, and call the engine's
/// `libraryChanged()` after anything changes a meeting or People. What changed is found by looking, so nothing else
/// needs telling.
public final class MeetingsSync: SyncedLibrary {
    public let formatVersion = 1
    /// Status changes, and what iCloud changed here. An `AsyncStream` has one consumer.
    public let updates: AsyncStream<MeetingsSyncUpdate>
    private let continuation: AsyncStream<MeetingsSyncUpdate>.Continuation
    private let store: MeetingStore

    public init(store: MeetingStore) {
        self.store = store
        (updates, continuation) = AsyncStream.makeStream()
    }

    /// The switch. It turns itself off when gob.lin's data is deleted from iCloud or a different account signs in.
    public func isEnabled() async -> Bool { await store.ledger().enabled }

    public func setEnabled(_ on: Bool) async throws {
        try await store.updateLedger { ledger in
            ledger.enabled = on
            if on { ledger.turnedOff = nil }
        }
    }

    /// Whether iCloud has a copy of the meeting with this ID, as far as this device knows. A meeting deleted while Sync
    /// Meetings is off goes from the other devices once it's back on, so its confirmation says so when this is true.
    /// Found the same way the deletion finds it, so a folder renamed in Finder still warns.
    public func hasICloudCopy(of meetingID: String) async -> Bool {
        await store.deletingReachesICloud(folder: meetingID)
    }

    /// What to show while no engine is running: on, off, or why sync turned itself off.
    public func status() async -> HistorySyncStatus {
        let ledger = await store.ledger()
        if ledger.enabled { return .syncing }
        return switch ledger.turnedOff {
        case MeetingSyncLedger.purged: .purged
        case MeetingSyncLedger.differentAccount: .differentAccount
        default: .off
        }
    }

    // MARK: SyncedLibrary

    public func pendingChanges() async throws -> SyncedLibraryPending { try await store.syncPending() }
    public func needsEverything() async -> Bool { await store.syncNeedsEverything() }
    public func outgoingRecord(named name: String) async throws -> SyncedOutgoingRecord? { try await store.syncOutgoing(name) }

    public func markSent(named name: String, serverFields: Data, revision: Int) async throws {
        try await markSent([(name, serverFields, revision)])
    }

    public func markSent(_ records: [(name: String, serverFields: Data, revision: Int)]) async throws {
        try await store.syncMarkSent(records)
    }

    public func markDeleted(named names: [String]) async throws { try await store.syncMarkDeleted(names) }
    public func markLocalOnly(named name: String) async throws { try await store.syncMarkLocalOnly(name) }

    public func applyRemote(saves: [SyncedRemoteRecord], deletions: [String]) async throws {
        report(try await store.syncApply(saves: saves, deletions: deletions))
    }

    public func deleteMissing(fetched: Set<String>) async throws { report(try await store.syncDeleteMissing(fetched: fetched)) }

    public func hasConfirmedRecords() async throws -> Bool {
        let ledger = await store.ledger()
        return ledger.meetings.values.contains { $0.server != nil } || ledger.people.values.contains { $0.server != nil }
            || ledger.declined.server != nil
    }
    public func signedOut() async throws { report(try await store.syncForget(others: true, server: false)) }

    public func forgetServerState(keepingOthers: Bool) async throws {
        report(try await store.syncForget(others: !keepingOthers, server: true))
    }

    public func turnedOff(_ status: HistorySyncStatus) async throws {
        try await store.updateLedger { ledger in
            ledger.enabled = false
            ledger.turnedOff = status == .purged ? MeetingSyncLedger.purged : MeetingSyncLedger.differentAccount
        }
        continuation.yield(.status(status))
    }

    public func statusChanged(_ status: HistorySyncStatus) { continuation.yield(.status(status)) }

    private func report(_ changed: MeetingSyncChanged) {
        if changed.meetings { continuation.yield(.meetingsChanged) }
        if changed.people { continuation.yield(.peopleChanged) }
    }
}

/// What iCloud changed here.
struct MeetingSyncChanged: Sendable, Equatable {
    var meetings = false
    var people = false
}

/// What this device knows of iCloud's copy of its meetings and People, in `.sync.json` in the meetings folder. Nothing
/// is written there until Sync Meetings is first turned on.
///
/// No meeting or person carries edit times or deletion marks of its own, and they're changed from many places (the
/// app, the command line, processing). So changes are found by comparing what's on disk with what this last saw.
struct MeetingSyncLedger: Codable, Equatable {
    static let file = ".sync.json"
    static let purged = "purged", differentAccount = "differentAccount"

    var enabled = false
    /// Why sync turned itself off, until it's turned on again.
    var turnedOff: String?
    /// By the meeting's `syncID`, which is its record's name.
    var meetings: [String: Meeting] = [:]
    /// By the person's ID, which is their record's name.
    var people: [String: PersonRow] = [:]
    var declined = Declined()
    /// People here have met everything in iCloud since Remember voices was last turned on.
    var peopleJoined = false
    /// people.json's size and date at the last look.
    var peopleStamp: String?

    /// One part of a meeting as last seen here: its content's hash and when it was last edited, on any device.
    struct Part: Codable, Equatable {
        var hash: String
        var at: Double
    }

    struct Meeting: Codable, Equatable {
        /// The meeting's ID here and on every device.
        var folder: String
        /// iCloud's record as last confirmed, which later saves go against. Nil until then.
        var server: Data?
        /// Goes up with each change found here; `sent` is the one iCloud has.
        var revision = 0
        var sent: Int?
        /// It came from another device: there's no recording here, and it goes when iCloud signs out.
        var received = false
        /// Deleted here, and iCloud hasn't heard.
        var deleted = false
        /// Deleted on another device while it was busy here; it goes at the next look.
        var gone = false
        /// Too big for one iCloud record.
        var localOnly = false
        var parts: [String: Part] = [:]
        /// Sizes and dates of the files the parts are read from, so an unchanged meeting isn't read again.
        var stamp: String?
    }

    struct PersonRow: Codable, Equatable {
        var server: Data?
        var revision = 0
        var sent: Int?
        var deleted = false
        var hash: String?
        var name: String
        /// When the name last changed, on any device.
        var nameAt: Double
        /// The samples they had at the last look: one missing since was removed here.
        var samples: [String] = []
        /// Removed samples and when, so another device's copy never brings one back.
        // ponytail: kept for good, like the dictionary's deletion markers; drop the oldest if a record ever gets big.
        var removed: [String: Double] = [:]
    }

    /// People's declined voices, as a set where the later of adding and removing wins.
    struct Declined: Codable, Equatable {
        var server: Data?
        var revision = 0
        var sent: Int?
        var hash: String?
        var added: [String: Double] = [:]
        var removed: [String: Double] = [:]

        var keys: Set<String> { Set(added.filter { $0.value > (removed[$0.key] ?? 0) }.keys) }
    }
}

extension MeetingStore {
    func ledger() -> MeetingSyncLedger {
        if let syncLedger { return syncLedger }
        let read = (try? Data(contentsOf: root.appendingPathComponent(MeetingSyncLedger.file)))
            .flatMap { try? JSONDecoder().decode(MeetingSyncLedger.self, from: $0) } ?? MeetingSyncLedger()
        syncLedger = read
        return read
    }

    /// Reads, changes and saves the ledger; nothing is written when nothing changed.
    @discardableResult
    func updateLedger<T>(_ change: (inout MeetingSyncLedger) throws -> T) throws -> T {
        var ledger = ledger()
        let result = try change(&ledger)
        if ledger != syncLedger {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try JSONEncoder().encode(ledger).write(to: root.appendingPathComponent(MeetingSyncLedger.file), options: .atomic)
            syncLedger = ledger
        }
        return result
    }

    /// Whether Remember voices is on here. Off, People neither goes up nor comes down.
    var syncsPeople: PeopleStore? { options.voices.flatMap { $0.enabled() ? $0.people : nil } }

    // MARK: What the engine asks

    func syncPending() throws -> SyncedLibraryPending {
        try updateLedger { ledger in
            lookAtMeetings(&ledger)
            try lookAtPeople(&ledger)
            var pending = SyncedLibraryPending()
            for (id, row) in ledger.meetings {
                if row.deleted { pending.deletions.append(id) }
                // Another device's meeting whose record iCloud lost is its own device's to send again.
                else if !row.localOnly, !row.gone, row.sent != row.revision, row.server != nil || !row.received { pending.saves.append(id) }
            }
            for (id, row) in ledger.people {
                if row.deleted { pending.deletions.append(id) } else if row.sent != row.revision { pending.saves.append(id) }
            }
            let declined = ledger.declined
            if declined.sent != declined.revision, declined.server != nil || !declined.added.isEmpty { pending.saves.append(PeopleSync.declinedName) }
            pending.saves.sort()
            pending.deletions.sort()
            return pending
        }
    }

    func syncNeedsEverything() -> Bool {
        let ledger = ledger()
        return ledger.enabled && !ledger.peopleJoined && syncsPeople != nil
    }

    func syncOutgoing(_ name: String) throws -> SyncedOutgoingRecord? {
        try updateLedger { ledger in
            var record: SyncedOutgoingRecord
            if ledger.meetings[name] != nil {
                guard let meeting = try outgoingMeeting(name, &ledger) else { return nil }
                record = meeting
                record.alreadySynced = ledger.meetings[name]?.sent == record.revision
            } else {
                try lookAtPeople(&ledger)
                guard let person = try outgoingPerson(name, ledger) else { return nil }
                record = person
                let sent = name == PeopleSync.declinedName ? ledger.declined.sent : ledger.people[name]?.sent
                record.alreadySynced = sent == record.revision
            }
            return record
        }
    }

    func syncMarkSent(_ records: [(name: String, serverFields: Data, revision: Int)]) throws {
        try updateLedger { ledger in
            for (name, serverFields, revision) in records {
                if ledger.meetings[name] != nil {
                    ledger.meetings[name]!.server = serverFields
                    if ledger.meetings[name]!.revision == revision { ledger.meetings[name]!.sent = revision }
                } else if ledger.people[name] != nil {
                    ledger.people[name]!.server = serverFields
                    if ledger.people[name]!.revision == revision { ledger.people[name]!.sent = revision }
                } else if name == PeopleSync.declinedName {
                    ledger.declined.server = serverFields
                    if ledger.declined.revision == revision { ledger.declined.sent = revision }
                }
            }
        }
    }

    func syncMarkDeleted(_ names: [String]) throws {
        try updateLedger { ledger in
            for name in names {
                if ledger.meetings[name]?.deleted == true { ledger.meetings[name] = nil }
                if ledger.people[name]?.deleted == true { ledger.people[name] = nil }
            }
        }
    }

    func syncMarkLocalOnly(_ name: String) throws {
        try updateLedger { ledger in ledger.meetings[name]?.localOnly = true }
    }

    func syncApply(saves: [SyncedRemoteRecord], deletions: [String]) throws -> MeetingSyncChanged {
        try updateLedger { ledger in
            var changed = MeetingSyncChanged()
            for name in deletions where ledger.meetings[name] != nil {
                if try removeMeeting(name, &ledger) { changed.meetings = true }
            }
            for record in saves where record.type == MeetingSyncRecord.type {
                if try autoreleasepool(invoking: { try applyMeeting(record, &ledger) }) { changed.meetings = true }
            }
            let people = saves.filter { $0.type == PeopleSync.personType || $0.type == PeopleSync.declinedType }
            let gone = deletions.filter { ledger.people[$0] != nil }
            if !people.isEmpty || !gone.isEmpty { changed.people = try applyPeople(saves: people, deletions: gone, &ledger) }
            return changed
        }
    }

    /// After a fetch of everything: what iCloud had confirmed and didn't return was deleted on another device.
    func syncDeleteMissing(fetched: Set<String>) throws -> MeetingSyncChanged {
        // People left out on the way, because voices were turned on only during the fetch, are fetched again.
        // ponytail: one skipped since the last fetch of everything counts too, which costs at most one more.
        let skipped = peopleSkipped
        let changed = try updateLedger { ledger in
            var changed = MeetingSyncChanged()
            for (id, row) in ledger.meetings where row.server != nil && !row.deleted && !fetched.contains(id) {
                if try removeMeeting(id, &ledger) { changed.meetings = true }
            }
            guard syncsPeople != nil else { return changed }
            let gone = ledger.people.filter { $0.value.server != nil && !$0.value.deleted && !fetched.contains($0.key) }.map(\.key)
            if !gone.isEmpty { changed.people = try applyPeople(saves: [], deletions: gone, &ledger) }
            ledger.peopleJoined = !skipped
            return changed
        }
        peopleSkipped = false
        return changed
    }

    /// iCloud signed out, a different account signed in, or iCloud's copy was deleted. With `others`, meetings that came
    /// from other devices go, as they belong to the account that left; what was recorded here always stays, and so does
    /// People. With `server`, what iCloud knew is forgotten too, so what's here goes up again as new.
    func syncForget(others: Bool, server: Bool) throws -> MeetingSyncChanged {
        try updateLedger { ledger in
            var changed = MeetingSyncChanged()
            if others {
                for (id, row) in ledger.meetings where row.received && !row.deleted {
                    if try removeMeeting(id, &ledger) { changed.meetings = true }
                }
            }
            guard server else { return changed }
            // Unsent deletions belong to the account that left.
            ledger.meetings = ledger.meetings.filter { !$0.value.deleted }.mapValues { row in
                var row = row
                (row.server, row.sent, row.localOnly, row.gone) = (nil, nil, false, false)
                return row
            }
            ledger.people = ledger.people.filter { !$0.value.deleted }.mapValues { row in
                var row = row
                (row.server, row.sent) = (nil, nil)
                return row
            }
            (ledger.declined.server, ledger.declined.sent) = (nil, nil)
            ledger.peopleJoined = false
            return changed
        }
    }
}
