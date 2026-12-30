import Foundation
import NaturalLanguage
import Testing
@testable import GoblinCore

struct HistoryInsightsTests {
    private func calendar(_ zone: String = "UTC", firstWeekday: Int = 2) -> Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: zone)!
        value.firstWeekday = firstWeekday
        value.minimumDaysInFirstWeek = 4
        return value
    }

    private func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("insights-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func recentWindowPreservesWeekAndChartTotals() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        let now = date("2026-10-14T12:00:00Z"), firstChartDay = date("2026-10-08T00:00:00Z")
        for (timestamp, text) in [("2026-10-07T23:59:59Z", "outside"),
                                  ("2026-10-08T00:00:00Z", "chart starts"),
                                  ("2026-10-11T12:00:00Z", "previous week"),
                                  ("2026-10-14T12:00:00Z", "current week words")] {
            _ = try await store.insert(HistoryEntry(rawText: "", finalText: text, createdAt: date(timestamp)))
        }
        let all = try await store.insights(now: now, week: now, calendar: calendar())
        let recent = try await store.insights(now: now, week: now, calendar: calendar(), since: firstChartDay)
        #expect(all.entryCount == 4 && all.totalWords == 8)
        #expect(recent.entryCount == 3 && recent.totalWords == 7)
        #expect(recent.todayWords == all.todayWords && recent.weekWords == all.weekWords)
        #expect(recent.days.map(\.words) == all.days.map(\.words))
        #expect(recent.days.first?.words == 2 && recent.weekWords == 3)
    }

    @Test func retainedWordsAndWeightedAudioSpeedUseAllPages() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        let now = date("2026-10-14T12:00:00Z")
        for _ in 0..<2105 {
            _ = try await store.insert(HistoryEntry(rawText: "raw is different", finalText: "one", createdAt: now, audioDuration: 1))
        }
        let old = HistoryEntry(rawText: "raw", finalText: "two\tfinal\nwords", targetBundleIdentifier: "app.editor", targetApplicationName: "Editor",
                               createdAt: date("2026-10-13T12:00:00Z"), audioDuration: 9, starred: true)
        _ = try await store.insert(old)
        _ = try await store.insert(HistoryEntry(rawText: "", finalText: "untimed words", createdAt: now))
        _ = try await store.insert(HistoryEntry(rawText: "", finalText: "", createdAt: now, audioDuration: 1000))
        _ = try await store.insert(HistoryEntry(rawText: "", finalText: "future", createdAt: now.addingTimeInterval(1), audioDuration: 1))
        let snapshot = try await store.insights(now: now, week: now, calendar: calendar())
        #expect(snapshot.entryCount == 2108 && snapshot.totalWords == 2110)
        #expect(snapshot.todayWords == 2107 && snapshot.weekWords == 2110)
        #expect(snapshot.timedEntryCount == 2106 && snapshot.timedWords == 2108 && snapshot.audioSeconds == 2114)
        #expect(abs(snapshot.wordsPerMinute! - 59.8297067) < 0.0001)
        #expect(snapshot.applications.map(\.words).reduce(0, +) == 2110)
        #expect(snapshot.week[2].words == 2107 && snapshot.week.reduce(0) { $0 + $1.words } == 2110)
        #expect(snapshot.weekTimedWords == 2108 && snapshot.weekAudioSeconds == 2114)
        #expect(snapshot.currentStreak == 2 && snapshot.longestStreak == 2)
        #expect(try await store.entries(limit: 2000).count == 2000)
        _ = try await store.applyRetention(HistoryRetention(maximumUnstarredCount: 0), now: now)
        let retained = try await store.insights(now: now, week: now, calendar: calendar())
        #expect(retained.entryCount == 1 && retained.totalWords == 3 && retained.currentStreak == 1)
        #expect(retained.applications.first?.name == "Editor")
        try await store.delete(id: old.id)
        let empty = try await store.insights(now: now, week: now, calendar: calendar())
        #expect(empty.totalWords == 0 && empty.entryCount == 0 && empty.wordsPerMinute == nil)
        #expect(empty.currentStreak == 0 && empty.longestStreak == 0 && empty.applications.isEmpty)
        #expect(empty.days.count == 7 && empty.week.count == 7 && empty.week.allSatisfy { $0.hours.count == 24 })
    }

    @Test func unavailableDurationsAndApplicationIdentity() {
        let now = date("2026-10-14T12:00:00Z")
        var aggregate = HistoryInsightsAccumulator(now: now, week: now, calendar: calendar())
        for duration in [nil, 0, -1, Double.nan, Double.infinity] as [Double?] {
            aggregate.add(date: now, words: 2, duration: duration, bundle: nil, name: "  ")
        }
        aggregate.add(date: now, words: 4, duration: 2, bundle: "app.editor", name: "Editor")
        aggregate.add(date: now, words: 2, duration: 1, bundle: "app.editor", name: "Renamed editor")
        aggregate.add(date: now, words: 1, duration: nil, bundle: "another.editor", name: "Editor")
        aggregate.add(date: now, words: 1, duration: nil, bundle: nil, name: "Editor")
        let result = aggregate.finish()
        #expect(result.totalWords == 18 && result.wordsPerMinute == 120)
        #expect(result.timedEntryCount == 2 && result.audioSeconds == 3)
        #expect(result.applications.count == 4)
        #expect(result.applications.first?.name == "Unknown app" && result.applications.first?.words == 10)
        #expect(result.applications.first(where: { $0.id == "bundle:app.editor" })?.words == 6)
        #expect(result.applications.first(where: { $0.id == "bundle:app.editor" })?.bundleIdentifier == "app.editor")
    }

    @Test func localMidnightCalendarWeekAndStreakGaps() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        let now = date("2027-01-04T08:30:00Z") // Monday, 00:30 in Los Angeles.
        for timestamp in ["2026-12-28T20:00:00Z", "2026-12-29T20:00:00Z", "2026-12-30T20:00:00Z",
                          "2027-01-03T20:00:00Z", "2027-01-04T07:59:00Z", "2027-01-04T08:00:00Z"] {
            _ = try await store.insert(HistoryEntry(rawText: "", finalText: "one", createdAt: date(timestamp), audioDuration: 1))
        }
        let local = try await store.insights(now: now, week: now, calendar: calendar("America/Los_Angeles"))
        #expect(local.todayWords == 1 && local.weekWords == 1 && local.currentStreak == 2 && local.longestStreak == 3)
        let sundayWeek = try await store.insights(now: now, week: now, calendar: calendar("America/Los_Angeles", firstWeekday: 1))
        #expect(sundayWeek.weekWords == 3)
        let utc = try await store.insights(now: now, week: now, calendar: calendar())
        #expect(utc.todayWords == 2 && utc.weekWords == 2)
        let yesterday = try await store.insights(now: date("2027-01-05T08:30:00Z"), week: now, calendar: calendar("America/Los_Angeles"))
        #expect(yesterday.currentStreak == 2)
        let broken = try await store.insights(now: date("2027-01-06T08:30:00Z"), week: now, calendar: calendar("America/Los_Angeles"))
        #expect(broken.currentStreak == 0 && broken.longestStreak == 3)
    }

    @Test func skippedMidnightKeepsChartsAndStreaksOnCalendarDates() {
        let cal = calendar("America/Santiago")
        let days = ["2026-09-05T18:00:00Z", "2026-09-06T18:00:00Z", "2026-09-07T18:00:00Z"].map(date)
        for (now, activity, streak) in [(days[2], days, 3), (days[1], Array(days.prefix(2)), 2), (days[1], [days[0]], 1)] {
            var aggregate = HistoryInsightsAccumulator(now: now, week: now, calendar: cal)
            for day in activity { aggregate.add(date: day, words: 1, duration: 1, bundle: nil, name: nil) }
            let result = aggregate.finish()
            #expect(result.currentStreak == streak && result.longestStreak == streak)
            #expect(result.totalWords == activity.count && result.days.reduce(0) { $0 + $1.words } == activity.count)
            #expect(result.days.allSatisfy { $0.date == cal.startOfDay(for: $0.date) })
        }
    }

    @Test func daylightSavingWeekBucketsByHourOfDay() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        // Both 01:30s on the fall-back Sunday, then Monday of the next week.
        for timestamp in ["2026-10-31T18:00:00Z", "2026-11-01T08:30:00Z", "2026-11-01T09:30:00Z", "2026-11-02T18:00:00Z"] {
            _ = try await store.insert(HistoryEntry(rawText: "", finalText: "one", createdAt: date(timestamp), audioDuration: 1))
        }
        let cal = calendar("America/Los_Angeles")
        let fall = try await store.insights(now: date("2026-11-02T20:00:00Z"), week: date("2026-11-01T20:00:00Z"), calendar: cal)
        #expect(fall.week.count == 7 && fall.week.allSatisfy { $0.hours.count == 24 })
        #expect(fall.week[6].hours[1] == 2 && fall.week[5].hours[11] == 1)
        #expect(fall.week.reduce(0) { $0 + $1.words } == 3)
        #expect(fall.currentStreak == 3 && fall.firstEntryDate == date("2026-10-31T18:00:00Z"))
        let spring = try await store.insights(now: date("2026-11-02T20:00:00Z"), week: date("2026-03-08T20:00:00Z"), calendar: cal)
        #expect(spring.week.count == 7 && spring.week.allSatisfy { $0.words == 0 })
        _ = try await store.insert(HistoryEntry(rawText: "", finalText: "half hour shift", createdAt: date("2026-10-03T16:15:00Z")))
        let halfHour = try await store.insights(now: date("2026-11-02T20:00:00Z"), week: date("2026-10-04T00:00:00Z"), calendar: calendar("Australia/Lord_Howe"))
        #expect(halfHour.week.allSatisfy { $0.hours.count == 24 } && halfHour.week.reduce(0) { $0 + $1.words } == 3)
    }

    @Test func spokenWordsCountNounsByDictionaryForm() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        let now = date("2026-10-14T12:00:00Z") // Wednesday; the week starts Monday the 12th.
        for (timestamp, text) in [("2026-10-14T11:00:00Z", "The charts look great and the chart is done."),
                                  ("2026-10-12T09:00:00Z", "The goblin made two charts in Dia."),
                                  ("2026-10-11T09:00:00Z", "Last week's chart"),
                                  ("2026-10-13T09:00:00Z", "我买了一本书。"),
                                  ("2026-10-13T10:00:00Z", "本と車が好きです。"),
                                  ("2026-10-14T13:00:00Z", "Future chart")] {
            _ = try await store.insert(HistoryEntry(rawText: "", finalText: text, createdAt: date(timestamp)))
        }
        let cloud = try await store.spokenWords(now: now, calendar: calendar())
        let today = try await store.spokenWords(now: now, calendar: calendar(), period: .today)
        let allTime = try await store.spokenWords(now: now, calendar: calendar(), period: .allTime)
        #expect(cloud.entryCount == 4 && today.entryCount == 1 && allTime.entryCount == 5)
        #expect(cloud.words.first == InsightWord(word: "chart", count: 3) && cloud.words.contains(InsightWord(word: "goblin", count: 1)))
        #expect(today.words.first == InsightWord(word: "chart", count: 2))
        #expect(allTime.words.first == InsightWord(word: "chart", count: 4))
        #expect(!cloud.words.contains { ["the", "and", "be", "is", "look", "great", "make", "made", "two"].contains($0.word) })
        #expect(cloud.words.allSatisfy { !$0.word.hasSuffix(".") })
        // A one-character Chinese noun counts; Japanese particles, which the tagger cannot classify, do not.
        #expect(cloud.words.contains { $0.word == "书" } && !cloud.words.contains { ["と", "が", "は"].contains($0.word) })
        // Japanese has no word classes, so its words count without them; the wait for its answer stops.
        #expect(await SpokenWordCounter.classified([.english, .japanese]) == [.english])
        // Each paragraph goes by its own language: the English one's nouns, and every Japanese word.
        let counter = SpokenWordCounter(classified: [.english])
        #expect(counter.nouns(in: "本と車が好きです。\nThe charts look great.").sorted() == ["chart", "です", "好き", "本", "車"])
    }

    /// The counter reads one text after another with the same taggers, so nothing may carry over from the last one.
    @Test func eachTextCountsAsIfItWereAlone() async throws {
        let texts = ["The charts look great.", "Der Zug fährt morgen früh vom Bahnhof ab.", "本と車が好きです。", "", "The goblin made two charts in Dia.",
                     "👩‍👩‍👧 🚆", "Le jardin est derrière la maison.\n请把会议记录发给图书馆的老师。", "x", "let x = foo.bar(baz: 3)",
                     "Поезд отправляется завтра утром.", "a\u{0}b", "القطار يغادر صباح الغد", String(repeating: "The train left the station. ", count: 500), "Train"]
        let together = try await SpokenWordCounter.counts(in: texts + texts.reversed())
        var alone: [String: Int] = [:]
        for text in texts + texts.reversed() {
            for (word, count) in try await SpokenWordCounter.counts(in: [text]) { alone[word, default: 0] += count }
        }
        #expect(together == alone)
        #expect(together["chart"] == 4 && together["station"] == 1000)
        #expect(try await SpokenWordCounter.counts(in: []).isEmpty)
    }

    @Test func aCancelledWordCountStopsWithoutAnAnswer() async {
        let texts = Array(repeating: "The goblin made two charts.", count: 100)
        let count = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await SpokenWordCounter.counts(in: texts)
        }
        await #expect(throws: CancellationError.self) { try await count.value }
    }

    @Test func selectedPeriodsKeepAppSharesAndCloudWithinTheSameDates() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        let now = date("2026-11-04T12:00:00Z")
        let cal = calendar("America/Los_Angeles")
        for (timestamp, words, app) in [("2026-11-02T07:59:59Z", 4, "Old app"),
                                       ("2026-11-02T08:00:00Z", 2, "Editor"),
                                       ("2026-11-04T07:59:59Z", 1, "Editor"),
                                       ("2026-11-04T08:00:00Z", 3, "Mail"),
                                       ("2026-11-04T12:00:00Z", 1, ""),
                                       ("2026-11-04T12:00:01Z", 9, "Future app")] {
            _ = try await store.insert(HistoryEntry(rawText: "", finalText: Array(repeating: "chart", count: words).joined(separator: " "),
                                                    targetApplicationName: app, createdAt: date(timestamp)))
        }
        for (period, total, entries, appWords) in [
            (InsightPeriod.today, 4, 2, ["Mail": 3, "Unknown app": 1]),
            (.week, 7, 4, ["Editor": 3, "Mail": 3, "Unknown app": 1]),
            (.allTime, 11, 5, ["Old app": 4, "Editor": 3, "Mail": 3, "Unknown app": 1])
        ] {
            let data = try await store.insights(now: now, week: now, calendar: cal, since: period.start(now: now, calendar: cal))
            let cloud = try await store.spokenWords(now: now, calendar: cal, period: period)
            #expect(data.totalWords == total && data.entryCount == entries)
            #expect(Dictionary(uniqueKeysWithValues: data.applications.map { ($0.name, $0.words) }) == appWords)
            #expect(data.applications.reduce(0) { $0 + $1.words } == data.totalWords)
            #expect(cloud.entryCount == entries && cloud.words == [InsightWord(word: "chart", count: total)])
        }
        let tomorrow = date("2026-11-05T12:00:00Z")
        let empty = try await store.insights(now: tomorrow, week: tomorrow, calendar: cal,
                                             since: InsightPeriod.today.start(now: tomorrow, calendar: cal))
        let emptyCloud = try await store.spokenWords(now: tomorrow, calendar: cal, period: .today)
        #expect(empty.totalWords == 0 && empty.applications.isEmpty)
        #expect(emptyCloud.entryCount == 0 && emptyCloud.words.isEmpty)
    }

    @Test func devicesAndTheIPhoneRowShareThePeriodsWords() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try HistoryStore(directory: directory)
        let now = date("2026-10-14T12:00:00Z")
        let phone = UUID().uuidString, reinstalledPhone = UUID().uuidString, studio = UUID().uuidString
        try await store.saveDevice(id: phone, kind: HistoryDevice.iPhone, name: "iPhone")
        try await store.saveDevice(id: reinstalledPhone, kind: HistoryDevice.iPhone, name: "iPhone")
        try await store.saveDevice(id: studio, kind: HistoryDevice.mac, name: "Synthetic studio Mac")
        func entry(_ words: Int, app: String? = nil, seconds: Double = 0, device: String? = nil) -> HistoryEntry {
            var value = HistoryEntry(rawText: "", finalText: Array(repeating: "chart", count: words).joined(separator: " "),
                                     targetApplicationName: app, createdAt: now, audioDuration: seconds)
            value.device = device
            return value
        }
        let here = try await store.insert(entry(5, app: "Mail", seconds: 2))
        #expect(here.device == store.deviceID)
        for value in [entry(1), entry(3, seconds: 4, device: phone), entry(2, device: reinstalledPhone), entry(4, app: "Notes", device: phone),
                      entry(6, app: "Xcode", seconds: 3, device: studio), entry(1, device: studio), entry(2, device: UUID().uuidString)] {
            _ = try await store.insert(value)
        }
        let data = try await store.insights(now: now, week: now, calendar: calendar())
        let devices = Dictionary(uniqueKeysWithValues: data.devices.map { ($0.name, $0) })
        let thisMac = devices[HistoryDevice.current().name]
        #expect(data.devices.count == 4 && data.devices.reduce(0) { $0 + $1.words } == data.totalWords)
        #expect(thisMac?.kind == HistoryDevice.mac && thisMac?.words == 6 && thisMac?.dictations == 2 && thisMac?.audioSeconds == 2)
        // A reinstalled iPhone has a new ID but the same kind and name, so it shares the row.
        #expect(devices["iPhone"]?.kind == HistoryDevice.iPhone && devices["iPhone"]?.words == 9)
        #expect(devices["iPhone"]?.dictations == 3 && devices["iPhone"]?.audioSeconds == 4)
        #expect(devices["Synthetic studio Mac"]?.words == 7 && devices["Synthetic studio Mac"]?.audioSeconds == 3)
        #expect(devices["Another device"]?.kind == nil && devices["Another device"]?.words == 2)
        // The iPhone's dictations without an app count under the iPhone; any other device's stay under Unknown app.
        let apps = Dictionary(uniqueKeysWithValues: data.applications.map { ($0.name, $0) })
        #expect(apps["iPhone"]?.words == 5 && apps["iPhone"]?.deviceKind == HistoryDevice.iPhone && apps["iPhone"]?.bundleIdentifier == nil)
        #expect(apps["Unknown app"]?.words == 4 && apps["Unknown app"]?.deviceKind == nil && apps["Notes"]?.words == 4)
        #expect(data.applications.reduce(0) { $0 + $1.words } == data.totalWords)

        let phoneOnly = try await store.insights(now: now, week: now, calendar: calendar(), device: phone)
        #expect(phoneOnly.totalWords == 7 && phoneOnly.devices.map(\.name) == ["iPhone"])
        #expect(Set(phoneOnly.applications.map(\.name)) == ["Notes", "iPhone"])
        let local = try await store.insights(now: now, week: now, calendar: calendar(), device: store.deviceID)
        #expect(local.totalWords == 6 && local.audioSeconds == 2)
        #expect(try await store.spokenWords(now: now, calendar: calendar(), device: phone).entryCount == 2)
        #expect(try await store.spokenWords(now: now, calendar: calendar(), device: UUID().uuidString).entryCount == 0)
    }

    @Test func typingSavedComparesTypingTimeWithTalkingTime() {
        let now = date("2026-10-14T12:00:00Z")
        var aggregate = HistoryInsightsAccumulator(now: now, week: now, calendar: calendar())
        aggregate.add(date: now, words: 400, duration: 120, bundle: nil, name: nil)
        aggregate.add(date: now, words: 400, duration: nil, bundle: nil, name: nil)
        // 400 timed words take ten minutes to type and took two to say. Untimed words are left out.
        #expect(aggregate.finish().typingSecondsSaved == 480)
        var slow = HistoryInsightsAccumulator(now: now, week: now, calendar: calendar())
        slow.add(date: now, words: 1, duration: 600, bundle: nil, name: nil)
        #expect(slow.finish().typingSecondsSaved == 0)
    }

    @Test func allTimeChartsCoverTwelveMonthsAndWeekdayHours() {
        let now = date("2026-10-14T12:00:00Z") // A Wednesday; these weeks start on Monday.
        var aggregate = HistoryInsightsAccumulator(now: now, week: now, calendar: calendar())
        aggregate.add(date: date("2025-10-31T09:00:00Z"), words: 7, duration: nil, bundle: nil, name: nil)
        aggregate.add(date: date("2025-11-03T09:00:00Z"), words: 2, duration: nil, bundle: nil, name: nil)
        aggregate.add(date: date("2026-10-12T09:00:00Z"), words: 3, duration: nil, bundle: nil, name: nil)
        aggregate.add(date: now, words: 5, duration: nil, bundle: nil, name: nil)
        let result = aggregate.finish()
        #expect(result.months.count == 12)
        #expect(result.months.first?.date == date("2025-11-01T00:00:00Z") && result.months.first?.words == 2)
        #expect(result.months.last?.date == date("2026-10-01T00:00:00Z") && result.months.last?.words == 8)
        #expect(result.weekdayHours.count == 7 && result.weekdayHours.allSatisfy { $0.count == 24 })
        #expect(result.weekdayHours[0][9] == 5 && result.weekdayHours[2][12] == 5 && result.weekdayHours[4][9] == 7)
    }

    @Test func periodBoundariesRespectLocalCalendarAndDaylightSaving() {
        let now = date("2026-11-04T12:00:00Z")
        let cal = calendar("America/Los_Angeles")
        #expect(InsightPeriod.today.start(now: now, calendar: cal) == date("2026-11-04T08:00:00Z"))
        #expect(InsightPeriod.week.start(now: now, calendar: cal) == date("2026-11-02T08:00:00Z"))
        #expect(InsightPeriod.week.start(now: now, calendar: calendar("America/Los_Angeles", firstWeekday: 1)) == date("2026-11-01T07:00:00Z"))
        #expect(InsightPeriod.allTime.start(now: now, calendar: cal) == nil)
    }
}
