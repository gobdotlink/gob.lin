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
    }

    /// Meet's "Present now" button is there whenever nobody presents, so it says nothing. "You're presenting" can go on
    /// with what's shown ("You're presenting a tab").
    static let meet = Phrases(
        own: ["you are presenting", "you're presenting( .+)?"],
        ownControls: ["stop presenting"],
        others: ["(?<name>.+) is presenting", "(?<name>.+) \\(presentation\\)", "(?<name>.+) \\(presenting\\)",
                 "(?<name>.+)'s presentation"])

    static let zoom = Phrases(
        own: ["you are screen sharing"],
        ownControls: ["stop share", "pause share"],
        others: ["you are viewing (?<name>.+)'s screen", "(?<name>.+)'s screen"],
        otherControls: ["view options"])

    static let slack = Phrases(
        own: ["you're sharing your screen"],
        ownControls: ["stop sharing"],
        others: ["(?<name>.+) is sharing their screen", "(?<name>.+) is sharing"])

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
            return host == "zoom.us" || host.hasSuffix(".zoom.us") ? zoom : nil
        }
    }

    private static func regex(_ pattern: String) -> Regex<AnyRegexOutput> {
        try! Regex(pattern.replacingOccurrences(of: "'", with: "['’]")).ignoresCase()
    }

    /// Where a draft chat message is typed: never a share's words.
    private static let textEntry: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox"]

    /// What the windows read in one pass say: your own share in any window first, else the first window that shows
    /// someone else's, else `.none`. `me` is your name in the call, when known, so a share naming you is yours.
    static func share(in windows: [(title: String, lines: [String], phrases: Phrases)], me: String?) -> CallShare {
        var other: CallShare?
        for window in windows {
            guard var found = share(window.lines, phrases: window.phrases, me: me) else { continue }
            found.windowTitle = window.title
            if found.isSelf { return found }
            other = other ?? found
        }
        return other ?? .none
    }

    /// What one window's lines say, or nil when they say nothing about sharing. Your own share's words anywhere win,
    /// since the call app may name you in a tile ("<your name> (Presentation)") by a name `me` doesn't know.
    static func share(_ lines: [String], phrases: Phrases, me: String?) -> CallShare? {
        let elements: [(role: String, parts: [String])] = lines.compactMap { line in
            let role = AccessibilityProbe.parse(line).role
            guard !textEntry.contains(role), let colon = line.firstIndex(of: ":") else { return nil }
            let parts = line[line.index(after: colon)...].components(separatedBy: " | ")
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " .!")) }
            return (role, parts)
        }
        func controlSays(_ phrases: [String]) -> Bool {
            elements.contains { element in
                guard AccessibilityProbe.controlRoles.contains(element.role) else { return false }
                let text = element.parts.joined(separator: " | ").lowercased().replacingOccurrences(of: "’", with: "'")
                return phrases.contains { AccessibilityProbe.isControl(text, $0) }
            }
        }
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
        guard !name.isEmpty, name.count <= 60, !name.contains(":") else { return nil }
        return name
    }

    /// Keeps a share through a pass or two that misses its words, and ends it once they've been gone `endsAfter`.
    /// A browser switched to another tab stops showing the page, which ends the share too.
    struct Tracker {
        static let endsAfter: TimeInterval = 3
        private(set) var share = CallShare.none
        private var seen = Date.distantPast

        mutating func update(_ reading: CallShare, at date: Date) {
            if reading.active {
                share = reading
                seen = date
            } else if share.active, date.timeIntervalSince(seen) >= Self.endsAfter {
                share = .none
            }
        }
    }
}
