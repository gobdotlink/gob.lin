import Foundation
import Testing
@testable import GoblinCore

struct HoardRecordingTests {
    @Test func usableImportsCountOnceAndFormatsNeedDistinctSources() throws {
        var tally = HoardRecordingTally()
        tally.add(key: "empty", usable: false, link: false, format: "talk", silentText: true, keptPicture: true)
        #expect(tally.count == 0)
        #expect(tally.found.isEmpty)
        for format in ["podcast", "interview", "talk", "news"] {
            tally.add(key: "same", usable: true, link: false, format: format, silentText: false, keptPicture: false)
        }
        #expect(tally.count == 1)
        #expect(!tally.found.contains(.cabinet))
        tally.add(key: "same", usable: true, link: false, format: "podcast", silentText: false, keptPicture: false)
        for format in ["interview", "talk", "news"] {
            tally.add(key: format, usable: true, link: true, format: format, silentText: true, keptPicture: true)
        }
        #expect(tally.count == 4)
        #expect(tally.found == [.tapeWire, .silentFilm, .freezeFrame, .cabinet])
        var restored = try JSONDecoder().decode(HoardRecordingTally.self, from: JSONEncoder().encode(tally))
        restored.add(key: "same", usable: true, link: false, format: "podcast", silentText: false, keptPicture: false)
        #expect(restored == tally)
    }

    @Test func formatsEditedOnDistinctImportsCountAndNeverRevokeAFind() {
        var tally = HoardRecordingTally()
        for key in ["a", "b", "c", "d"] {
            tally.add(key: key, usable: true, link: false, format: "podcast", silentText: false, keptPicture: false)
        }
        for (key, format) in [("b", "interview"), ("c", "talk"), ("d", "news")] {
            tally.add(key: key, usable: true, link: false, format: format, silentText: false, keptPicture: false)
        }
        #expect(tally.found.contains(.cabinet))
        tally.add(key: "b", usable: true, link: false, format: "other", silentText: false, keptPicture: false)
        #expect(tally.found.contains(.cabinet))
        #expect(tally.count == 4)
    }

    @Test func untaggedDuplicatesKeepTheLastQualifyingFormat() {
        var tally = HoardRecordingTally()
        tally.add(key: "same", usable: true, link: false, format: "podcast", silentText: false, keptPicture: false)
        for format in [nil, "other", ""] as [String?] {
            tally.add(key: "same", usable: true, link: false, format: format, silentText: false, keptPicture: false)
            #expect(tally.formats["same"] == "podcast")
        }
        tally.add(key: "same", usable: true, link: false, format: "interview", silentText: false, keptPicture: false)
        #expect(tally.formats == ["same": "interview"])
        for format in ["talk", "news"] {
            tally.add(key: format, usable: true, link: false, format: format, silentText: false, keptPicture: false)
        }
        #expect(!tally.found.contains(.cabinet))
        tally.add(key: "fourth", usable: true, link: false, format: "podcast", silentText: false, keptPicture: false)
        #expect(tally.found.contains(.cabinet))
        #expect(tally.count == 4)
    }

    @Test func migrationIsQuietAndOnlyCountsAndFindsSync() throws {
        var ledger = try JSONDecoder().decode(HoardLedger.self, from: Data("{\"started\":true}".utf8))
        #expect(!ledger.recordings.started)
        ledger.recordings.add(key: "local-opaque-key", usable: true, link: false, format: "other", silentText: false, keptPicture: true)
        let stats = HoardStats(recordings: ledger.recordings)
        ledger.record(Hoard.earned(stats), quietly: true)
        #expect(ledger.found["recordings-1"]?.before == true)
        #expect(ledger.pending.isEmpty && ledger.unseen.isEmpty)
        let payload = ledger.syncRound(remote: nil, stats: stats)
        let data = try #require(payload)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(!json.contains("local-opaque-key") && !json.contains(ledger.recordings.salt))
        #expect(SyncedHoard(data: data)?.numbers["recordings"] == 1)
        ledger.recordings.add(key: "later", usable: true, link: true, format: nil, silentText: false, keptPicture: false)
        ledger.record(Hoard.earned(HoardStats(recordings: ledger.recordings)))
        #expect(ledger.unseen.contains("secret-tapewire"))
        #expect(ledger.found["secret-tapewire"]?.before == false)
    }
}
