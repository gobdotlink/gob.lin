import Foundation
import Synchronization

/// How many recordings can be at each stage at once. Fetching waits on the network, transcribing on the speech model
/// and pictures on the video decoder, so only recordings that need the same one wait for each other, first come first
/// served.
final class RecordingLanes: Sendable {
    private struct Lane {
        var free: Int
        var waiting: [(ticket: UUID, ahead: Bool, turn: CheckedContinuation<Void, any Error>)] = []
    }

    private let lanes: Mutex<[RecordingStage: Lane]>

    /// A stage that isn't in `places` has one.
    init(places: [RecordingStage: Int] = [.download: 3]) { lanes = Mutex(places.mapValues { Lane(free: $0) }) }

    /// Takes a place when there's one now.
    func enter(_ stage: RecordingStage) -> Bool {
        lanes.withLock { lanes in
            guard lanes[stage, default: Lane(free: 1)].free > 0 else { return false }
            lanes[stage, default: Lane(free: 1)].free -= 1
            return true
        }
    }

    /// Returns once there's a place, and has taken it; throws when cancelled first. One that goes `ahead` waits only for
    /// others that do.
    func wait(_ stage: RecordingStage, ahead: Bool = false) async throws {
        let ticket = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { turn in
                let now: Result<Void, any Error>? = lanes.withLock { lanes in
                    // Looked at under the lock, so a cancel either shows here or finds the ticket below.
                    if Task.isCancelled { return .failure(CancellationError()) }
                    guard lanes[stage, default: Lane(free: 1)].free == 0 else {
                        lanes[stage, default: Lane(free: 1)].free -= 1
                        return .success(())
                    }
                    let place = ahead ? lanes[stage]?.waiting.firstIndex { !$0.ahead } : nil
                    lanes[stage, default: Lane(free: 1)].waiting.insert((ticket, ahead, turn), at: place ?? lanes[stage]?.waiting.endIndex ?? 0)
                    return nil
                }
                if let now { turn.resume(with: now) }
            }
        } onCancel: {
            let turn = lanes.withLock { lanes in
                lanes[stage]?.waiting.firstIndex { $0.ticket == ticket }.flatMap { lanes[stage]?.waiting.remove(at: $0).turn }
            }
            turn?.resume(throwing: CancellationError())
        }
    }

    /// How many are waiting for a place now.
    func waiting(_ stage: RecordingStage) -> Int { lanes.withLock { $0[stage]?.waiting.count ?? 0 } }

    /// Gives the place back, or to whoever is next. Only once the work has really let go.
    func leave(_ stage: RecordingStage) {
        let next = lanes.withLock { lanes -> CheckedContinuation<Void, any Error>? in
            if lanes[stage]?.waiting.isEmpty == false { return lanes[stage]?.waiting.removeFirst().turn }
            lanes[stage]?.free += 1
            return nil
        }
        next?.resume()
    }
}
