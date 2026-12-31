import AVFAudio
import Foundation
import GoblinCore
import Testing
@testable import GoblinEngines

/// Dictations a crash or force-quit cut off come back in History once, and nothing else does.
final class DictationRecoveryTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-test-" + UUID().uuidString)
    private var captures: URL { root.appendingPathComponent("Captures") }
    private var left: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: captures.path)) ?? []).sorted() }

    deinit { try? FileManager.default.removeItem(at: root) }

    private func store(_ retention: HistoryRetention = .init()) throws -> HistoryStore { try HistoryStore(directory: root, retention: retention) }

    private func taken(_ ago: TimeInterval = 60) -> HistoryEntry {
        HistoryEntry(rawText: "", finalText: "", targetBundleIdentifier: "com.example.notes", targetApplicationName: "Notes",
                     dictionaryBundleIdentifier: "com.example.notes", createdAt: Date(timeIntervalSinceNow: -ago), model: "a-model")
    }

    private func samples(_ count: Int) -> [Float] { (0..<count).map { Float($0 % 2_000) / 4_000 } }

    /// A recording as a killed process leaves it: mid-take, or closed and waiting for its text.
    @discardableResult
    private func leave(_ note: HistoryEntry?, samples count: Int = 32_000, finished: Bool = false) throws -> URL {
        let file = try CaptureFile(sessionID: UUID(), directory: captures, note: note)
        try file.append(samples(count))
        guard finished else { file.preserve(); return file.partialURL }
        let audio = try file.finish(preRoll: 0)
        audio.unlock()
        return audio.fileURL
    }

    private func recover(into store: HistoryStore, before launch: Date = Date()) async -> Int {
        await CaptureFile.recover(in: captures, before: launch) { try await store.recover($0, untrimmedAudioURL: $1) }
    }

    @Test(arguments: [false, true])
    func aTakeCutOffComesBackOnce(finished: Bool) async throws {
        let store = try store(), note = taken()
        try leave(note, samples: 40_000, finished: finished)
        #expect(await recover(into: store) == 1)
        #expect(await recover(into: store) == 0)
        #expect(left.isEmpty)
        let entry = try #require(try await store.entries().first)
        #expect(try await store.counts().total == 1)
        #expect(entry.id == note.id && entry.createdAt == note.createdAt && entry.audioDuration == 2.5)
        #expect(entry.completedAt == note.createdAt.addingTimeInterval(2.5))
        #expect(entry.targetApplicationName == "Notes" && entry.model == "a-model")
        let kept = try AVAudioFile(forReading: try #require(try await store.audioFileURL(for: entry.id)))
        let part = try #require(AVAudioPCMBuffer(pcmFormat: kept.processingFormat, frameCapacity: 4_096))
        var heard: [Float] = []
        while kept.framePosition < kept.length {
            try kept.read(into: part)
            try #require(part.frameLength > 0)
            heard += UnsafeBufferPointer(start: part.floatChannelData![0], count: Int(part.frameLength))
        }
        #expect(heard.count == 40_000)
        #expect(zip(heard, samples(40_000)).allSatisfy { abs($0 - $1) < 0.0001 })
    }

    @Test func whatHistoryHasOrHadIsOnlyCleanedUp() async throws {
        let store = try store()
        _ = try await store.hoardTally()
        let saved = taken(), deleted = taken(), cleared = taken()
        for entry in [saved, deleted, cleared] { _ = try await store.insert(entry) }
        try await store.delete(id: deleted.id)
        for entry in [saved, deleted] { try leave(entry, finished: true) }
        #expect(await recover(into: store) == 0)
        #expect(try await store.entries().map(\.id).contains(deleted.id) == false)
        #expect(left.isEmpty)
        try await store.deleteAll()
        for entry in [saved, cleared] { try leave(entry) }
        #expect(await recover(into: store) == 0)
        #expect(try await store.counts().total == 0 && left.isEmpty)
    }

    @Test func nothingUnwantedIsShown() async throws {
        let store = try store()
        // A command, then a take cancelled while recording and one cancelled while its text was being made.
        try leave(nil)
        try leave(nil, finished: true)
        for finished in [false, true] {
            let url = try leave(taken(), finished: finished)
            CaptureFile.discard(try #require(UUID(uuidString: String(url.lastPathComponent.prefix(36)))), in: captures)
        }
        #expect(await recover(into: store) == 0)
        #expect(left.isEmpty)
        // An earlier version didn't say which it was, so it isn't shown, and isn't deleted either.
        let old = captures.appendingPathComponent(UUID().uuidString + ".partial.wav")
        try Data(count: 100_000).write(to: old)
        #expect(await recover(into: store) == 0)
        #expect(left == [old.lastPathComponent])
        #expect(try await store.counts().total == 0)
    }

    @Test func aTakeInUseIsLeftAlone() async throws {
        let store = try store(), launch = Date(timeIntervalSinceNow: -20)
        let recording = try CaptureFile(sessionID: UUID(), directory: captures, note: taken())
        try recording.append(samples(32_000))
        let closed = try CaptureFile(sessionID: UUID(), directory: captures, note: taken())
        try closed.append(samples(32_000))
        let transcribing = try closed.finish(preRoll: 0)
        // Begun since this launch.
        try leave(taken(5), finished: true)
        #expect(await recover(into: store, before: launch) == 0)
        #expect(left.count == 3)
        try recording.append(samples(16_000))
        #expect(try recording.finish(preRoll: 0).sampleCount == 48_000)
        transcribing.unlock()
        #expect(await recover(into: store) == 3)
        #expect(left.isEmpty)
    }

    @Test func oneThatCannotBeSavedWaitsAndHoldsUpNoOther() async throws {
        struct Full: Error {}
        let store = try store(), stuck = taken()
        try leave(stuck)
        for _ in 0..<3 { try leave(taken()) }
        let added = await CaptureFile.recover(in: captures, before: Date()) { entry, url in
            if entry.id == stuck.id { throw Full() }
            return try await store.recover(entry, untrimmedAudioURL: url)
        }
        #expect(added == 3 && left.count == 1)
        #expect(await recover(into: store) == 1)
        #expect(try await store.counts().total == 4)
        #expect(left.isEmpty)
    }

    @Test func uselessFilesGoAndDamagedOnesKeepTheirLength() async throws {
        let store = try store()
        for count in [0, 1, 8_000] { try leave(taken(), samples: count) }
        try Data().write(to: try leave(taken()), options: [])
        let torn = try FileHandle(forWritingTo: try leave(taken(), samples: 16_000))
        try torn.write(contentsOf: Data(count: 44))
        try torn.seekToEnd()
        try torn.write(contentsOf: Data([1]))
        try torn.close()
        let long = try FileHandle(forWritingTo: try leave(taken()))
        try long.truncate(atOffset: 44 + 32_000 * 3_600)
        try long.close()
        try FileManager.default.createDirectory(at: captures.appendingPathComponent("folder.wav"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: captures.appendingPathComponent("link.partial.wav"), withDestinationURL: root)
        #expect(await recover(into: store) == 2)
        #expect(left == ["folder.wav", "link.partial.wav"])
        #expect(try await store.entries().map(\.audioDuration).sorted() == [1, 3_600])
        for entry in try await store.entries() {
            let url = try #require(try await store.audioFileURL(for: entry.id))
            #expect(Double(try AVAudioFile(forReading: url).length) / 16_000 == entry.audioDuration)
        }
    }

    @Test(arguments: [HistoryRetention(maximumUnstarredCount: 0), HistoryRetention(maximumAgeDays: 1)])
    func keepLimitsApply(_ retention: HistoryRetention) async throws {
        let store = try store(retention)
        try leave(taken(3 * 86_400))
        _ = await recover(into: store)
        #expect(try await store.counts().total == 0)
        #expect(left.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("audio").path).isEmpty)
    }

    @Test func itCountsAndSyncsLikeAFailedOne() async throws {
        var failed = taken()
        failed.audioDuration = 2
        failed.completedAt = failed.createdAt.addingTimeInterval(2)
        let store = try store(), other = try HistoryStore(directory: root.appendingPathComponent("other"))
        for each in [store, other] {
            try await each.setSyncEnabled(true)
            _ = try await each.hoardTally()
        }
        try leave(failed)
        #expect(await recover(into: store) == 1)
        _ = try await other.insert(failed)
        #expect(try await store.pendingChanges().saves == [failed.id])
        #expect(try await store.counts() == other.counts())
        let now = Date(), here = try await store.insights(now: now), there = try await other.insights(now: now)
        #expect(here.entryCount == 1 && here.totalWords == 0 && here.audioSeconds == there.audioSeconds)
        #expect(here.timedEntryCount == there.timedEntryCount && here.currentStreak == there.currentStreak)
        #expect(try await store.hoardTally().tally.dictations == other.hoardTally().tally.dictations)
    }
}
