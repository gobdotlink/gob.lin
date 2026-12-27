import Foundation

/// The recordings being worked on. Each starts as soon as it's added and only waits for others at the same stage
/// (`RecordingLanes`), and one that fails never holds up another. What's left to do is on disk too, as `waiting` and
/// `running` stages, so a quit loses nothing: `RecordingStore.recover` reads it at the next launch.
@MainActor
public final class RecordingQueue {
    /// Takes one recording through its waiting stages: `RecordingProcessor.run`.
    public typealias Worker = @Sendable (UUID, RecordingLink?, @escaping @Sendable (RecordingProgress) -> Void) async throws -> Void

    private final class Job {
        let run: Int
        let work: Task<Void, any Error>
        /// Ends once the work has let go and the outcome is on disk.
        var done: Task<Void, Never>?
        /// Told to stop, and its work hasn't let go yet.
        var isStopping = false
        /// More was asked of it after its worker had passed that stage.
        var again = false

        init(run: Int, work: Task<Void, any Error>) {
            self.run = run
            self.work = work
        }
    }

    private let store: RecordingStore
    private let worker: Worker
    private var jobs: [UUID: Job] = [:]
    /// Links as pasted, which can hold a secret, so they live only here.
    private var links: [UUID: (link: RecordingLink, once: Bool)] = [:]
    /// Counts the runs, so progress from one that ended is dropped.
    private var runs = 0
    /// The speech model on its way out. Nothing new starts until it's gone.
    private var emptying: Task<Void, Never>?
    private var quitting = false

    public var onProgress: @MainActor (UUID, RecordingProgress) -> Void = { _, _ in }
    /// Where a recording stands changed: it started, was told to stop, or ended. `finished` is true when its worker
    /// got to the end, whatever each stage came to.
    public var onChange: @MainActor (_ id: UUID, _ finished: Bool) -> Void = { _, _ in }
    /// Where a recording stands couldn't be saved, such as on a full disk.
    public var onProblem: @MainActor (any Error) -> Void = { _ in }
    /// Nothing is left to do, so the speech model can go.
    public var onEmpty: @MainActor () async -> Void = {}

    public init(store: RecordingStore, worker: @escaping Worker) {
        self.store = store
        self.worker = worker
    }

    public var isEmpty: Bool { jobs.isEmpty }
    /// Being worked on, or waiting for others at the same stage.
    public func contains(_ id: UUID) -> Bool { jobs[id] != nil }
    public func isStopping(_ id: UUID) -> Bool { jobs[id]?.isStopping == true }
    /// Returns once the work on a recording has let go; at once when there is none.
    public func finished(_ id: UUID) async { await jobs[id]?.done?.value }
    public func hasLink(_ id: UUID) -> Bool { links[id] != nil }

    /// Starts on a recording whose stages already say `waiting`. A link given for `once` is for a single run: after that the
    /// saved one counts, as it would after a relaunch.
    public func add(_ id: UUID, link: RecordingLink? = nil, once: Bool = false) {
        guard !quitting else { return }
        if let link { links[id] = (link, once) }
        if let job = jobs[id] { job.again = true } else { start(id) }
    }

    /// Stops the work on a recording and returns once that has let go. What it still had to do is `cancelled`; a stage
    /// that finished before it heard keeps its result.
    public func stop(_ id: UUID) async {
        let job = jobs[id]
        job?.isStopping = true
        job?.work.cancel()
        onChange(id, false)
        // On disk first: a model being loaded can take minutes to let go, and a quit meanwhile mustn't bring the work
        // back at the next launch.
        await close(id, RecordingWork(.cancelled))
        await job?.done?.value
        onChange(id, false)
    }

    /// Ends what's still open. One deleted meanwhile has nothing to end.
    private func close(_ id: UUID, _ work: RecordingWork) async {
        do {
            try await store.update(id) { recording in for stage in Self.stages where recording[stage].isOpen { recording[stage] = work } }
        } catch RecordingError.notFound {} catch { onProblem(error) }
    }

    public func forget(_ id: UUID) { links[id] = nil }

    /// Stops for a quit and returns once all the work has let go. Unlike `stop`, it leaves what's unfinished as it is on
    /// disk, for the next launch.
    public func quit() async {
        quitting = true
        for job in jobs.values { job.work.cancel() }
        for job in jobs.values { await job.done?.value }
        await emptying?.value
    }

    private nonisolated static let stages: [RecordingStage] = [.download, .transcript, .pictures]

    private func start(_ id: UUID) {
        runs += 1
        let run = runs, link = links[id]?.link, worker = worker, emptying = emptying
        if links[id]?.once == true { links[id] = nil }
        let report: @Sendable (RecordingProgress) -> Void = { [weak self] progress in
            Task { @MainActor in
                guard let self, self.jobs[id]?.run == run else { return }
                self.onProgress(id, progress)
            }
        }
        // Low priority, so work done here never competes with a dictation for the processor.
        let job = Job(run: run, work: Task(priority: .utility) {
            await emptying?.value
            try Task.checkCancellation()
            try await worker(id, link, report)
        })
        jobs[id] = job
        job.done = Task { await finish(id, job) }
        onChange(id, false)
    }

    private func finish(_ id: UUID, _ job: Job) async {
        var finished = false
        do {
            try await job.work.value
            finished = true
        } catch RecordingError.notFound {
            // Deleted meanwhile.
        } catch is CancellationError {
            if !quitting || job.isStopping { await close(id, RecordingWork(.cancelled)) }
        } catch {
            // The worker saves why a stage failed; this is its own record failing to save, such as on a full disk.
            await close(id, RecordingWork(.failed, message: error.localizedDescription))
        }
        // What was asked for meanwhile may have been done on the way.
        var more = false
        while job.again, !job.isStopping, !quitting {
            job.again = false
            more = (try? await store.recording(id))?.isUnfinished == true
        }
        jobs[id] = nil
        onChange(id, finished)
        if more, !job.isStopping, !quitting { start(id) }
        if jobs.isEmpty { emptying = Task { await onEmpty() } }
    }
}

extension RecordingWork {
    /// Still to do.
    public var isOpen: Bool { status == .waiting || status == .running }
}
