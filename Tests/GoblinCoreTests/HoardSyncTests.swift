import Foundation
import Testing
@testable import GoblinCore

struct HoardSyncTests {
    // Fractions of a second, as real finds have: the copy must come back from JSON exactly as it went.
    private func day(_ number: Double) -> Date { Date(timeIntervalSinceReferenceDate: 786_000_000.123456 + number * 86_400) }

    private func copy(_ finds: [String: SyncedHoard.Find], _ numbers: [String: Int] = [:]) -> SyncedHoard {
        var copy = SyncedHoard()
        copy.finds = finds
        copy.numbers = numbers
        return copy
    }

    private func words(_ count: Int) -> HoardStats {
        var stats = HoardStats()
        stats.dictations.words = count
        return stats
    }

    @Test func mergingGivesTheSameHoardInAnyOrderAndNeverTakesAnythingBack() {
        // "future-1" and the "future" shelf stand for a treasure and a shelf only a later build knows.
        let copies = [
            copy(["words-100": .init(date: day(3), before: false), "secret-night": .init(date: day(1), before: false)], ["words": 900, "meetings": 4]),
            copy(["words-100": .init(date: day(2), before: true), "future-1": .init(date: day(5), before: false)], ["words": 1_200, "future": 150]),
            copy(["words-100": .init(date: day(2), before: false), "dictations-1": .init(date: day(0), before: true)], ["meetings": 9]),
        ]
        let orders = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]
        let merged = orders.map { order in order.reduce(SyncedHoard()) { $0.merging(copies[$1]) } }
        #expect(merged.allSatisfy { $0 == merged[0] })
        let all = merged[0]
        // Meeting again changes nothing, whichever side is which.
        for one in copies { #expect(all.merging(one) == all && one.merging(all) == all) }
        #expect(all.merging(all) == all)

        // The earlier find wins, and at the same instant the one from before the Hoard does.
        #expect(all.finds["words-100"] == .init(date: day(2), before: true))
        #expect(all.numbers == ["words": 1_200, "meetings": 9, "future": 150])
        for one in copies {
            for (id, find) in one.finds { #expect(all.finds[id].map { $0.date <= find.date } == true) }
            for (shelf, number) in one.numbers { #expect((all.numbers[shelf] ?? 0) >= number) }
        }
    }

    @Test func whatThisBuildDoesNotKnowSurvivesItsRound() throws {
        let remote = copy(["future-1": .init(date: day(1), before: false)], ["future": 150, "words": 50])
        var ledger = HoardLedger()
        ledger.record(["words-100"], now: day(2))
        let written = ledger.syncRound(remote: try remote.data(), stats: words(120))
        let cloud = try #require(written.flatMap(SyncedHoard.init(data:)))
        #expect(cloud.finds["future-1"] == remote.finds["future-1"])
        #expect(cloud.finds["words-100"]?.date == day(2))
        #expect(cloud.numbers == ["future": 150, "words": 120])
        // Only treasures this build knows are filed here; the rest wait in the copy.
        #expect(Set(ledger.found.keys) == ["words-100"])

        // A copy from a newer gob.lin is neither read nor written over.
        let newer = Data(String(decoding: try remote.data(), as: UTF8.self).replacingOccurrences(of: "\"version\":1", with: "\"version\":2").utf8)
        #expect(SyncedHoard(data: newer) == nil)
        let before = ledger
        let overwritten = ledger.syncRound(remote: newer, stats: words(500))
        #expect(overwritten == nil && ledger == before)
    }

    @Test func aFindFromAnotherDeviceIsNeitherNewNorCelebrated() throws {
        // This device has counted before and has just found Throat Cleared itself.
        var ledger = HoardLedger()
        ledger.record([], now: day(0))
        ledger.record(["words-100"], now: day(3))
        #expect(ledger.pending == ["words-100"] && ledger.unseen == ["words-100"])
        // Another device found it a day earlier, and Night Goblin before that.
        let remote = copy(["words-100": .init(date: day(2), before: false), "secret-night": .init(date: day(1), before: false)])
        _ = ledger.syncRound(remote: try remote.data(), stats: nil)
        #expect(ledger.found["words-100"]?.date == day(2))
        #expect(ledger.found["secret-night"] == HoardLedger.Find(date: day(1), before: false))
        #expect(ledger.unseen.isEmpty && ledger.pending.isEmpty)
        #expect(ledger.celebration(now: day(3)) == nil)

        // What this device found first stays new here, and a later date never replaces an earlier one.
        ledger.record(["dictations-1"], now: day(4))
        _ = ledger.syncRound(remote: try copy(["dictations-1": .init(date: day(5), before: true)]).data(), stats: nil)
        #expect(ledger.found["dictations-1"] == HoardLedger.Find(date: day(4), before: false))
        #expect(ledger.pending == ["dictations-1"])
    }

    @Test func aFreshDeviceStillCountsQuietlyAfterFindsArrive() throws {
        var ledger = HoardLedger()
        _ = ledger.syncRound(remote: try copy(["words-100": .init(date: day(1), before: false)]).data(), stats: nil)
        #expect(!ledger.started && ledger.found["words-100"]?.date == day(1))
        // Its first count files what was already there as found before, and leaves the arrived find's date alone.
        let found = ledger.record(["words-100", "dictations-1"], now: day(6))
        #expect(found.map(\.id) == ["dictations-1"])
        #expect(ledger.found["dictations-1"] == HoardLedger.Find(date: day(6), before: true))
        #expect(ledger.found["words-100"]?.date == day(1))
        #expect(ledger.unseen.isEmpty && ledger.pending.isEmpty)
    }

    @Test func twoDevicesSettleInsteadOfAnsweringEachOtherForever() throws {
        var first = HoardLedger(), second = HoardLedger()
        first.record(["words-100", "secret-night"], now: day(1))
        second.record(["words-100", "dictations-1"], now: day(2))
        var cloud: Data?, writes = 0
        // Each device takes its turn whenever the other has written, as iCloud's change notice makes it.
        for round in 0..<6 {
            let written = round.isMultiple(of: 2) ? first.syncRound(remote: cloud, stats: words(900)) : second.syncRound(remote: cloud, stats: words(1_200))
            if let written { cloud = written; writes += 1 }
        }
        // The first writes, the second adds its own, and that's the end of it.
        #expect(writes == 2)
        #expect(first.found == second.found && first.found.count == 3)
        let settled = try #require(cloud.flatMap(SyncedHoard.init(data:)))
        #expect(settled.finds.count == 3 && settled.numbers["words"] == 1_200)
        #expect(settled.finds["words-100"]?.date == day(1))
        // Nothing to add, nothing written: an empty Hoard doesn't create the copy either.
        var empty = HoardLedger()
        let created = empty.syncRound(remote: nil, stats: HoardStats())
        #expect(created == nil)
    }
}
