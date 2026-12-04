import Foundation
import os

/// The most memory the app held while this was alive, read twice a second: an iPhone ends an app that takes too much,
/// so a processed meeting says how close it came.
final class PeakMemory: Sendable {
    private let peak: OSAllocatedUnfairLock<UInt64>
    private let sampler: Task<Void, Never>

    init() {
        let peak = OSAllocatedUnfairLock(initialState: Self.footprint)
        self.peak = peak
        sampler = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                let now = Self.footprint
                peak.withLock { $0 = max($0, now) }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    deinit { sampler.cancel() }

    var megabytes: Double { Double(max(peak.withLock { $0 }, Self.footprint)) / 1_048_576 }

    /// What the system counts against the app's memory limit.
    static var footprint: UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
