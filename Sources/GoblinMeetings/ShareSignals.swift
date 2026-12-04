#if os(macOS)
import Foundation

/// Whether a call window says someone is sharing their screen, by the call app's own words, from one pass's lines
/// ("<depth> <role>/<subrole>: <text>", as `AccessibilityProbe` reads them). Each phrase must be a whole part of an
/// element's text (parts are joined with " | "), case aside, so a chat line that only mentions presenting says nothing.
/// Only the call app's own table is used, so another app's phrase in a chat message can't count.
/// The phrases are guesses not yet seen in a real call: correct them in the tables below from a raw accessibility log
/// (`MeetingStorage.debugLogKey`) taken during a share.
enum ShareSignals {
    /// One call app's phrases. `'` also matches `’`.
    struct Phrases: Sendable {
        /// Your own share, said by any element but text entry; regular expressions.
        var own: [String] = []
        /// Your own share, said only by a control (`AccessibilityProbe.controlRoles`), maybe with its shortcut.
        var ownControls: [String] = []
        /// Someone's share, with `(?<name>.+)` where the call app names who; regular expressions, earlier ones first,
        /// so "you are viewing <name>'s screen" names the sharer before "<name>'s screen" could take "You are viewing
        /// <name>" for one.
        var others: [String] = []
        /// Someone else's share, said only by a control, which doesn't name them.
        var otherControls: [String] = []
        /// Controls only the tile showing someone else's share has, there whether or not the pointer is over it: when
        /// the page has them, only that tile is kept (`tile(control:holders:)`), never the whole window.
        var tileControls: [String] = []
    }

    /// Meet's "Present now" button is there whenever nobody presents, so it says nothing. "You're presenting" can go on
    /// with what's shown ("You're presenting a tab"). Every tile's mute button reads "You can't unmute someone else's
    /// presentation" on the presentation, so "'s presentation" goes last and never names "someone else". The
    /// presentation's tile alone has "Open in new window" and "Enter full screen" all the time; its pin button shows
    /// only under the pointer.
    static let meet = Phrases(
        own: ["you are presenting", "you're presenting( .+)?"],
        ownControls: ["stop presenting"],
        others: ["(?<name>.+) is presenting", "(?<name>.+) \\(presentation\\)", "(?<name>.+) \\(presenting(, .+)?\\)",
                 "(?<name>.+)'s presentation (to|from) your main screen", "(?<name>.+)'s presentation"],
        tileControls: ["open in new window", "enter full screen", "exit full screen"])

    static let zoom = Phrases(
        own: ["you are screen sharing"],
        ownControls: ["stop share", "pause share"],
        others: ["you are viewing (?<name>.+)'s screen", "(?<name>.+)'s screen"],
        otherControls: ["view options"])

    static let slack = Phrases(
        own: ["you're sharing your screen"],
        ownControls: ["stop sharing"],
        others: ["(?<name>.+) is sharing their screen", "(?<name>.+) is sharing"])

    /// Teams in a browser, as seen in a real call: during your own share the toolbar's "Share" button reads "Stop
    /// sharing". Its "Shared content view" landmark is there whether or not anyone shares, so it says nothing. A tab
    /// you share is also found by the browser's own bar (`sharedTab`), which makes the same share yours, not a second one.
    /// TODO: someone else's share (`others`, `otherControls`) once a raw log shows how Teams words it; until then it
    /// isn't detected in Teams.
    static let teams = Phrases(ownControls: ["stop sharing"])

    /// The pages Teams meets on in a browser.
    static let teamsHosts: Set<String> = ["teams.microsoft.com", "teams.live.com", "teams.cloud.microsoft"]

    /// The table for what the probe reads: the native app's (Zoom reads the whole app, Slack its huddle windows), or in
    /// a browser the meeting page's, by its host. Nil when there's no table for it.
    static func phrases(for scope: AccessibilityScope, pageHost: String?) -> Phrases? {
        switch scope {
        case .wholeApp: return zoom
        case .callWindows(.slackHuddle): return slack
        case .nothing: return nil
        case .meetingPages:
            guard let host = pageHost?.lowercased() else { return nil }
            if host == "meet.google.com" { return meet }
            if host == "app.slack.com" { return slack }
            if teamsHosts.contains(host) { return teams }
            return host == "zoom.us" || host.hasSuffix(".zoom.us") ? zoom : nil
        }
    }

    private static func regex(_ pattern: String) -> Regex<AnyRegexOutput> {
        try! Regex(pattern.replacingOccurrences(of: "'", with: "['’]")).ignoresCase()
    }

    /// Where a draft chat message is typed: never a share's words.
    private static let textEntry: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox"]

    /// What the windows read in one pass say: your own share in any window first, else the first window that shows
    /// someone else's, else no share, with the call window's title when only one window could be read, so Keep Screen
    /// Now can find it. `me` is your name in the call, when known, so a share naming you is yours.
    /// Nil when the call couldn't be read at all: no window gave a line, as when a browser shows another tab, since
    /// Chromium exposes only the visible tab's page. That says nothing about the share.
    static func share(in windows: [(title: String, lines: [String], phrases: Phrases)], me: String?) -> CallShare? {
        guard windows.contains(where: { !$0.lines.isEmpty }) else { return nil }
        var other: CallShare?
        for window in windows {
            guard var found = share(window.lines, phrases: window.phrases, me: me) else { continue }
            found.windowTitle = window.title
            if found.isSelf { return found }
            other = other ?? found
        }
        let readable = windows.filter { !$0.lines.isEmpty }
        return other ?? CallShare(active: false, windowTitle: readable.count == 1 ? readable[0].title : nil)
    }

    /// What one window's lines say, or nil when they say nothing about sharing. Your own share's words anywhere win,
    /// since the call app may name you in a tile ("<your name> (Presentation)") by a name `me` doesn't know.
    static func share(_ lines: [String], phrases: Phrases, me: String?) -> CallShare? {
        let elements = elements(lines)
        func controlSays(_ phrases: [String]) -> Bool { Self.controlSays(phrases, in: elements) }
        // Every regular expression above has one of these words, so other parts skip them.
        let parts = elements.flatMap(\.parts).filter { part in ["present", "shar", "screen"].contains { part.lowercased().contains($0) } }
        let yours = CallShare(active: true, sharer: "You", isSelf: true)
        let own = phrases.own.map(regex)
        if controlSays(phrases.ownControls) || parts.contains(where: { part in own.contains { (try? $0.wholeMatch(in: part)) != nil } }) {
            return yours
        }
        var other: CallShare?
        for pattern in phrases.others.map(regex) {
            for part in parts {
                guard let match = try? pattern.wholeMatch(in: part), let name = match["name"]?.substring.map(String.init),
                      let sharer = sharerName(name) else { continue }
                if sharer.caseInsensitiveCompare("You") == .orderedSame || sharer.caseInsensitiveCompare(me ?? "") == .orderedSame {
                    return yours
                }
                other = other ?? CallShare(active: true, sharer: sharer)
            }
        }
        if let other { return other }
        return controlSays(phrases.otherControls) ? CallShare(active: true) : nil
    }

    /// Each line's role and the parts of its text as written, trimmed of " .!"; text entry is left out.
    private static func elements(_ lines: [String]) -> [(role: String, parts: [String])] {
        lines.compactMap { line in
            let role = AccessibilityProbe.parse(line).role
            guard !textEntry.contains(role), let colon = line.firstIndex(of: ":") else { return nil }
            let parts = line[line.index(after: colon)...].components(separatedBy: " | ")
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " .!")) }
            return (role, parts)
        }
    }

    private static func controlSays(_ phrases: [String], in elements: [(role: String, parts: [String])]) -> Bool {
        elements.contains { element in
            guard AccessibilityProbe.controlRoles.contains(element.role) else { return false }
            let text = element.parts.joined(separator: " | ").lowercased().replacingOccurrences(of: "’", with: "'")
            return phrases.contains { AccessibilityProbe.isControl(text, $0) }
        }
    }

    /// A browser's own sharing bar, read outside its pages, while you share one of its tabs. In the shared tab it reads
    /// "Sharing this tab" (Chromium: "Sharing this tab to <origin>") with a "Stop Sharing" button; in the window's
    /// other tabs, "Sharing <title> | <site> — <host>" (Chromium: "Sharing <origin> to <origin>") with "Share This Tab"
    /// ("Share this tab instead"), or a "View tab: <title>" button. The words must sit beside the bar's own button, so a
    /// tab merely titled "Sharing …" says nothing.
    enum TabBar {
        static let here = ["sharing this tab( to .+)?"]
        static let hereControls = ["stop sharing"]
        /// Earlier first: the stock wording names origins, not the tab's title.
        static let elsewhere = ["sharing \\S+ to \\S+", "sharing (?<title>.+)"]
        static let elsewhereControls = ["share this tab", "share this tab instead"]
        static let viewTab = "view tab: (?<title>.+)"
    }

    /// The tab you're sharing, from each browser window's title and its lines outside the pages, shallowest first.
    /// A window showing the shared tab wins over one that only names it.
    static func sharedTab(in windows: [(title: String, lines: [String])]) -> CallShare.SharedTab? {
        let here = TabBar.here.map(regex), elsewhere = TabBar.elsewhere.map(regex), viewTab = regex(TabBar.viewTab)
        var named: CallShare.SharedTab?
        for window in windows {
            let elements = elements(window.lines)
            let parts = elements.flatMap(\.parts)
            func says(_ pattern: Regex<AnyRegexOutput>) -> Bool { parts.contains { (try? pattern.wholeMatch(in: $0)) != nil } }
            if here.contains(where: says), controlSays(TabBar.hereControls, in: elements) {
                return CallShare.SharedTab(windowTitle: window.title, visible: true)
            }
            guard named == nil else { continue }
            func title(_ match: Regex<AnyRegexOutput>.Match?) -> String? { match?["title"]?.substring.map(String.init) }
            if controlSays(TabBar.elsewhereControls, in: elements),
               let part = parts.first(where: { part in !here.contains { (try? $0.wholeMatch(in: part)) != nil }
                                                   && elsewhere.contains { (try? $0.wholeMatch(in: part)) != nil } }) {
                // The stock wording's "Sharing <origin> to <origin>" names no title.
                let stock = (try? elsewhere[0].wholeMatch(in: part)) != nil
                named = CallShare.SharedTab(windowTitle: window.title, visible: false,
                                            title: stock ? nil : title(try? elsewhere[1].wholeMatch(in: part)))
            } else if let match = elements.filter({ AccessibilityProbe.controlRoles.contains($0.role) }).flatMap(\.parts)
                        .lazy.compactMap({ try? viewTab.wholeMatch(in: $0) }).first {
                named = CallShare.SharedTab(windowTitle: window.title, visible: false, title: title(match))
            }
        }
        return named
    }

    /// What a tile's buttons put before the name: "Pin Alex Kim's presentation", "More options for Alex Kim's presentation".
    private static let controlPrefixes = ["more options for ", "pin ", "unpin ", "show ", "hide ", "mute ", "remove ",
                                          "spotlight ", "remove spotlight from ", "maximize ", "minimize "]

    /// A name as the call app wrote it, less a tile button's verb, or nil when it can't be one: empty, a sentence's
    /// length, or a chat line ("Alex: Sam is presenting").
    private static func sharerName(_ name: String) -> String? {
        var name = name.trimmingCharacters(in: .whitespaces)
        if let prefix = controlPrefixes.sorted(by: { $0.count > $1.count }).first(where: {
            name.range(of: $0, options: [.anchored, .caseInsensitive]) != nil
        }) {
            name = String(name.dropFirst(prefix.count))
        }
        guard !name.isEmpty, name.count <= 60, !name.contains(":"), !name.localizedCaseInsensitiveContains("someone else") else {
            return nil
        }
        return name
    }

    /// The smallest tile worth keeping, in points: anything smaller is too small to read (`ScreenSignatureReader`).
    static let smallestTile = CGSize(width: 160, height: 90)

    /// The tile a share shows in, from the frame of one of its `tileControls` and the frames of the elements holding
    /// that control, nearest first (all in screen points): the nearest at least three times the control's size each
    /// way, past the bar of buttons it sits in, and no smaller than `smallestTile`. Nil when none is.
    static func tile(control: CGRect, holders: [CGRect]) -> CGRect? {
        holders.first {
            $0.width >= max(control.width * 3, smallestTile.width) && $0.height >= max(control.height * 3, smallestTile.height)
        }
    }

    /// Keeps a share through a pass or two that misses its words, and ends it once passes that could read the call
    /// haven't shown them for `endsAfter`. While the call can't be read, such as a browser switched to the tab being
    /// presented, the share carries on as it was with `callVisible` false: only the call's own page can end it.
    struct Tracker {
        static let endsAfter: TimeInterval = 3
        private(set) var share = CallShare.none
        private var seen = Date.distantPast
        /// When the share's tile was last found, so a missed pass keeps it for `endsAfter` and no longer.
        private var tileSeen = Date.distantPast

        /// `reading` is nil for a pass that couldn't read the call. `tab` is the tab the browser's sharing bar says
        /// you're sharing: your own share whether or not the call's page can be read, since you're often on that tab.
        /// The bar is always readable, so a tab share ends once it has been gone `endsAfter`, the call's page aside.
        mutating func update(_ reading: CallShare?, tab: CallShare.SharedTab? = nil, at date: Date) {
            if let tab {
                share = CallShare(active: true, sharer: "You", isSelf: true, windowTitle: reading?.windowTitle ?? share.windowTitle,
                                  callVisible: reading != nil, sharedTab: tab)
                seen = date
                return
            }
            if share.sharedTab != nil {
                if let reading, reading.active {
                    share = reading
                    seen = date
                } else if date.timeIntervalSince(seen) >= Self.endsAfter {
                    share = .none
                }
                share.callVisible = reading != nil
                return
            }
            guard var reading else {
                share.callVisible = false
                // The wait to end starts again once the call can be read, so a page come back to gets its own passes.
                seen = date
                return
            }
            if reading.active { seen = date }
            // A pass or two that miss the tile keep the one found before, so the crop holds rather than the capture
            // stopping; past `endsAfter` it's gone (moved, popped out), and nothing is kept until it's found again.
            if reading.tile != nil {
                tileSeen = date
            } else if reading.inTile, share.inTile, share.active, !share.isSelf, share.sharer == reading.sharer,
                      date.timeIntervalSince(tileSeen) < Self.endsAfter {
                reading.tile = share.tile
            }
            // A share kept through a pass that misses its words keeps its `callVisible`: one last seen while the call
            // was out of sight stays out of sight until its words are read again, so the plain call isn't kept for it.
            if reading.active || !share.active || date.timeIntervalSince(seen) >= Self.endsAfter { share = reading }
        }
    }
}
#endif
