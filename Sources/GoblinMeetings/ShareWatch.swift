#if os(macOS)
import Foundation

extension CallShare {
    /// You are the one sharing: the system log has the call app capturing a window or display (in any app or language,
    /// even when the page's own words weren't read), the browser's sharing bar names a tab, or the call page says so.
    public func isOwn(surface: CapturedSurface?) -> Bool { surface != nil || sharedTab != nil || (active && isSelf) }

    /// What to watch for the share, or nil for nothing; `surface` is what the system log says the call app is capturing.
    /// - Your own share, with your own shares kept: the very window or display being captured; else a shared tab while
    ///   it's on show, in the one browser window with its title. A tab in the background, or an own share with nothing
    ///   found, is never guessed at.
    /// - Someone else's: the call window, while the call shows in it, cropped to the share's tile where the page has one
    ///   (nothing until the tile is found). With the call page out of sight (another tab) the window holds what you
    ///   switched to, so watching pauses until it's back.
    public func watchTarget(callPID pid: pid_t, includeOwn: Bool, surface: CapturedSurface?) -> ScreenShareTarget? {
        if isOwn(surface: surface) {
            guard includeOwn else { return nil }
            switch surface {
            case .window(let id): return .window(id)
            case .display(let id): return .display(id)
            case nil:
                guard let sharedTab, sharedTab.visible else { return nil }
                return .sharedTab(pid: pid, title: sharedTab.windowTitle)
            }
        }
        guard active, callVisible, !inTile || tile != nil else { return nil }
        return .callWindow(pid: pid, title: windowTitle, crop: tile)
    }
}

/// A share the call shows that no capture runs for, said once in events.log so a miss shows without the raw log.
/// A share counts once it has been seen `after` with no capture running at any point; a capture that ran and then
/// stopped is the recorder's to report.
public struct UnkeptShare: Sendable {
    /// Long enough for a capture to start, or retry once.
    public static let after: TimeInterval = 10
    private var since: Date?
    /// Said already, or a capture ran, during this share.
    private var settled = false

    public init() {}

    /// One tick. `seen` is whether the call shows a share (`CallShare.isSeen`), `capturing` whether a capture runs.
    /// True once per share, when its line is due.
    public mutating func update(seen: Bool, capturing: Bool, at date: Date) -> Bool {
        guard seen else {
            since = nil
            settled = false
            return false
        }
        if since == nil { since = date }
        if capturing { settled = true }
        guard !settled, let since, date.timeIntervalSince(since) >= Self.after else { return false }
        settled = true
        return true
    }
}

extension CallShare {
    /// Someone's share, or yours, is showing: what `watchTarget` would watch if it could.
    public func isSeen(surface: CapturedSurface?) -> Bool { active || isOwn(surface: surface) }

    /// The events.log line for a share that nothing is captured of (`UnkeptShare`), with why. Names no one.
    public func unkeptNote(includeOwn: Bool, surface: CapturedSurface?, target: ScreenShareTarget?) -> String {
        let own = isOwn(surface: surface)
        let reason: String
        if target != nil {
            reason = "the capture didn't start"
        } else if own {
            if !includeOwn {
                reason = "your own shares aren't kept"
            } else if let sharedTab, !sharedTab.visible {
                reason = "the tab you share isn't on show"
            } else {
                reason = "couldn't tell which window or screen you share"
            }
        } else if callVisible, inTile {
            reason = "couldn't find the shared screen in the call page"
        } else {
            reason = "the call isn't on show"
        }
        return "shared screens: \(own ? "your" : "someone's") share showed for \(Int(UnkeptShare.after)) s with nothing captured; \(reason)"
    }
}
#endif
