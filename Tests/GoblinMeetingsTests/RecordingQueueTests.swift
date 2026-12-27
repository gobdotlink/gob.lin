import Foundation
import Synchronization
import Testing
@testable import GoblinMeetings

/// The background worker's queue over the real store and processor. The recordings hold neither sound nor picture, so
/// every stage is over at once, and `held` stops one between two units of work, as a dictation or a long file would.
@MainActor
private final class Bench {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("queue-" + UUID().uuidString, isDirectory: true)
    let store: RecordingStore
    let queue: RecordingQueue
    let held = Mutex<Set<UUID>>([])
    let ran = Mutex<[UUID]>([])
    /// Work that doesn't hear a cancel, as a speech model being loaded.
    let deaf = Mutex(false)
    var emptied = 0

    init() {
        store = RecordingStore(root: folder.appendingPathComponent("Recordings", isDirectory: true))
        let holder = Holder()
        let processor = RecordingProcessor(store: store, engine: ScriptedEngine(), diarizer: nil)
        queue = RecordingQueue(store: store) { id, link, progress in
            holder.bench?.ran.withLock { $0.append(id) }
            while holder.bench?.deaf.withLock({ $0 }) == true { await withCheckedContinuation { done in DispatchQueue.global().asyncAfter(deadline: .now() + 0.005) { done.resume() } } }
            try await processor.run(id, link: link, pause: {
                while holder.bench?.held.withLock({ $0.contains(id) }) == true { try await Task.sleep(for: .milliseconds(5)) }
                try Task.checkCancellation()
            }, progress: progress)
        }
        holder.bench = self
        queue.onEmpty = { [weak self] in self?.emptied += 1 }
    }

    private final class Holder: @unchecked Sendable { weak var bench: Bench? }

    /// `missing` points it at a file that isn't there, which fails its stages.
    func recording(_ name: String, missing: Bool = false, held hold: Bool = false) async throws -> UUID {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)
        try Data(name.utf8).write(to: file)
        var recording = Recording(title: name, source: RecordingSource(name: name, file: try RecordingStore.reference(file)))
        recording.media = RecordingMediaFacts(duration: 1, hasAudio: false, hasVideo: false)
        try await store.add(recording)
        if missing { try FileManager.default.removeItem(at: file) }
        if hold { held.withLock { _ = $0.insert(recording.id) } }
        return recording.id
    }

    func release(_ id: UUID) { held.withLock { _ = $0.remove(id) } }

    func until(_ condition: () async -> Bool) async throws {
        for _ in 0..<1_000 where !(await condition()) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await condition())
    }

    func idle() async throws { try await until { queue.isEmpty && emptied > 0 } }

    func statuses(_ id: UUID) async throws -> [RecordingWork.Status] {
        let recording = try await store.recording(id)
        return [recording.transcript.status, recording.pictures.status]
    }

    deinit { try? FileManager.default.removeItem(at: folder) }
}

@MainActor @Test func aBadRecordingDoesNotStopTheNextOne() async throws {
    let bench = Bench()
    let bad = try await bench.recording("gone.m4a", missing: true), good = try await bench.recording("memo.m4a")
    bench.queue.add(bad)
    bench.queue.add(good)
    try await bench.idle()
    #expect(try await bench.statuses(bad) == [.failed, .failed])
    #expect(try await bench.store.recording(bad).transcript.message?.contains("gone.m4a") == true)
    #expect(try await bench.statuses(good) == [.skipped, .skipped])
}

@MainActor @Test func onlyTheSameStageIsWaitedFor() async throws {
    let bench = Bench()
    let first = try await bench.recording("first.mov", held: true), second = try await bench.recording("second.mov")
    try await bench.store.update(first) { $0.transcript = RecordingWork(.done) }
    var waits: [RecordingStage] = []
    bench.queue.onProgress = { id, progress in if id == second, progress.state == .waiting { waits.append(progress.stage) } }
    bench.queue.add(first)
    try await bench.until { (try? await bench.statuses(first)) == [.done, .running] }
    // The first is at its pictures, so the second's wait their turn while it's transcribed.
    bench.queue.add(second)
    try await bench.until { (try? await bench.statuses(second)) == [.skipped, .waiting] && waits == [.pictures] }
    bench.release(first)
    try await bench.idle()
    #expect(try await bench.statuses(first) == [.done, .skipped])
    #expect(try await bench.statuses(second) == [.skipped, .skipped])
}

@MainActor @Test func cancellingLetsTheWorkGoBeforeTheNextStarts() async throws {
    let bench = Bench()
    let first = try await bench.recording("first.m4a", held: true), queued = try await bench.recording("queued.m4a")
    let last = try await bench.recording("last.m4a")
    bench.queue.add(first)
    try await bench.until { (try? await bench.statuses(first)) == [.running, .running] }
    var waiting: Set<UUID> = []
    bench.queue.onProgress = { id, progress in if progress.state == .waiting { waiting.insert(id) } }
    bench.queue.add(queued)
    bench.queue.add(last)
    try await bench.until { waiting == [queued, last] }
    // One that waits just leaves; its turn never comes, and nobody else's does.
    await bench.queue.stop(queued)
    #expect(try await bench.statuses(queued) == [.cancelled, .cancelled])
    #expect(try await bench.statuses(last) == [.waiting, .waiting])
    await bench.queue.stop(first)
    #expect(try await bench.statuses(first) == [.cancelled, .cancelled])
    try await bench.idle()
    #expect(try await bench.statuses(last) == [.skipped, .skipped])
    // Asked for again, it runs.
    bench.release(first)
    try await bench.store.update(first) { $0.transcript = RecordingWork(.waiting); $0.pictures = RecordingWork(.waiting) }
    bench.queue.add(first)
    try await bench.until { (try? await bench.statuses(first)) == [.skipped, .skipped] }
}

@MainActor @Test func deletingDuringWorkLeavesNothingBehind() async throws {
    let bench = Bench()
    let id = try await bench.recording("memo.m4a", held: true), next = try await bench.recording("next.m4a")
    bench.queue.add(id)
    bench.queue.add(next)
    try await bench.until { (try? await bench.statuses(id)) == [.running, .running] }
    await bench.queue.stop(id)
    try await bench.store.delete(id)
    try await bench.idle()
    #expect(!FileManager.default.fileExists(atPath: bench.store.directory(id).path))
    #expect(await bench.store.list().map(\.id) == [next])
    // The person's own file isn't the store's to remove.
    #expect(FileManager.default.fileExists(atPath: bench.folder.appendingPathComponent("memo.m4a").path))
}

@MainActor @Test func whatAQuitCutShortWaitsForTheNextLaunch() async throws {
    let bench = Bench()
    let working = try await bench.recording("working.m4a", held: true), queued = try await bench.recording("queued.m4a")
    // Cancelled by the person before the quit, so it stays that way.
    try await bench.store.update(working) { $0.pictures = RecordingWork(.cancelled) }
    bench.queue.add(working)
    try await bench.until { (try? await bench.statuses(working)) == [.running, .cancelled] }
    bench.queue.add(queued)
    await bench.queue.quit()
    #expect(bench.queue.isEmpty)

    // The next launch, over the same folder.
    await bench.store.recover()
    #expect(try await bench.statuses(working) == [.waiting, .cancelled])
    #expect(try await bench.statuses(queued) == [.waiting, .waiting])
    bench.release(working)
    let processor = RecordingProcessor(store: bench.store, engine: ScriptedEngine(), diarizer: nil)
    let relaunched = RecordingQueue(store: bench.store) { id, link, progress in try await processor.run(id, link: link, progress: progress) }
    for recording in await bench.store.list().reversed() where recording.isUnfinished { relaunched.add(recording.id) }
    #expect(relaunched.contains(working) && relaunched.contains(queued))
    try await bench.until { relaunched.isEmpty }
    #expect(try await bench.statuses(working) == [.skipped, .cancelled])
    #expect(try await bench.statuses(queued) == [.skipped, .skipped])
}

@MainActor @Test func anotherStageAskedForDuringWorkRunsAfterwards() async throws {
    let bench = Bench()
    let id = try await bench.recording("memo.m4a", held: true)
    try await bench.store.update(id) { $0.transcript = RecordingWork(.done) }
    bench.queue.add(id)
    try await bench.until { (try? await bench.statuses(id)) == [.done, .running] }
    // The worker is past the transcript already.
    try await bench.store.update(id) { $0.transcript = RecordingWork(.waiting) }
    bench.queue.add(id)
    bench.release(id)
    try await bench.until { (try? await bench.statuses(id)) == [.skipped, .skipped] }
    try await bench.idle()
}

@MainActor @Test func aQuitBeforeCancelledWorkLetsGoDoesntBringItBack() async throws {
    let bench = Bench()
    bench.deaf.withLock { $0 = true }
    let id = try await bench.recording("memo.m4a")
    bench.queue.add(id)
    try await bench.until { bench.ran.withLock { $0 } == [id] }
    let stopping = Task { await bench.queue.stop(id) }
    try await bench.until { (try? await bench.statuses(id)) == [.cancelled, .cancelled] }
    #expect(bench.queue.isStopping(id))
    // What the next launch reads if the app quits here.
    await bench.store.recover()
    #expect(try await bench.store.recording(id).isUnfinished == false)
    bench.deaf.withLock { $0 = false }
    await stopping.value
    try await bench.idle()
}

@MainActor @Test func askingTwiceFinishesOnce() async throws {
    let bench = Bench()
    let id = try await bench.recording("memo.m4a", held: true)
    var finishes = 0
    bench.queue.onChange = { _, finished in if finished { finishes += 1 } }
    bench.queue.add(id)
    try await bench.until { (try? await bench.statuses(id)) == [.running, .running] }
    // Pictures, asked for a moment later and done on the same way through.
    bench.queue.add(id)
    bench.release(id)
    try await bench.idle()
    #expect(finishes == 1)
}

@MainActor @Test func aLinkPastedForASignedVideoIsForOneFetch() async throws {
    let folder = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RecordingStore(root: folder), given = Mutex<[RecordingLink?]>([])
    let queue = RecordingQueue(store: store) { id, link, _ in
        given.withLock { $0.append(link) }
        try await store.update(id) { $0.download = RecordingWork(.failed) }
    }
    let video = "https://www.youtube.com/watch?v=aBc12345678", post = "https://x.com/demo/status/123", file = "https://media.example/talk.mp4"
    // What was saved decides, whether or not the pasted address has a query that isn't saved.
    for (saved, pasted) in [(try RecordingLink(automatic: video), try RecordingLink(video)),
                            (try RecordingLink(automatic: post), try RecordingLink(post + "/video/1?sig=abc")),
                            (try RecordingLink(video), try RecordingLink(video)),
                            (try RecordingLink(file + "?token=1"), try RecordingLink(file + "?token=1")),
                            (try RecordingLink(file + "?sig=abc"), try RecordingLink(file))] {
        #expect(saved.saved.identity == pasted.saved.identity)
        let id = UUID(), signed = saved.saved.automatic == true
        try await store.add(Recording(id: id, title: "A talk", source: .init(name: saved.site, link: saved.saved)))
        queue.add(id, link: pasted, once: signed)
        await queue.finished(id)
        #expect(queue.hasLink(id) == !signed)
        // Try Again in the same session.
        queue.add(id)
        await queue.finished(id)
        #expect(given.withLock { links in defer { links = [] }; return links } == [pasted, signed ? nil : pasted])
        // Without one it's fetched from what's saved, as after a relaunch: a signed video within its limit.
        let link = try #require(try await RecordingStore(root: folder).recording(id).source.link)
        #expect(try RecordingLink(saved: link)?.saved.automatic == (signed ? true : nil))
    }
}
