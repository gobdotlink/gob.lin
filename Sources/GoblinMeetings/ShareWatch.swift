import Foundation

extension CallShare {
    /// You are the one sharing: the system log has the call app capturing a window or display (in any app or language,
    /// even when the page's own words weren't read), the browser's sharing bar names a tab, or the call page says so.
    public func isOwn(surface: CapturedSurface?) -> Bool { surface != nil || sharedTab != nil || (active && isSelf) }

    /// What to watch for the share, or nil for nothing; `surface` is what the system log says the call app is capturing.
    /// - Your own share, with your own shares kept: the very window or display being captured; else a shared tab while
    ///   it's on show, in the one browser window with its title. A tab in the background, or an own share with nothing
    ///   found, is never guessed at.
    /// - Someone else's: the call window, while the call shows in it. With the call page out of sight (another tab) the
    ///   window holds what you switched to, so watching pauses until it's back.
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
        guard active, callVisible else { return nil }
        return .callWindow(pid: pid, title: windowTitle)
    }
}
