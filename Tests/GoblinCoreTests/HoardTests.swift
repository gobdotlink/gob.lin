import Foundation
import SQLite3
import Testing
@testable import GoblinCore

struct HoardTests {
    private let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }

    private func add(_ tally: inout HoardTally, _ when: String, words: Int = 3, app: String? = nil, device: String? = nil,
                     tone: String? = "formal", text: String? = nil, seconds: Double? = nil, id: String? = nil, offline: Bool = false) {
        tally.add(date: date(when), words: words, duration: seconds, application: app, device: id, deviceKind: device,
                  offline: offline, tone: tone, text: text, calendar: utc)
    }

    // MARK: Catalogue

    @Test func catalogueIDsAreUniqueAndShelvesAreOrdered() {
        let ids = Hoard.treasures.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(Hoard.treasures.count == 117)
        for shelf in HoardShelf.allCases where shelf != .secrets {
            let rungs = Hoard.shelf(shelf)
            #expect(!rungs.isEmpty)
            #expect(rungs.compactMap(\.threshold) == rungs.compactMap(\.threshold).sorted())
            #expect(rungs.first?.material == .wood && rungs.last?.material == .goblinite)
        }
        #expect(Set(Hoard.shelf(.secrets).compactMap(\.secret)) == Set(HoardSecret.allCases))
        #expect(Hoard.shelf(.secrets).allSatisfy { $0.material == .amethyst })
        #expect(Hoard.treasure("words-100000")?.name == "Doorstop")
    }

    @Test func requirementsReadInTheirShelfsUnits() {
        #expect(HoardShelf.words.phrase(100_000) == "\(100_000.formatted()) words")
        #expect(HoardShelf.talk.phrase(10) == "10 minutes")
        #expect(HoardShelf.talk.phrase(60) == "1 hour")
        #expect(HoardShelf.talk.phrase(600) == "10 hours")
        #expect(HoardShelf.talk.phrase(119) == "1 hour 59 minutes")
        #expect(HoardShelf.talk.phrase(121) == "2 hours 1 minute")
        #expect(HoardShelf.dictations.phrase(1) == "1 dictation")
        #expect(HoardShelf.streak.phrase(3) == "3 days in a row")
        #expect(HoardShelf.phone.phrase(1) == "1 iPhone word" && HoardShelf.phone.phrase(1_000) == "\(1_000.formatted()) iPhone words")
    }

    // MARK: Reaching thresholds

    @Test func treasuresArriveAtTheirThresholds() {
        var stats = HoardStats()
        stats.dictations.words = 1_000
        stats.dictations.dictations = 10
        stats.meetings.add(id: "a", seconds: 3_600, voices: 2, marks: 1)
        stats.people = 4
        let earned = Hoard.earned(stats, now: date("2026-11-27T12:00:00Z"), calendar: utc)
        #expect(earned.isSuperset(of: ["words-100", "words-1000", "dictations-1", "dictations-10", "meetings-1", "meetingTime-1",
                                       "people-1", "marks-1"]))
        #expect(!earned.contains("words-5000") && !earned.contains("dictations-50") && !earned.contains("people-5"))
    }

    @Test func typingSavedAndTalkUseRecordedAudio() {
        var tally = HoardTally()
        // 4,800 words at 40 wpm is two hours of typing; an hour of talking leaves one saved.
        add(&tally, "2026-11-27T10:00:00Z", words: 4_800, seconds: 3_600)
        add(&tally, "2026-11-27T11:00:00Z", words: 50)
        let stats = HoardStats(dictations: tally)
        #expect(stats.value(.saved, calendar: utc) == 1)
        #expect(stats.value(.talk, calendar: utc) == 60)
        #expect(stats.value(.words, calendar: utc) == 4_850)
    }

    @Test func emptyDictationsCountForNothing() {
        var tally = HoardTally()
        add(&tally, "2026-11-27T03:00:00Z", words: 0)
        #expect(tally.dictations == 0 && tally.found.isEmpty && tally.days.isEmpty)
    }

    @Test func streaksAndBiggestDayComeFromDays() {
        var tally = HoardTally()
        for day in ["2026-11-01", "2026-11-02", "2026-11-03", "2026-11-05", "2026-11-05"] { add(&tally, day + "T12:00:00Z", words: 400) }
        #expect(tally.longestStreak(calendar: utc) == 3)
        #expect(tally.biggestDay == 800)
        // Across a month boundary.
        var turn = HoardTally()
        for day in ["2026-10-30", "2026-10-31", "2026-11-01"] { add(&turn, day + "T12:00:00Z") }
        #expect(turn.longestStreak(calendar: utc) == 3)
    }

    // MARK: Secrets

    @Test func secretsFromOneDictation() {
        var tally = HoardTally()
        add(&tally, "2026-11-27T02:30:00Z")
        add(&tally, "2026-11-27T05:59:00Z")
        add(&tally, "2026-11-27T12:00:00Z", words: 500)
        add(&tally, "2026-11-27T13:00:00Z", device: HistoryDevice.iPhone)
        add(&tally, "2027-01-01T13:00:00Z")
        add(&tally, "2026-10-31T13:00:00Z", text: "Ha-ha-ha, very funny")
        #expect(tally.found == [.night, .early, .monologue, .pocket, .newYear, .halloween, .cackle])
    }

    @Test func iPhoneSecretsNeedAnIPhone() {
        var tally = HoardTally()
        // A Mac finds none of them, and neither does an iPhone just outside each edge.
        add(&tally, "2026-11-27T23:30:00Z", words: 200, device: HistoryDevice.mac, offline: true)
        add(&tally, "2026-11-28T22:59:00Z", words: 199, device: HistoryDevice.iPhone)
        add(&tally, "2026-11-29T01:00:00Z", device: HistoryDevice.iPhone)
        #expect(tally.found == [.pocket] && tally.phoneWords == 202 && tally.words == 402)
        add(&tally, "2026-11-30T23:00:00Z", words: 200, device: HistoryDevice.iPhone)
        #expect(tally.found == [.pocket, .thumbsFree, .pillowTalk])
        var late = HoardTally()
        add(&late, "2026-12-01T00:59:00Z", device: HistoryDevice.iPhone, offline: true)
        #expect(late.found == [.pocket, .pillowTalk, .offGrid])
    }

    @Test func tagTeamNeedsOneDayAndAHordeThreeDevices() {
        var tally = HoardTally()
        add(&tally, "2026-11-27T09:00:00Z", device: HistoryDevice.mac, id: "mac")
        add(&tally, "2026-11-28T09:00:00Z", device: HistoryDevice.iPhone, id: "phone")
        add(&tally, "2026-11-28T10:00:00Z", device: HistoryDevice.iPhone, id: "phone")
        // A dictation that names no device isn't a third one.
        add(&tally, "2026-11-28T11:00:00Z", id: HistorySync.unknownDevice)
        #expect(tally.devices == ["mac", "phone"] && !tally.found.contains(.tagTeam) && !tally.found.contains(.horde))
        // Another Mac's dictation from the iPhone's day, synced in late.
        add(&tally, "2026-11-29T09:00:00Z", device: HistoryDevice.mac, id: "mac")
        add(&tally, "2026-11-28T20:00:00Z", device: HistoryDevice.mac, id: "studio")
        #expect(tally.found.isSuperset(of: [.tagTeam, .horde]))
        // An iPhone's take that syncs in after more than a week of other days still finds the Mac's from its day,
        // and the days aren't kept once it has.
        var late = HoardTally()
        for day in 1...10 { add(&late, "2026-11-\(day < 10 ? "0" : "")\(day)T09:00:00Z", device: HistoryDevice.mac, id: "mac") }
        #expect(late.dayKinds.count == 10)
        add(&late, "2026-11-01T20:00:00Z", device: HistoryDevice.iPhone, id: "phone")
        #expect(late.found.contains(.tagTeam) && late.dayKinds.isEmpty)
    }

    @Test func laughterNeedsThreeHas() {
        #expect(HoardTally.laughs("ha ha ha"))
        #expect(HoardTally.laughs("HAHAHAHA that was good"))
        #expect(HoardTally.laughs("well, ha, ha, ha."))
        #expect(!HoardTally.laughs("haha"))
        #expect(!HoardTally.laughs("the hat had a handle"))
        #expect(!HoardTally.laughs("hahahaha2"))
    }

    @Test func secretsFromADay() {
        var tally = HoardTally()
        for app in 0..<9 { add(&tally, "2026-11-27T12:00:00Z", app: "app.\(app)") }
        #expect(!tally.found.contains(.juggler) && !tally.found.contains(.split))
        add(&tally, "2026-11-27T12:00:00Z", app: "app.9", tone: "casual")
        #expect(tally.found.isSuperset(of: [.juggler, .split]))
        // Ten apps over two days isn't juggling.
        var spread = HoardTally()
        for app in 0..<10 { add(&spread, app < 5 ? "2026-11-26T12:00:00Z" : "2026-11-27T12:00:00Z", app: "app.\(app)") }
        #expect(!spread.found.contains(.juggler) && spread.applications.count == 10)
    }

    @Test func swarmNeedsTenInsideTenMinutes() {
        var tally = HoardTally()
        for minute in 0..<9 { add(&tally, String(format: "2026-11-27T12:%02d:00Z", minute)) }
        add(&tally, "2026-11-27T12:10:01Z")
        #expect(!tally.found.contains(.swarm))
        // One arriving late, out of order, fills the window.
        add(&tally, "2026-11-27T12:09:30Z")
        #expect(tally.found.contains(.swarm))
    }

    @Test func lateDaysKeepTheirAppsAndTones() {
        var tally = HoardTally()
        // Weeks of recent dictations, then an older busy day synced in late.
        for day in 1...28 { add(&tally, String(format: "2026-11-%02dT12:00:00Z", day), app: "app.recent") }
        // Ten apps an hour apart on one old day: Juggler and, with a second tone, Split Personality, but no swarm.
        for app in 0..<10 { add(&tally, String(format: "2026-10-01T%02d:00:00Z", 8 + app), app: "app.\(app)", tone: app == 0 ? "casual" : "formal") }
        #expect(tally.found.isSuperset(of: [.juggler, .split]) && !tally.found.contains(.swarm))
    }

    @Test func switchingCalendarsKeepsAStreak() {
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = utc.timeZone
        var tally = HoardTally()
        add(&tally, "2026-11-25T12:00:00Z")
        tally.add(date: date("2026-11-26T12:00:00Z"), words: 1, duration: nil, application: nil, deviceKind: nil, tone: nil, text: nil, calendar: buddhist)
        add(&tally, "2026-12-31T12:00:00Z")
        tally.add(date: date("2027-01-01T12:00:00Z"), words: 1, duration: nil, application: nil, deviceKind: nil, tone: nil, text: nil, calendar: buddhist)
        #expect(tally.longestStreak(calendar: buddhist) == 2 && tally.longestStreak(calendar: utc) == 2)
        #expect(tally.found.contains(.newYear))
    }

    @Test func recordsFromOtherBuildsStillRead() throws {
        let ledger = try JSONDecoder().decode(HoardLedger.self, from: Data(#"{"found":{},"noticed":["lurker","someday"]}"#.utf8))
        #expect(ledger.noticed == [.lurker] && !ledger.started && ledger.legacyWords == 0)
        let tally = try JSONDecoder().decode(HoardTally.self, from: Data(#"{"words":12,"found":["night","someday"]}"#.utf8))
        #expect(tally.words == 12 && tally.found == [.night])
        // Only a tally from before devices were counted asks History to count them.
        #expect(try !tally.countsDevices && JSONDecoder().decode(HoardTally.self, from: JSONEncoder().encode(HoardTally())).countsDevices)
        var round = HoardLedger()
        round.record(["words-100"])
        #expect(try JSONDecoder().decode(HoardLedger.self, from: JSONEncoder().encode(round)) == round)
    }

    @Test func weekendWeekAndAnniversary() {
        var tally = HoardTally()
        add(&tally, "2026-11-21T12:00:00Z") // Saturday
        #expect(!HoardStats(dictations: tally).secrets(now: date("2026-11-27T12:00:00Z"), calendar: utc).contains(.weekend))
        add(&tally, "2026-11-22T12:00:00Z") // Sunday
        for day in 23...26 { add(&tally, "2026-11-\(day)T12:00:00Z") } // Monday to Thursday
        var stats = HoardStats(dictations: tally)
        #expect(stats.secrets(now: date("2026-11-27T12:00:00Z"), calendar: utc).contains(.weekend))
        #expect(!stats.secrets(now: date("2026-11-27T12:00:00Z"), calendar: utc).contains(.fullWeek))
        stats.dictations.add(date: date("2026-11-27T12:00:00Z"), words: 1, duration: nil, application: nil, deviceKind: nil, tone: nil, text: nil, calendar: utc)
        #expect(stats.secrets(now: date("2026-11-27T12:00:00Z"), calendar: utc).contains(.fullWeek))
        #expect(!stats.secrets(now: date("2027-11-20T12:00:00Z"), calendar: utc).contains(.anniversary))
        // A lunar year is shorter; the anniversary still waits for the Gregorian one.
        var islamic = Calendar(identifier: .islamicUmmAlQura)
        islamic.timeZone = utc.timeZone
        #expect(!stats.secrets(now: date("2027-11-12T12:00:00Z"), calendar: islamic).contains(.anniversary))
        #expect(stats.secrets(now: date("2027-11-21T12:00:00Z"), calendar: utc).contains(.anniversary))
    }

    @Test func meetingsCountOnce() {
        var meetings = HoardMeetingTally()
        let added = meetings.add(id: "a", seconds: 7_300, voices: 5, marks: 3)
        let again = meetings.add(id: "a", seconds: 7_300, voices: 5, marks: 3)
        #expect(added && !again)
        #expect(meetings.count == 1 && meetings.marks == 3 && meetings.seconds == 7_300)
        #expect(meetings.found == [.marathon, .feast])
    }

    // MARK: Ledger

    @Test func firstCountFilesEverythingQuietly() {
        var ledger = HoardLedger()
        let now = date("2026-11-27T12:00:00Z")
        let first = ledger.record(["words-100", "words-1000"], now: now)
        #expect(first.count == 2 && ledger.found["words-100"]?.before == true)
        #expect(ledger.unseen.isEmpty && ledger.pending.isEmpty)
        let celebrated = ledger.celebration(now: now, calendar: utc)
        #expect(celebrated == nil)
        let later = ledger.record(["words-100", "words-1000", "words-5000"], now: now)
        #expect(later.map(\.id) == ["words-5000"])
        #expect(ledger.unseen == ["words-5000"] && ledger.found["words-5000"]?.before == false)
    }

    @Test func treasuresAreNeverTakenBack() {
        var ledger = HoardLedger()
        ledger.record(["words-100", "words-1000"])
        ledger.record([])
        #expect(Set(ledger.found.keys) == ["words-100", "words-1000"])
    }

    @Test func celebrationsAreLimitedPerCalendarDayAndExpire() {
        var ledger = HoardLedger()
        ledger.record([])
        let morning = date("2026-11-27T09:00:00Z")
        ledger.record(["words-100", "words-100000", "secret-night"], now: morning)
        let first = ledger.celebration(now: morning, calendar: utc)
        let evening = ledger.celebration(now: date("2026-11-27T22:00:00Z"), calendar: utc)
        let tomorrow = ledger.celebration(now: date("2026-11-28T08:00:00Z"), calendar: utc)
        // A find more than three days old stays in the Hoard without a celebration.
        let stale = ledger.celebration(now: date("2026-12-05T08:00:00Z"), calendar: utc)
        #expect(first?.id == "secret-night" && evening == nil && tomorrow?.id == "words-100000" && stale == nil)
        #expect(ledger.pending.isEmpty && ledger.unseen.count == 3)
    }

    // MARK: History

    @Test func historyCountsEachDictationOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hoard-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        let early = HistoryEntry(rawText: "", finalText: "one two three", targetBundleIdentifier: "app.mail", targetApplicationName: "Mail",
                                 createdAt: date("2026-11-26T12:00:00Z"), audioDuration: 2)
        _ = try await store.insert(early)
        _ = try await store.insert(HistoryEntry(rawText: "", finalText: "four five", targetApplicationName: "Notes",
                                                createdAt: date("2026-11-27T12:00:00Z")))
        let first = try await store.hoardTally(calendar: utc)
        #expect(first.first && first.tally.words == 5 && first.tally.dictations == 2)
        #expect(first.tally.applications == ["app.mail", "Notes"] && first.tally.audioSeconds == 2)
        let again = try await store.hoardTally(calendar: utc)
        #expect(!again.first && again.tally == first.tally)
        // Deleting keeps what was counted; a new dictation adds to it.
        try await store.delete(id: early.id)
        _ = try await store.insert(HistoryEntry(rawText: "", finalText: "six", createdAt: date("2026-11-27T13:00:00Z")))
        let after = try await store.hoardTally(calendar: utc)
        #expect(after.tally.words == 6 && after.tally.dictations == 3)
        // Delete All doesn't either.
        try await store.deleteAll()
        #expect(try await store.hoardTally(calendar: utc).tally.words == 6)
    }

    @Test func savedDictationsCountBeforeTheyCanGo() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hoard-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        _ = try await store.hoardTally(calendar: utc)
        let entry = HistoryEntry(rawText: "", finalText: "gone before the count", createdAt: date("2026-11-27T12:00:00Z"))
        _ = try await store.insert(entry)
        try await store.delete(id: entry.id)
        #expect(try await store.hoardTally(calendar: utc).tally.words == 4)
    }

    @Test func retentionPreservesCountedDictations() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hoard-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        _ = try await store.hoardTally(calendar: utc)
        // Keep 0 removes the dictation right after it's saved and counted; what was counted stays, and laughter counts from
        // what was heard.
        _ = try await store.insert(HistoryEntry(rawText: "ha ha ha that's good", finalText: "That's good.", createdAt: date("2026-11-27T12:00:00Z")))
        #expect(try await store.applyRetention(HistoryRetention(maximumUnstarredCount: 0)) == 1)
        let tally = try await store.hoardTally(calendar: utc).tally
        #expect(tally.dictations == 1 && tally.words == 2 && tally.found.contains(.cackle))
    }

    @Test func devicesOfCountedDictationsAreCountedOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hoard-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        try await store.saveDevice(id: "phone", kind: HistoryDevice.iPhone, name: "iPhone")
        func phone(_ text: String, _ when: String, offline: Bool? = nil) -> HistoryEntry {
            var entry = HistoryEntry(rawText: "", finalText: text, createdAt: date(when), offline: offline)
            entry.device = "phone"
            return entry
        }
        _ = try await store.insert(HistoryEntry(rawText: "", finalText: "one two three", createdAt: date("2026-11-27T12:00:00Z")))
        _ = try await store.insert(phone(Array(repeating: "word", count: 200).joined(separator: " "), "2026-11-27T23:30:00Z", offline: true))
        // A fresh install counts devices as it goes.
        let fresh = try await store.hoardTally(calendar: utc).tally
        #expect(fresh.phoneWords == 200 && fresh.devices == [store.deviceID, "phone"])
        #expect(fresh.found == [.pocket, .tagTeam, .thumbsFree, .pillowTalk, .offGrid])

        // The same History as a build from before devices left it: both dictations counted, none of their devices.
        var database: OpaquePointer?
        let opened = sqlite3_open(directory.appendingPathComponent("history.sqlite").path, &database)
        let rewritten = sqlite3_exec(database, #"UPDATE meta SET value = '{"words":203,"dictations":2,"found":["pocket"]}' WHERE key = 'hoard.tally'"#, nil, nil, nil)
        sqlite3_close(database)
        #expect(opened == SQLITE_OK && rewritten == SQLITE_OK)
        // Saving counts before the Hoard asks, in this Mac's time zone, so only what no time zone changes is checked.
        _ = try await store.insert(phone("four five", "2026-11-28T12:00:00Z"))
        let caught = try await store.hoardTally(calendar: utc).tally
        #expect(caught.words == 205 && caught.dictations == 3 && caught.phoneWords == 202 && caught.devices == fresh.devices)
        #expect(caught.found.isSuperset(of: [.thumbsFree, .offGrid]) && caught.countsDevices)
        #expect(try await store.hoardTally(calendar: utc).tally == caught)
        _ = try await store.insert(phone("six", "2026-11-28T13:00:00Z"))
        #expect(try await store.hoardTally(calendar: utc).tally.phoneWords == 203)
    }
}
