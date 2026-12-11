import Foundation
import Synchronization
import Testing
@testable import GoblinCore
#if canImport(CloudKit)
import CloudKit
#endif

/// A library in miniature: named texts, where a copy from iCloud this device hasn't seen replaces its own.
private actor Shelf: SyncedLibrary {
    struct Book { var text: String, server: Data? = nil, revision = 0, sent: Int? = nil }

    nonisolated let formatVersion = 1
    var books: [String: Book] = [:]
    var removed: Set<String> = []
    private(set) var scans = 0
    private(set) var localOnly: Set<String> = []
    private(set) var signOuts = 0
    private(set) var forgotten: [Bool] = []
    private(set) var turnedOff: HistorySyncStatus?
    var wantsEverything = false
    private nonisolated let statusLog = Mutex<[HistorySyncStatus]>([])
    nonisolated var status: HistorySyncStatus? { statusLog.withLock { $0.last } }

    func write(_ name: String, _ text: String) {
        books[name, default: Book(text: text)].text = text
        books[name]!.revision += 1
    }

    /// A book iCloud confirmed at an earlier sync.
    func confirmed(_ name: String, _ text: String) { books[name] = Book(text: text, server: Data("old".utf8), sent: 0) }
    func remove(_ name: String) { if books.removeValue(forKey: name) != nil { removed.insert(name) } }
    func set(wantsEverything: Bool) { self.wantsEverything = wantsEverything }
    var texts: [String: String] { books.mapValues(\.text) }

    func pendingChanges() -> SyncedLibraryPending {
        scans += 1
        return SyncedLibraryPending(saves: books.filter { $0.value.sent != $0.value.revision && !localOnly.contains($0.key) }.keys.sorted(),
                                    deletions: removed.sorted())
    }

    func needsEverything() -> Bool { wantsEverything }

    func outgoingRecord(named name: String) -> SyncedOutgoingRecord? {
        guard let book = books[name] else { return nil }
        var record = SyncedOutgoingRecord(type: "Book", body: Data(book.text.utf8), formatVersion: 1, serverFields: book.server, revision: book.revision)
        record.alreadySynced = book.sent == book.revision
        return record
    }

    func markSent(named name: String, serverFields: Data, revision: Int) {
        books[name]?.server = serverFields
        books[name]?.sent = revision
    }

    func markDeleted(named names: [String]) { removed.subtract(names) }
    func markLocalOnly(named name: String) { localOnly.insert(name) }

    func applyRemote(saves: [SyncedRemoteRecord], deletions: [String]) {
        for name in deletions { books[name] = nil }
        // The copy this device already has says nothing new, whatever has changed here since.
        for record in saves where !removed.contains(record.name) && books[record.name]?.server != record.serverFields {
            let revision = books[record.name]?.revision ?? 0
            books[record.name] = Book(text: String(decoding: record.body, as: UTF8.self), server: record.serverFields, revision: revision, sent: revision)
        }
    }

    func deleteMissing(fetched: Set<String>) {
        books = books.filter { $0.value.server == nil || fetched.contains($0.key) }
        wantsEverything = false
    }

    func hasConfirmedRecords() -> Bool { books.values.contains { $0.server != nil } }
    func signedOut() { signOuts += 1 }

    func forgetServerState(keepingOthers: Bool) {
        forgotten.append(keepingOthers)
        for name in books.keys { books[name]!.server = nil; books[name]!.sent = nil }
    }

    func turnedOff(_ status: HistorySyncStatus) { turnedOff = status }
    nonisolated func statusChanged(_ status: HistorySyncStatus) { statusLog.withLock { $0.append(status) } }
}

private func ids(_ store: HistoryStore) async throws -> Set<UUID> { Set(try await store.entries(limit: 10_000).map(\.id)) }

@discardableResult
private func add(_ store: HistoryStore, _ text: String = "mine") async throws -> UUID {
    try await store.insert(HistoryEntry(rawText: text, finalText: text, createdAt: Date(timeIntervalSince1970: 1_800_000_000))).id
}

final class SyncedLibraryTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("library-engine-test-" + UUID().uuidString)
    deinit { try? FileManager.default.removeItem(at: root) }

    private func makeStore(syncing: Bool = true) async throws -> HistoryStore {
        let store = try HistoryStore(directory: root.appendingPathComponent(UUID().uuidString))
        try await store.setSyncEnabled(syncing)
        return store
    }

    private func makeEngine(_ store: HistoryStore, _ cloud: FakeCloud, _ shelf: Shelf?) async throws -> HistorySyncEngine {
        let engine = HistorySyncEngine(store: store, retention: { HistoryRetention() }, library: shelf)
        try await engine.begin { cloud.connect($0) }
        return engine
    }

    /// History and a library, each with something of its own and something from another device, after their first sync.
    private func synced() async throws -> (HistoryStore, Shelf, FakeCloud, HistorySyncEngine, mine: UUID, theirs: UUID) {
        let store = try await makeStore(), shelf = Shelf(), cloud = FakeCloud()
        let mine = try await add(store), theirs = try await cloud.put()
        await shelf.write("here", "mine")
        await cloud.putOnShelf("there", "theirs")
        let engine = try await makeEngine(store, cloud, shelf)
        #expect(await cloud.run(engine))
        #expect(try await ids(store) == [mine, theirs])
        #expect(await cloud.dictations == [mine, theirs])
        #expect(await shelf.texts == ["here": "mine", "there": "theirs"])
        #expect(await cloud.shelved == ["here": "mine", "there": "theirs"])
        return (store, shelf, cloud, engine, mine, theirs)
    }

    #if canImport(CloudKit)
    @Test func libraryRecordsKeepToTheirOwnZoneAndHistoryNeverTakesOneForItsOwn() throws {
        let outgoing = SyncedOutgoingRecord(type: "Book", body: Data("one".utf8), formatVersion: 3, serverFields: nil, revision: 0)
        let created = HistorySync.libraryRecord(named: "a book", outgoing)
        #expect(created.recordType == "Book" && created.recordID.zoneID == HistorySync.libraryZoneID)
        #expect(HistorySync.libraryZoneID != HistorySync.zoneID)
        let remote = HistorySync.libraryRemote(created)
        #expect(remote.name == "a book" && remote.type == "Book" && remote.body == Data("one".utf8) && remote.formatVersion == 3)
        // Later saves go against iCloud's copy, read back from its system fields.
        var again = outgoing
        again.serverFields = remote.serverFields
        #expect(HistorySync.libraryRecord(named: "a book", again).recordID == created.recordID)

        #expect(HistorySync.remote(created) == nil)
        let conflict = HistorySync.failure(created, CKError(.serverRecordChanged, userInfo: [CKRecordChangedErrorServerRecordKey: created]))
        if case .libraryConflict(let server) = conflict { #expect(server.name == "a book") } else { Issue.record("not the library's conflict") }
        #expect(HistorySync.failure(created, CKError(.unknownItem)) == .gone("a book"))
    }
    #endif

    @Test func historyAndALibrarySyncThroughOneEngineEachInItsOwnZone() async throws {
        let (store, shelf, cloud, engine, mine, theirs) = try await synced()
        #expect(await cloud.zonesQueued == 1)
        #expect(await cloud.libraryZonesQueued == 1)
        // One family's records to a request.
        #expect(await cloud.batches == [1, 1])
        #expect(await engine.status == .syncing)
        #expect(shelf.status == .syncing)

        // A change, and a deletion, on each side of the library.
        await shelf.write("here", "edited")
        await engine.libraryChanged()
        await cloud.removeFromShelf("there")
        await engine.syncNow()
        #expect(await cloud.run(engine))
        #expect(await shelf.texts == ["here": "edited"])
        #expect(await cloud.shelved == ["here": "edited"])
        await shelf.remove("here")
        await engine.libraryChanged()
        #expect(await cloud.run(engine))
        #expect(await cloud.shelved.isEmpty)
        #expect(try await shelf.pendingChanges() == SyncedLibraryPending())

        // None of it touched History.
        #expect(try await ids(store) == [mine, theirs])
        #expect(await cloud.dictations == [mine, theirs])
    }

    @Test func aHistoryChangeDoesNotScanTheLibraryAndConfirmedSavesAreNotEchoed() async throws {
        let (store, shelf, cloud, engine, mine, _) = try await synced()
        let batches = await cloud.batches
        // Settling a library save shouldn't pick up unrelated History edits before historyChanged runs.
        await cloud.queue([.librarySave("here")])
        await cloud.set(beforeUnqueuing: { try await store.setStarred(true, id: mine) })
        #expect(await cloud.run(engine))
        #expect(try await store.pendingChanges().saves == [mine])
        #expect(await cloud.pending.isEmpty)

        // A local library notification must also leave the pending dictation alone.
        await engine.libraryChanged()
        #expect(await cloud.pending.isEmpty)

        let scans = await shelf.scans
        await engine.historyChanged()
        #expect(await shelf.scans == scans)
        #expect(await cloud.run(engine))
        #expect(await cloud.batches == batches + [1])

        // A restored transport can have saves still queued after the store received confirmation.
        await cloud.queue([.save(mine.uuidString), .librarySave("here")])
        #expect(await cloud.run(engine))
        #expect(await cloud.pending.isEmpty)
        #expect(await cloud.batches == batches + [1])

        // Editing the same records as their stale saves leave the queue must enqueue the new revisions.
        await cloud.queue([.save(mine.uuidString), .librarySave("here")])
        await cloud.set(beforeUnqueuing: {
            try await store.setStarred(false, id: mine)
            await shelf.write("here", "changed again")
            await engine.libraryChanged()
        })
        #expect(await cloud.run(engine))
        #expect(await cloud.batches == batches + [1, 1, 1])
        #expect(await cloud.shelved["here"] == "changed again")
        #expect(try await store.pendingChanges().saves.isEmpty)
    }

    @Test func aQueuedDeletionTheLibraryLetGoOfIsNeverSent() async throws {
        let (_, shelf, cloud, engine, _, _) = try await synced()
        await shelf.remove("there")
        await engine.libraryChanged()
        // Before it goes, the library lets go of it, as People's does when Remember voices is turned off.
        await shelf.markDeleted(named: ["there"])
        #expect(await cloud.run(engine))
        #expect(await cloud.shelved["there"] == "theirs")
        #expect(await cloud.pending.isEmpty)
    }

    @Test func eachSwitchWorksWithoutTheOtherAndTurningOneOffLeavesTheOtherAlone() async throws {
        // History's switch alone: the library's zone isn't made, and none of its records move.
        let store = try await makeStore(), shelf = Shelf(), cloud = FakeCloud()
        let mine = try await add(store), theirs = try await cloud.put()
        await shelf.write("here", "mine")
        await cloud.putOnShelf("there", "theirs")
        var engine = try await makeEngine(store, cloud, nil)
        #expect(await cloud.run(engine))
        #expect(try await ids(store) == [mine, theirs])
        #expect(await cloud.libraryZonesQueued == 0)
        #expect(await cloud.shelved == ["there": "theirs"])
        #expect(await shelf.texts == ["here": "mine"])
        await engine.stop()

        // The library's alone: no dictation is fetched or sent, History's zone isn't made, and History reads off.
        let other = try await makeStore(syncing: false), otherCloud = FakeCloud()
        let unsent = try await add(other), unfetched = try await otherCloud.put()
        await otherCloud.putOnShelf("there", "theirs")
        let alone = try await makeEngine(other, otherCloud, shelf)
        #expect(await otherCloud.run(alone))
        #expect(try await ids(other) == [unsent])
        #expect(await otherCloud.dictations == [unfetched])
        #expect(await otherCloud.zonesQueued == 0)
        #expect(await otherCloud.libraryZonesQueued == 1)
        #expect(await otherCloud.shelved == ["here": "mine", "there": "theirs"])
        #expect(await alone.status == .off)
        #expect(shelf.status == .syncing)
        // What rides on History sync, such as the Hoard's copy, isn't told an account was identified.
        #expect(await !alone.hasIdentifiedAccount)
        #expect(await HistorySyncEngine.status(of: other) == .off)
        // A dictation's change still queued from when History's switch was on isn't sent now that it's off.
        await alone.syncNow()
        #expect(await otherCloud.run(alone))
        #expect(await alone.nextBatch([.save(unsent.uuidString), .delete(UUID().uuidString)]) == nil)
        await shelf.write("here", "mine")
        #expect(await alone.nextBatch([.librarySave("here")])?.count == 1)
        await alone.stop()
        #expect(shelf.status == .off)

        // Turning History on beside it fetches everything, and the library's records stay as they were.
        try await other.setSyncEnabled(true)
        let both = try await makeEngine(other, otherCloud, shelf)
        #expect(otherCloud.connections.last! == nil)
        #expect(await otherCloud.run(both))
        #expect(try await ids(other) == [unsent, unfetched])
        #expect(await otherCloud.dictations == [unsent, unfetched])
        #expect(await otherCloud.shelved == ["here": "mine", "there": "theirs"])
        #expect(await both.hasIdentifiedAccount)
        await both.stop()

        // Turning the library's switch off deletes nothing, here or in iCloud, and History goes on.
        engine = try await makeEngine(other, otherCloud, nil)
        let later = try await add(other, "later")
        await shelf.write("here", "changed while off")
        await engine.libraryChanged()
        #expect(await otherCloud.pending.isEmpty)
        await engine.historyChanged()
        #expect(await otherCloud.run(engine))
        #expect(await otherCloud.dictations == [unsent, unfetched, later])
        #expect(await otherCloud.shelved == ["here": "mine", "there": "theirs"])
        #expect(await shelf.texts == ["here": "changed while off", "there": "theirs"])
        // Nor is a library change queued before its switch went off.
        await engine.syncNow()
        #expect(await otherCloud.run(engine))
        #expect(await engine.nextBatch([.librarySave("here"), .libraryDelete("there")]) == nil)

        // And turning History's off leaves its dictations here and in iCloud, while the library goes on.
        await engine.stop()
        try await other.setSyncEnabled(false)
        engine = try await makeEngine(other, otherCloud, shelf)
        #expect(await otherCloud.run(engine))
        #expect(try await ids(other) == [unsent, unfetched, later])
        #expect(await otherCloud.dictations == [unsent, unfetched, later])
        #expect(await otherCloud.shelved == ["here": "changed while off", "there": "theirs"])
    }

    @Test func aLibraryThatJoinsFetchesEverythingSoWhatWasDeletedMeanwhileGoesHereToo() async throws {
        let store = try await makeStore(), shelf = Shelf(), cloud = FakeCloud()
        var engine = try await makeEngine(store, cloud, nil)
        #expect(await cloud.run(engine))
        await engine.stop()

        // iCloud confirmed this book once, and it's no longer there: another device deleted it while this one was off.
        await shelf.confirmed("gone", "deleted elsewhere")
        await cloud.putOnShelf("gone", "deleted elsewhere")
        await cloud.removeFromShelf("gone")
        await shelf.write("new", "never sent")
        engine = try await makeEngine(store, cloud, shelf)
        #expect(cloud.connections.last! == nil)
        #expect(await cloud.run(engine))
        #expect(await shelf.texts == ["new": "never sent"])
        #expect(await cloud.shelved == ["new": "never sent"])
        await engine.stop()

        // Syncing already at the last launch, it resumes.
        engine = try await makeEngine(store, cloud, shelf)
        #expect(cloud.connections.last! != nil)

        // The library couldn't keep up for a while and asks for everything again.
        await shelf.set(wantsEverything: true)
        let connections = cloud.connections.count
        await engine.libraryChanged()
        #expect(cloud.connections.count == connections + 1 && cloud.connections.last! == nil)
        #expect(await cloud.run(engine))
        #expect(await !shelf.wantsEverything)
        await engine.libraryChanged()
        #expect(cloud.connections.count == connections + 1)
    }

    @Test func oneZoneDeletedTurnsOnlyItsOwnSyncOff() async throws {
        // The library's zone: its books stay, its switch goes off, and History carries on.
        let (store, shelf, cloud, engine, _, _) = try await synced()
        await engine.handle(.libraryZoneDeleted(.purged))
        #expect(await shelf.turnedOff == .purged)
        #expect(await shelf.forgotten == [true])
        #expect(await shelf.texts == ["here": "mine", "there": "theirs"])
        #expect(await engine.status == .syncing)
        #expect(await cloud.stops == 0)
        let next = try await add(store, "next")
        await shelf.write("here", "not sent")
        await engine.historyChanged()
        #expect(await cloud.run(engine))
        #expect(await cloud.dictations.contains(next))
        #expect(await cloud.shelved["here"] == "mine")
        await engine.stop()

        // History's zone: History's rule, and the library carries on.
        let (other, otherShelf, otherCloud, otherEngine, mine, theirs) = try await synced()
        await otherEngine.handle(.zoneDeleted(.purged))
        var updates: [HistorySyncUpdate] = []
        for await update in otherEngine.updates { updates.append(update) }
        #expect(updates.last == .status(.purged))
        #expect(try await ids(other) == [mine, theirs])
        #expect(try await !other.isSyncEnabled())
        #expect(await otherCloud.stops == 0)
        #expect(otherShelf.status == .syncing)
        #expect(await !otherEngine.hasIdentifiedAccount)
        let unsent = try await add(other, "not sent")
        await otherShelf.write("here", "still syncing")
        await otherEngine.libraryChanged()
        #expect(await otherCloud.run(otherEngine))
        #expect(await otherCloud.shelved["here"] == "still syncing")
        #expect(await !otherCloud.dictations.contains(unsent))
        // Turned on again, History starts over with a fetch of everything.
        await otherEngine.stop()
        try await other.setSyncEnabled(true)
        _ = try await makeEngine(other, otherCloud, otherShelf)
        #expect(otherCloud.connections.last! == nil)

        // Keys reset in the library's zone: what this device made goes up again.
        let (_, resetShelf, resetCloud, resetEngine, _, _) = try await synced()
        await resetCloud.wipeShelf()
        await resetEngine.handle(.libraryZoneDeleted(.encryptedDataReset))
        #expect(await resetCloud.run(resetEngine))
        #expect(await resetShelf.forgotten == [true])
        #expect(await resetShelf.turnedOff == nil)
        #expect(await resetCloud.shelved == ["here": "mine", "there": "theirs"])
    }

    @Test func aLibraryZoneDeletedBeforeThisDeviceHadAnythingInICloudIsMadeAgain() async throws {
        // The account's library zone was deleted once and is still gone, which every fetch from no state hears.
        let store = try await makeStore(syncing: false), shelf = Shelf(), cloud = FakeCloud()
        await cloud.wipeShelf()
        await shelf.write("here", "mine")
        let engine = try await makeEngine(store, cloud, shelf)
        #expect(await cloud.run(engine))
        #expect(await shelf.turnedOff == nil)
        #expect(shelf.status == .syncing)
        #expect(await cloud.shelfZone)
        #expect(await cloud.shelved == ["here": "mine"])
    }

    @Test func theLibrarysZoneDeletedWhileItsSwitchWasOffKeepsItsRecordsHereAndTurnsItOff() async throws {
        // Off while History syncs, its zone deleted from iCloud meanwhile, then turned on again.
        let (store, shelf, cloud, engine, mine, theirs) = try await synced()
        await engine.stop()
        let alone = try await makeEngine(store, cloud, nil)
        #expect(await cloud.run(alone))
        await cloud.wipeShelf()
        await alone.stop()
        let zones = await cloud.libraryZonesQueued
        let back = try await makeEngine(store, cloud, shelf)
        #expect(await cloud.run(back))
        #expect(await shelf.texts == ["here": "mine", "there": "theirs"])
        #expect(await shelf.turnedOff == .purged)
        #expect(await cloud.shelved.isEmpty)
        #expect(await cloud.libraryZonesQueued == zones)
        #expect(await back.status == .syncing)
        #expect(try await ids(store) == [mine, theirs])
        await back.stop()
    }

    @Test func historysZoneDeletedWhileItsSwitchWasOffKeepsItsDictationsHereAndTurnsItOff() async throws {
        // Off while the library syncs, its zone deleted from iCloud meanwhile, then turned on again.
        let (other, otherShelf, otherCloud, otherEngine, otherMine, otherTheirs) = try await synced()
        await otherEngine.stop()
        try await other.setSyncEnabled(false)
        let alone = try await makeEngine(other, otherCloud, otherShelf)
        #expect(await otherCloud.run(alone))
        await otherCloud.wipe()
        await alone.stop()
        try await other.setSyncEnabled(true)
        let historyBack = try await makeEngine(other, otherCloud, otherShelf)
        #expect(await otherCloud.run(historyBack))
        #expect(try await ids(other) == [otherMine, otherTheirs])
        #expect(try await !other.isSyncEnabled())
        #expect(await historyBack.status == .purged)
        #expect(await otherCloud.dictations.isEmpty)
        #expect(await otherCloud.zonesQueued == 1)
        #expect(otherShelf.status == .syncing)
        #expect(await otherShelf.texts == ["here": "mine", "there": "theirs"])
        await historyBack.stop()
    }

    @Test func accountChangesReachBothAndEachRemembersWhoItSyncedWith() async throws {
        let (store, shelf, cloud, engine, mine, _) = try await synced()
        await engine.handle(.account(.signedOut))
        #expect(await shelf.signOuts == 1)
        #expect(shelf.status == .waitingForAccount)
        #expect(try await ids(store) == [mine])

        await engine.handle(.account(.switched("someone else")))
        #expect(await shelf.turnedOff == .differentAccount)
        #expect(await shelf.forgotten == [false])
        #expect(try await !store.isSyncEnabled())
        #expect(await engine.status == .differentAccount)
        #expect(await cloud.stops == 1)
        var updates: [HistorySyncUpdate] = []
        for await update in engine.updates { updates.append(update) }
        #expect(updates.suffix(2) == [.status(.differentAccount), .historyChanged])

        // History stays off while the library syncs with someone new. Turned on later, History still sees that its own
        // dictations were synced with the first person, and stays out of the new account; the library carries on.
        let (other, otherShelf, otherCloud, otherEngine, otherMine, _) = try await synced()
        await otherEngine.stop()
        try await other.setSyncEnabled(false)
        await otherCloud.set(user: .signedIn("someone else"))
        var next = try await makeEngine(other, otherCloud, otherShelf)
        #expect(await otherShelf.turnedOff == .differentAccount)
        await next.stop()
        next = try await makeEngine(other, otherCloud, otherShelf)
        #expect(await otherCloud.run(next))
        #expect(await otherShelf.status == .syncing)
        await next.stop()

        try await other.setSyncEnabled(true)
        let batches = await otherCloud.batches.count
        next = try await makeEngine(other, otherCloud, otherShelf)
        #expect(await otherCloud.run(next))
        #expect(await next.status == .differentAccount)
        #expect(try await !other.isSyncEnabled())
        #expect(try await ids(other) == [otherMine])
        #expect(await otherCloud.batches.count == batches)
        #expect(await otherShelf.status == .syncing)
    }

    @Test func aLibrarysFailedSavesMergeLoseToADeletionOrStayHere() async throws {
        let (_, shelf, cloud, engine, _, _) = try await synced()

        // iCloud has a newer copy: the library merges it, and what's left of this device's side goes out.
        await cloud.putOnShelf("here", "edited elsewhere")
        await shelf.write("here", "edited here")
        let server = await cloud.libraryRemote("here", cloud.shelf["here"]!)
        await engine.handle(.librarySent([], deleted: [], failed: [.libraryConflict(server)]))
        #expect(await cloud.run(engine))
        #expect(await shelf.texts["here"] == "edited elsewhere")
        #expect(try await shelf.pendingChanges() == SyncedLibraryPending())

        // iCloud no longer has it: deleted elsewhere, so it goes here too.
        await cloud.removeFromShelf("there")
        await engine.handle(.librarySent([], deleted: [], failed: [.gone("there")]))
        #expect(await shelf.texts["there"] == nil)

        // Too big for iCloud, by its own size or by iCloud's word: it stays on this device.
        await shelf.write("huge", String(repeating: "a", count: HistorySyncEngine.maximumBody + 1))
        await shelf.write("refused", "small")
        await cloud.set(failing: "refused", .tooBig("refused"))
        await engine.libraryChanged()
        #expect(await cloud.run(engine))
        #expect(await shelf.localOnly == ["huge", "refused"])
        #expect(await cloud.shelved.keys.sorted() == ["here"])

        // A record from a newer gob.lin is left out, and the library says so.
        await cloud.putOnShelf("newer", "unreadable here", format: 2)
        await engine.syncNow()
        #expect(await cloud.run(engine))
        #expect(await shelf.texts["newer"] == nil)
        #expect(shelf.status == .needsUpdate)
        #expect(await engine.status == .syncing)
    }
}
