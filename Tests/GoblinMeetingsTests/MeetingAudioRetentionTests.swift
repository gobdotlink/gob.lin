import Foundation
import Testing
@testable import GoblinMeetings

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let day: TimeInterval = 86_400

/// A temporary library of finished meetings, by how long ago each ended.
private struct Library {
    let root: URL
    let store: MeetingStore

    init() throws {
        root = try Fixtures.temporaryDirectory()
        store = MeetingStore(root: root, options: Fixtures.options(spans: []))
    }

    @discardableResult
    func add(_ name: String, endedAgo age: TimeInterval, transcript: Bool = true) throws -> URL {
        let directory = try Fixtures.meeting(in: root, name: name, startedAt: now.addingTimeInterval(-age - 1), seconds: 1)
        if transcript { try Data("[]".utf8).write(to: directory.appendingPathComponent(MeetingStorage.transcriptFile)) }
        return directory
    }

    func hasAudio(_ name: String) async throws -> Bool { try await store.summary(name).hasAudio }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

/// What a test changes while a clean-up runs.
private final class Box<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

@Test(arguments: [(MeetingAudioRetention.day, 1.0), (.week, 7), (.month, 30), (.quarter, 90)])
func audioGoesOnlyOnceItsTimeIsUp(keep: MeetingAudioRetention, days: Double) async throws {
    let library = try Library()
    defer { library.remove() }
    try library.add("under", endedAgo: days * day - 60)
    try library.add("over", endedAgo: days * day + 60)

    #expect(await library.store.applyRetention(now: now, keepAudio: false, keep: { keep }) == ["over"])
    #expect(try await library.hasAudio("under"))
    #expect(try await !library.hasAudio("over"))
    #expect(FileManager.default.fileExists(atPath: library.root.appendingPathComponent("over/\(MeetingStorage.transcriptFile)").path))
}

@Test func foreverAndTheDeveloperFlagKeepEverything() async throws {
    let library = try Library()
    defer { library.remove() }
    try library.add("ancient", endedAgo: 4_000 * day)

    #expect(await library.store.applyRetention(now: now, keepAudio: false, keep: { .forever }).isEmpty)
    #expect(await library.store.nextAudioDeletion(under: .forever, keepAudio: false) == nil)
    #expect(await library.store.applyRetention(now: now, keepAudio: true, keep: { .day }).isEmpty)
    #expect(await library.store.audioToDelete(under: .day, now: now, keepAudio: true).isEmpty)
    #expect(await library.store.nextAudioDeletion(under: .day, keepAudio: true) == nil)
    #expect(try await library.hasAudio("ancient"))
}

@Test func aDamagedSettingIsTheDefault() throws {
    #expect(MeetingAudioRetention(stored: nil) == .week)
    for damaged in ["", "0", "1", "Day", "day ", "year", "-1"] { #expect(MeetingAudioRetention(stored: damaged) == .week) }
    for choice in MeetingAudioRetention.allCases { #expect(MeetingAudioRetention(stored: choice.rawValue) == choice) }
    // Values of another type, as `defaults write` or a damaged file can leave.
    let name = "goblin-retention-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    for damaged in [0, true, Data([1]), ["day"], ["day": 1]] as [Any] {
        defaults.set(damaged, forKey: MeetingAudioRetention.defaultsKey)
        #expect(MeetingAudioRetention(stored: defaults.string(forKey: MeetingAudioRetention.defaultsKey)) == .week)
    }
}

@Test func keptAndUnfinishedMeetingsNeverLoseAudio() async throws {
    let library = try Library()
    defer { library.remove() }
    for name in ["kept", "recording", "processing again", "damaged", "failed"] { try library.add(name, endedAgo: 100 * day) }
    try library.add("waiting", endedAgo: 100 * day, transcript: false)
    let crashed = try Fixtures.meeting(in: library.root, name: "crashed", startedAt: now.addingTimeInterval(-100 * day), ended: false)
    try Fixtures.age(crashed)
    try await library.store.setStarred("kept", true)
    await library.store.setRecording("recording", true)
    var metadata = MeetingMetadata()
    metadata.pending = true
    try metadata.write(library.root.appendingPathComponent("processing again"))
    metadata = MeetingMetadata()
    metadata.failure = "no model"
    try metadata.write(library.root.appendingPathComponent("failed"))
    // It might have said the audio is kept.
    try Data("{ \"starred\": tr".utf8).write(to: library.root.appendingPathComponent("damaged/\(MeetingStorage.metadataFile)"))

    #expect(await library.store.applyRetention(now: now, keepAudio: false, keep: { .day }) == ["failed"])
    for name in ["kept", "recording", "processing again", "damaged", "waiting", "crashed"] { #expect(try await library.hasAudio(name), "\(name)") }
    // None of them is waited for either.
    #expect(await library.store.nextAudioDeletion(under: .day, keepAudio: false) == nil)

    await library.store.setRecording("recording", false)
    try await library.store.setStarred("kept", false)
    #expect(Set(await library.store.applyRetention(now: now, keepAudio: false, keep: { .day })) == ["kept", "recording"])
}

@Test func aMeetingKeptDuringACleanUpKeepsItsAudio() async throws {
    let library = try Library()
    defer { library.remove() }
    for name in ["a", "b", "c"] { try library.add(name, endedAgo: 100 * day) }
    let asked = Box(0), root = library.root
    // The setting is read once for the list, then once per meeting: Keep lands after the first deletion.
    let deleted = await library.store.applyRetention(now: now, keepAudio: false, keep: {
        asked.value += 1
        if asked.value == 3 {
            for name in ["a", "b", "c"] {
                var metadata = MeetingMetadata.read(root.appendingPathComponent(name))
                metadata.starred = true
                try? metadata.write(root.appendingPathComponent(name))
            }
        }
        return .week
    })
    // The second had already been listed and read when the star landed: it's looked at once more before its audio goes.
    #expect(deleted.count == 1)
    let left = await library.store.list().filter(\.hasAudio)
    #expect(left.count == 2 && left.allSatisfy(\.starred))
}

/// The command line tool shares the folder, not this actor.
@Test func processingStartedElsewhereDuringACleanUpKeepsTheAudio() async throws {
    let library = try Library()
    defer { library.remove() }
    try library.add("old", endedAgo: 100 * day)
    let asked = Box(0), old = library.root.appendingPathComponent("old")
    let deleted = await library.store.applyRetention(now: now, keepAudio: false, keep: {
        asked.value += 1
        if asked.value == 2 {
            var metadata = MeetingMetadata.read(old)
            metadata.pending = true
            try? metadata.write(old)
        }
        return .week
    })
    #expect(asked.value == 2 && deleted.isEmpty)
    #expect(try await library.hasAudio("old"))
}

@Test func aClockSetBackDuringACleanUpStopsIt() async throws {
    let library = try Library()
    defer { library.remove() }
    for name in ["a", "b", "c"] { try library.add(name, endedAgo: 8 * day) }
    let start = now, root = library.root
    // It goes back three days once the first meeting's audio is gone.
    let clock: @Sendable () -> Date = {
        let left = ["a", "b", "c"].filter {
            FileManager.default.fileExists(atPath: root.appendingPathComponent($0).appendingPathComponent(MeetingStorage.audioFile(.microphone)).path)
        }
        return left.count == 3 ? start : start.addingTimeInterval(-3 * day)
    }
    #expect(await library.store.applyRetention(now: clock(), keepAudio: false, keep: { .week }).count == 1)
    #expect(await library.store.list().filter(\.hasAudio).count == 2)
}

@Test func aDamagedMeetingFileIsNeverWrittenOver() async throws {
    let library = try Library()
    defer { library.remove() }
    let file = try library.add("damaged", endedAgo: 8 * day).appendingPathComponent(MeetingStorage.metadataFile)
    let damaged = Data(#"{"title": "Kept", "starred": tr"#.utf8)
    try damaged.write(to: file)
    await #expect(throws: (any Error).self) { try await library.store.setStarred("damaged", true) }
    await #expect(throws: (any Error).self) { try await library.store.rename("damaged", title: "New") }
    #expect(try Data(contentsOf: file) == damaged)
}

@Test func onlyAShorterTimeAsks() {
    let all = MeetingAudioRetention.allCases
    for (index, retention) in all.enumerated() { #expect(all.filter { $0.isShorter(than: retention) } == Array(all.prefix(index))) }
}

@Test func aLongerTimeChosenDuringACleanUpStopsIt() async throws {
    let library = try Library()
    defer { library.remove() }
    for name in ["a", "b", "c"] { try library.add(name, endedAgo: 100 * day) }
    let asked = Box(0)
    let deleted = await library.store.applyRetention(now: now, keepAudio: false, keep: {
        asked.value += 1
        return asked.value < 3 ? .week : .forever
    })
    #expect(deleted.count == 1)
    #expect(await library.store.list().filter(\.hasAudio).count == 2)
}

/// Keep pressed while a clean-up goes through many meetings: whoever comes first, a kept meeting that still had its
/// audio when the press was saved has it at the end.
@Test func keepingRacesACleanUpSafely() async throws {
    let library = try Library()
    defer { library.remove() }
    let names = (0..<40).map { "meeting \($0)" }
    for name in names { try library.add(name, endedAgo: 100 * day) }
    let store = library.store
    async let cleaned = store.applyRetention(now: now, keepAudio: false, keep: { .day })
    var kept: [String] = []
    for name in names {
        try await store.setStarred(name, true)
        if try await store.summary(name).hasAudio { kept.append(name) }
    }
    let deleted = await cleaned
    #expect(Set(kept).isDisjoint(with: deleted))
    #expect(kept.count + deleted.count == names.count)
    for name in kept { #expect(try await library.hasAudio(name)) }
}

@Test func theCountShownIsWhatIsDeleted() async throws {
    let library = try Library()
    defer { library.remove() }
    for (name, age) in [("today", 0.1), ("two days", 2.0), ("six days", 6), ("kept", 6)] { try library.add(name, endedAgo: age * day) }
    try library.add("waiting", endedAgo: 6 * day, transcript: false)
    try await library.store.setStarred("kept", true)

    #expect(await library.store.audioToDelete(under: .week, now: now, keepAudio: false).isEmpty)
    let shown = await library.store.audioToDelete(under: .day, now: now, keepAudio: false).map(\.id)
    #expect(shown.count == 2)
    // Counting deletes nothing.
    #expect(try await library.hasAudio("two days"))
    #expect(await library.store.applyRetention(now: now, keepAudio: false, keep: { .day }) == shown)
}

@Test func aClockSetBackKeepsAudioLonger() async throws {
    let library = try Library()
    defer { library.remove() }
    try library.add("meeting", endedAgo: 0)
    // The clock went back a month after the meeting.
    #expect(await library.store.applyRetention(now: now.addingTimeInterval(-30 * day), keepAudio: false, keep: { .day }).isEmpty)

    // It went back ten days during the recording, which then ends before it began.
    let directory = library.root.appendingPathComponent("backwards")
    try Fixtures.meeting(in: library.root, name: "backwards", startedAt: now, seconds: 1)
    try Data("[]".utf8).write(to: directory.appendingPathComponent(MeetingStorage.transcriptFile))
    var session = try #require(MeetingStore.session(directory))
    session.endedAt = now.addingTimeInterval(-10 * day)
    try JSONEncoder.pretty.encode(session).write(to: directory.appendingPathComponent(MeetingStorage.sessionFile))
    #expect(await library.store.applyRetention(now: now.addingTimeInterval(0.5 * day), keepAudio: false, keep: { .day }).isEmpty)
    #expect(try await library.hasAudio("backwards"))
}

// MARK: The clean-up while the app stays open

/// The clean-up with a clock and a timer the test turns by hand.
@MainActor private final class Cleaner {
    let clock = Box(now), keep = Box(MeetingAudioRetention.week), quiet = Box(0)
    private(set) var due: Date?
    private(set) var deleted: [[String]] = []
    private var action: (@MainActor () -> Void)?
    private(set) var cleanup: MeetingAudioCleanup!

    init(_ store: MeetingStore) {
        cleanup = MeetingAudioCleanup(store: store, keep: { [keep] in keep.value }, keepAudio: { false },
                                      waitForQuiet: { [quiet] in quiet.value += 1 }, now: { [clock] in clock.value },
                                      timer: { [weak self] date, action in
                                          self?.due = date
                                          self?.action = action
                                      },
                                      onDeleted: { [weak self] in self?.deleted.append($0) })
    }

    /// The timer comes due at the time it was set for, and its pass runs.
    func fire() async {
        clock.value = due!
        action!()
        await cleanup.pass?.value
    }
}

@MainActor @Test func audioGoesWhileTheAppStaysOpen() async throws {
    let library = try Library()
    defer { library.remove() }
    try library.add("first", endedAgo: 8 * day)
    try library.add("second", endedAgo: 6.5 * day)
    // Nothing here knows whether Meetings is on: the clean-up runs either way.
    let cleaner = Cleaner(library.store)
    await cleaner.cleanup.run().value
    #expect(cleaner.deleted == [["first"]])
    #expect(cleaner.due == now.addingTimeInterval(0.5 * day))
    #expect(cleaner.quiet.value == 1, "Each pass waits until no dictation runs")

    cleaner.clock.value = now.addingTimeInterval(0.5 * day + 1)
    await cleaner.cleanup.run().value
    #expect(cleaner.deleted == [["first"], ["second"]])
    #expect(cleaner.quiet.value == 2)

    // With nothing left it looks again a day later, and finds a meeting recorded meanwhile.
    #expect(cleaner.due == cleaner.clock.value.addingTimeInterval(day))
    try library.add("third", endedAgo: -1 * day)
    var fires = 0
    while try await library.hasAudio("third"), fires < 20 { await cleaner.fire(); fires += 1 }
    #expect(cleaner.deleted.last == ["third"])
    #expect(cleaner.clock.value.timeIntervalSince(now.addingTimeInterval(8 * day)) <= MeetingAudioCleanup.shortestWait)
    #expect(fires <= 10, "At most about one look a day")
}

@MainActor @Test func theTimerNeverSpinsAndFollowsTheClock() async throws {
    let library = try Library()
    defer { library.remove() }
    try library.add("soon", endedAgo: 7 * day - 5)
    let cleaner = Cleaner(library.store)
    await cleaner.cleanup.run().value
    // Due in five seconds, but passes stay an hour apart.
    #expect(cleaner.due == now.addingTimeInterval(MeetingAudioCleanup.shortestWait))

    // The clock is set back a year: the timer is set again from the new time rather than a year off.
    cleaner.clock.value = now.addingTimeInterval(-365 * day)
    cleaner.cleanup.clockChanged()
    await cleaner.cleanup.pass?.value
    #expect(cleaner.due == cleaner.clock.value.addingTimeInterval(MeetingAudioCleanup.longestWait))
    await cleaner.fire()
    #expect(try await library.hasAudio("soon"))

    // Asleep past its time: the pass on wake takes it.
    cleaner.clock.value = now.addingTimeInterval(3 * day)
    await cleaner.cleanup.run().value
    #expect(cleaner.deleted == [["soon"]])

    cleaner.cleanup.stop()
    #expect(cleaner.due == nil)
    await cleaner.cleanup.run().value
    #expect(cleaner.cleanup.pass == nil, "Nothing starts again once the app is quitting")
    cleaner.cleanup.clockChanged()
    #expect(cleaner.due == nil)
}

@MainActor @Test func aClockCorrectedTwiceADayNeverPutsOffTheDailyLook() async throws {
    let library = try Library()
    defer { library.remove() }
    let cleaner = Cleaner(library.store)
    // Nothing here yet, so no date is known; the meeting is recorded after this look.
    await cleaner.cleanup.run().value
    try library.add("later", endedAgo: 0)
    for _ in 0..<16 {
        cleaner.clock.value += 0.5 * day
        cleaner.cleanup.clockChanged()
        await cleaner.cleanup.pass?.value
    }
    #expect(cleaner.deleted == [["later"]])
}

@MainActor @Test func quittingDuringACleanUpEndsIt() async throws {
    let library = try Library()
    defer { library.remove() }
    try library.add("old", endedAgo: 8 * day)
    let cleaner = Cleaner(library.store)
    // Asked for twice, so the pass has another round to go when the app quits.
    let pass = cleaner.cleanup.run()
    cleaner.cleanup.run()
    cleaner.cleanup.stop()
    await pass.value
    #expect(cleaner.cleanup.pass == nil)
    #expect(try await library.hasAudio("old"), "It goes at the next launch")
}

@MainActor @Test func aNewSettingAppliesAtOnce() async throws {
    let library = try Library()
    defer { library.remove() }
    try library.add("two days", endedAgo: 2 * day)
    let cleaner = Cleaner(library.store)
    await cleaner.cleanup.run().value
    #expect(cleaner.deleted.isEmpty)

    cleaner.keep.value = .day
    // Twice in a row, as two quick changes do: the second joins the first.
    cleaner.cleanup.run()
    await cleaner.cleanup.run().value
    #expect(cleaner.deleted == [["two days"]])
}

// MARK: Whether the Meetings page has anything to keep

@Test func theFolderCheckAgreesWithTheList() async throws {
    let library = try Library()
    defer { library.remove() }
    let missing = library.root.appendingPathComponent("not made yet")
    #expect(!MeetingStore.hasMeetings(in: missing))

    // What isn't a meeting: a file, a folder without a recording or transcript, and a hidden one.
    try Data().write(to: library.root.appendingPathComponent(MeetingStorage.sessionFile))
    try FileManager.default.createDirectory(at: library.root.appendingPathComponent("Empty"), withIntermediateDirectories: true)
    try library.add(".hidden", endedAgo: day)
    #expect(!MeetingStore.hasMeetings(in: library.root))
    #expect(await library.store.list().isEmpty)

    // Any one of its files makes a meeting, readable or not.
    for file in [MeetingStorage.sessionFile, MeetingStorage.segmentsFile] + MeetingTrack.allCases.map(MeetingStorage.audioFile) {
        let folder = library.root.appendingPathComponent("Only \(file)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("damaged".utf8).write(to: folder.appendingPathComponent(file))
        #expect(MeetingStore.hasMeetings(in: library.root))
        #expect(await library.store.list().count == 1)
        try FileManager.default.removeItem(at: folder)
        #expect(!MeetingStore.hasMeetings(in: library.root))
    }
}

@Test func aMeetingStillCountsOnceItsAudioIsGone() async throws {
    let library = try Library()
    defer { library.remove() }
    try library.add("old", endedAgo: 30 * day)
    #expect(await library.store.applyRetention(now: now, keepAudio: false, keep: { .week }) == ["old"])
    #expect(MeetingStore.hasMeetings(in: library.root))

    try await library.store.delete("old")
    #expect(!MeetingStore.hasMeetings(in: library.root))
}
