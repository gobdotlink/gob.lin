#if os(macOS)
import AppKit
import Foundation
import os

/// The running apps for the detector's poll. Reading them asks LaunchServices about every app on the main thread, so
/// they're read again only after `NSWorkspace` says the list changed, after `readAgain`, and every `refreshInterval`th poll.
@MainActor final class RunningAppList {
    static let refreshInterval = 30

    private let read: @MainActor () -> [AudioClientApp.Running]
    private var apps: [AudioClientApp.Running] = []
    private var pollsSinceRead = 0
    private let changed = OSAllocatedUnfairLock(initialState: true)
    private var observation: NSKeyValueObservation?

    init(read: @escaping @MainActor () -> [AudioClientApp.Running] = { AudioClientApp.running() }) {
        self.read = read
        // Not the launch and quit notifications: those leave out apps without a Dock icon.
        observation = NSWorkspace.shared.observe(\.runningApplications) { [changed] _, _ in changed.withLock { $0 = true } }
    }

    /// The next `current()` reads the apps again, whatever `NSWorkspace` said.
    func readAgain() { changed.withLock { $0 = true } }

    func current() -> [AudioClientApp.Running] {
        pollsSinceRead += 1
        let isStale = changed.withLock { changed in
            defer { changed = false }
            return changed
        }
        if isStale || pollsSinceRead >= Self.refreshInterval {
            apps = read()
            pollsSinceRead = 0
        }
        return apps
    }
}
#endif
