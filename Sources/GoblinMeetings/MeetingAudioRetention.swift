import Foundation

/// How long a meeting's audio is kept after it ends: Settings › Meeting Recording › Keep audio.
public enum MeetingAudioRetention: String, CaseIterable, Identifiable, Sendable {
    case day, week, month, quarter, forever

    public static let defaultsKey = "meetings.audioRetention"

    /// What the settings hold. Nothing, or a value this version doesn't know, is the default, never a shorter time.
    public init(stored: String?) { self = stored.flatMap(Self.init(rawValue:)) ?? .week }

    public var id: String { rawValue }

    /// Nil keeps audio until someone deletes it.
    public var duration: TimeInterval? {
        switch self {
        case .day: 86_400
        case .week: 7 * 86_400
        case .month: 30 * 86_400
        case .quarter: 90 * 86_400
        case .forever: nil
        }
    }

    public func isShorter(than other: Self) -> Bool { (duration ?? .infinity) < (other.duration ?? .infinity) }

    /// As the pop-up menu says it.
    public var title: String {
        switch self {
        case .day: "1 Day"
        case .week: "1 Week"
        case .month: "1 Month"
        case .quarter: "3 Months"
        case .forever: "Forever"
        }
    }

    /// As a sentence says it: "Audio kept 1 week".
    public var phrase: String { title.lowercased() }
}

extension MeetingSummary {
    /// When the audio may go under `keep`, or nil when it stays until someone deletes it. A clock set back during the
    /// recording can end it before it began; the later of the two counts.
    public func audioKeptUntil(under keep: MeetingAudioRetention) -> Date? {
        guard !starred, let duration = keep.duration else { return nil }
        return max(endedAt ?? startedAt, startedAt).addingTimeInterval(duration)
    }
}

/// Deletes meeting audio once its time is up, for as long as the app runs and whether or not Meetings is on. There's no
/// polling: each pass sets one timer for when the next audio is due, at the latest a day on, which also picks up
/// meetings recorded since. The timer follows the wall clock, so one that came due during sleep fires on wake.
@MainActor
public final class MeetingAudioCleanup {
    /// Calls the action at the date, unless another call replaces it; nil only cancels.
    public typealias Timer = @MainActor (Date?, @escaping @MainActor () -> Void) -> Void

    /// A pass sooner than this after the last one could only find audio that wouldn't go; audio due within it goes together.
    public static let shortestWait: TimeInterval = 3_600
    public static let longestWait: TimeInterval = 86_400

    private let store: MeetingStore
    private let keep: @Sendable () -> MeetingAudioRetention
    private let keepAudio: @Sendable () -> Bool
    private let waitForQuiet: @Sendable () async throws -> Void
    private let now: @Sendable () -> Date
    private let timer: Timer
    private let onDeleted: @MainActor ([String]) -> Void
    private(set) var pass: Task<Void, Never>?
    /// Asked for again while a pass runs: it goes round once more, since it may already be past what changed.
    private var again = false
    private var stopped = false
    private var due: Date?

    /// `waitForQuiet` returns once no dictation is running; `onDeleted` gets the IDs whose audio went.
    public init(store: MeetingStore, keep: @escaping @Sendable () -> MeetingAudioRetention,
                keepAudio: @escaping @Sendable () -> Bool = { MeetingStorage.keepAudioFlag },
                waitForQuiet: @escaping @Sendable () async throws -> Void = {}, now: @escaping @Sendable () -> Date = { Date() },
                timer: Timer? = nil, onDeleted: @escaping @MainActor ([String]) -> Void) {
        self.store = store
        self.keep = keep
        self.keepAudio = keepAudio
        self.waitForQuiet = waitForQuiet
        self.now = now
        self.timer = timer ?? Self.wallClockTimer()
        self.onDeleted = onDeleted
    }

    /// Deletes what's due now, then waits for the next. The task ends with the pass.
    @discardableResult
    public func run() -> Task<Void, Never> {
        // Quitting: a pass asked for now would only ask for itself again.
        guard !stopped else { return Task {} }
        again = true
        if let pass { return pass }
        let now = now
        let task = Task(priority: .utility) {
            while again, !stopped {
                again = false
                do { try await waitForQuiet() } catch { break }
                let deleted = await store.applyRetention(now: now(), keepAudio: keepAudio(), keep: keep)
                if !deleted.isEmpty { onDeleted(deleted) }
            }
            due = stopped ? nil : await store.nextAudioDeletion(under: keep(), keepAudio: keepAudio())
            pass = nil
            // Something changed while the next date was read.
            if again { run() } else { wait() }
        }
        pass = task
        return task
    }

    /// The clock was set, which can also be its small corrections: the timer may now be too far off. It looks again
    /// rather than only waiting afresh, or changes less than a day apart would put off the daily look for good.
    public func clockChanged() { run() }

    /// The app is quitting.
    public func stop() {
        stopped = true
        pass?.cancel()
        timer(nil) {}
    }

    private func wait() {
        guard !stopped else { return }
        let now = now()
        let latest = now.addingTimeInterval(Self.longestWait)
        timer(due.map { min(max($0, now.addingTimeInterval(Self.shortestWait)), latest) } ?? latest) { [weak self] in self?.run() }
    }

    private static func wallClockTimer() -> Timer {
        var source: (any DispatchSourceTimer)?
        return { date, action in
            source?.cancel()
            source = nil
            guard let date else { return }
            let new = DispatchSource.makeTimerSource(queue: .main)
            // Whole seconds, the next one up: a moment early would find nothing due yet.
            let seconds = Int(date.timeIntervalSince1970) + 1
            new.schedule(wallDeadline: DispatchWallTime(timespec: timespec(tv_sec: seconds, tv_nsec: 0)), leeway: .seconds(300))
            new.setEventHandler { MainActor.assumeIsolated { action() } }
            new.resume()
            source = new
        }
    }
}
