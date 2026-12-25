import Foundation
import SQLite3
import Testing
@testable import GoblinCore

/// The indexes behind the queries that follow every dictation: used, and never able to change an answer or fail a save.
final class HistoryIndexTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("history-index-test-" + UUID().uuidString)
    private var other: OpaquePointer?

    deinit {
        sqlite3_close(other)
        try? FileManager.default.removeItem(at: directory)
    }

    /// Runs SQL on a second connection, as another process would, and returns each row's columns joined by "|".
    @discardableResult
    private func sql(_ text: String) throws -> [String] {
        if other == nil {
            try #require(sqlite3_open(directory.appendingPathComponent("history.sqlite").path, &other) == SQLITE_OK)
            sqlite3_busy_timeout(other, 5000)
        }
        var rows: [String] = []
        let status = withUnsafeMutablePointer(to: &rows) { rows in
            sqlite3_exec(other, text, { rows, count, values, _ in
                let columns = (0..<Int(count)).map { values?[$0].map { String(cString: $0) } ?? "" }
                rows!.assumingMemoryBound(to: [String].self).pointee.append(columns.joined(separator: "|"))
                return 0
            }, rows, nil)
        }
        try #require(status == SQLITE_OK, "\(String(cString: sqlite3_errmsg(other)))")
        return rows
    }

    private func indexes() throws -> [String] {
        try sql("SELECT name FROM sqlite_master WHERE name IN ('entries_counts', 'sync_unsettled') ORDER BY name")
    }

    private let dropIndexes = "DROP INDEX IF EXISTS entries_counts; DROP INDEX IF EXISTS sync_unsettled;"

    private static func fill(_ store: HistoryStore, _ count: Int, apps: [String]) async throws -> [UUID] {
        var ids: [UUID] = []
        for index in 0..<count {
            ids.append(try await store.insert(HistoryEntry(
                rawText: "words", finalText: "words", targetBundleIdentifier: "app.\(apps[index % apps.count])",
                targetApplicationName: apps[index % apps.count], createdAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(index)),
                audioDuration: Double(index) / 7, starred: index % 5 == 0, processingWarning: index % 3 == 0 ? "Pasted the raw text" : nil)).id)
        }
        return ids
    }

    private func confirm(_ store: HistoryStore, _ id: UUID) async throws {
        let outgoing = try #require(try await store.outgoingRecord(id: id))
        try await store.markSent(id: id, serverFields: Data(repeating: 1, count: 2000), serverCreated: Date(), revision: outgoing.revision)
    }

    @Test(arguments: ["settled", "unsent", "edited", "one app", "empty"])
    func sqliteReadsTheIndexes(mix: String) async throws {
        let store = try HistoryStore(directory: directory)
        try await store.setSyncEnabled(true)
        let ids = try await Self.fill(store, mix == "empty" ? 0 : 60, apps: mix == "one app" ? ["Notes"] : ["Notes", "Mail", ""])
        if mix != "unsent" { for id in ids { try await confirm(store, id) } }
        if mix == "edited" { for id in ids { try await store.setStarred(true, id: id) } }

        func plan(_ query: String) throws -> String { try sql("EXPLAIN QUERY PLAN " + query).joined(separator: "\n") }
        // Nothing here runs ANALYZE, but its statistics must not lose the usual case its indexes either.
        for analyzed in [false, true] {
            if analyzed { try sql("ANALYZE") }
            #expect(try plan(HistoryStore.countsQuery).contains("SCAN entries USING COVERING INDEX entries_counts"))
            #expect(try plan(HistoryStore.unsentDeletionsQuery).contains("SCAN sync USING COVERING INDEX sync_unsettled"))
            let forget = try plan(HistoryStore.forgetOrphans)
            #expect(forget.contains("SCAN sync USING COVERING INDEX") && forget.contains("sqlite_autoindex_entries_1 FOR IN-OPERATOR"))
            let unsent = try plan(HistoryStore.unsentQuery)
            #expect(unsent.contains("sqlite_autoindex_sync_1 FOR IN-OPERATOR"))
            // The same for a page or batch of dictations looks up only those.
            for query in [HistoryStore.unsentAmongQuery, HistoryStore.unsentDeletionsAmongQuery] {
                let among = try plan(query)
                #expect(among.contains("(id=?)") && !among.contains("SCAN entries") && !among.contains("SCAN sync"))
            }
            // With statistics saying every row is unsettled, reading the whole table instead is as good.
            if !analyzed || mix != "edited" { #expect(unsent.contains("SCAN sync USING INDEX sync_unsettled")) }
        }
    }

    @Test func answersAreTheSameWithoutTheIndexes() async throws {
        let store = try HistoryStore(directory: directory)
        try await store.setSyncEnabled(true)
        let ids = try await Self.fill(store, 40, apps: ["Notes", "Mail", ""])
        for id in ids.prefix(30) { try await confirm(store, id) }
        _ = try await store.outgoingRecord(id: ids[31])                     // Its upload has started.
        try await store.setStarred(true, id: ids[1])
        try await store.updateEditObservation(id: ids[2], outcome: .edited, editDistance: 1, maximumEditDistance: 9, editedText: "word")
        try await store.markLocalOnly(id: ids[32])                          // Too big to send.
        try await store.delete(id: ids[3])
        try await store.delete(id: ids[33])

        let counts = try await store.counts(), pending = try await store.pendingChanges()
        #expect(counts.total == 38 && counts.withWarnings == 12)
        #expect(pending.saves == ([39, 38, 37, 36, 35, 34, 31, 30, 2, 1].map { ids[$0] }))
        #expect(Set(pending.deletions) == [ids[3], ids[33]])

        // Asked about some dictations, it answers the same for those, in the same order.
        for asked in [Set(ids), Set(ids.filter { _ in Bool.random() }), [ids[0], UUID()], []] {
            let among = try await store.pendingChanges(among: asked)
            #expect(among.saves == pending.saves.filter(asked.contains))
            #expect(among.deletions == pending.deletions.filter(asked.contains))
        }

        // The build at opening may still be on its way and put them back, once; then ask again.
        var plain: (counts: HistoryCounts, pending: HistoryPendingChanges)
        repeat {
            try sql(dropIndexes)
            plain = (try await store.counts(), try await store.pendingChanges())
        } while try !indexes().isEmpty
        #expect(plain.counts == counts)
        #expect(plain.pending.saves == pending.saves && Set(plain.pending.deletions) == Set(pending.deletions))
    }

    @Test func anOlderHistoryWithDamagedMetadataGetsItsIndexesAndKeepsSaving() async throws {
        let first = try HistoryStore(directory: directory)
        let ids = try await Self.fill(first, 3, apps: ["Notes"])
        try sql(dropIndexes + "INSERT INTO entries VALUES ('damaged', 1, 'a', 'a', 'Notes', 0, NULL, '{\"audioDuration\":')")

        let store = try HistoryStore(directory: directory)
        await store.buildIndexes()
        #expect(try indexes() == ["entries_counts", "sync_unsettled"])
        #expect(try await store.counts().total == 4)
        #expect(try await store.entries(filter: .withWarnings).map(\.id) == [ids[0]])
        // Neither a dictation nor a write SQLite can't read as JSON is refused.
        _ = try await Self.fill(store, 1, apps: ["Notes"])
        try await store.setStarred(true, id: ids[0])
        try await store.delete(id: ids[1])
        try sql("UPDATE entries SET metadata = 'not json' WHERE id = '\(ids[2].uuidString)'; DELETE FROM entries WHERE id = 'damaged'")
        #expect(try await store.counts().total == 3)
        #expect(try sql("PRAGMA integrity_check") == ["ok"])
    }

    @Test func indexesSkippedWhileAnotherProcessWritesAreBuiltLater() async throws {
        let store = try HistoryStore(directory: directory)
        _ = try await Self.fill(store, 3, apps: ["Notes"])
        // Lock History with the indexes gone. The build at opening may put them back in between, once.
        try sql(dropIndexes + "BEGIN IMMEDIATE")
        while try !indexes().isEmpty { try sql("ROLLBACK; " + dropIndexes + "BEGIN IMMEDIATE") }
        await store.buildIndexes()
        #expect(try indexes().isEmpty)
        #expect(try await store.counts().total == 3)

        try sql("COMMIT")
        await store.buildIndexes()
        #expect(try indexes().count == 2)
        _ = try await Self.fill(store, 1, apps: ["Notes"])
        #expect(try await store.counts().total == 4)
    }
}
