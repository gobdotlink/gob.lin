#if os(macOS)
import AppKit
import ApplicationServices
import Foundation

/// Reads the call app's Accessibility tree about once a second for its mute state, who's in the call and whether
/// someone is sharing their screen (`share`, by `ShareSignals`). Keeps
/// mute.jsonl and participants.json; the window's raw text goes to accessibility.jsonl only with `MeetingStorage.debugLogging` on, for test captures.
/// The call app's `AccessibilityScope` says which windows and elements are walked.
/// Made without a folder (while a call is offered) it keeps mute changes in memory and writes nothing, not even the
/// raw log, until `attach` gives it the recording's folder.
public final class AccessibilityProbe: @unchecked Sendable {
    public let pid: pid_t
    private let scope: AccessibilityScope
    private let readsCallState: Bool
    private let queue = DispatchQueue(label: "gob.lin.meetings.ax-probe", qos: .utility)
    /// The browser's own windows are dumped here for test captures, apart from the call's passes so they never wait on it.
    private let chromeQueue = DispatchQueue(label: "gob.lin.meetings.ax-probe.chrome", qos: .utility)
    private let lock = NSLock()
    private var running = false
    private var previous: Set<String> = []
    private var lastFull = Date.distantPast
    private var enhancedWasSet: Bool?
    private var manualWasSet: Bool?
    nonisolated(unsafe) private static let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                                     kAXValueAttribute, kAXIdentifierAttribute, kAXChildrenAttribute] as [CFString]

    /// The recording's files. Nil until `attach`: nothing is written.
    private struct Files {
        let mute: URL
        let participants: URL
        /// accessibility.jsonl, or nil when the raw log is off.
        let raw: URL?
    }

    private var files: Files?
    /// Mute changes made before `attach`, as mute.jsonl would have them.
    private var unwritten: [(t: Double, muted: Bool, unknown: Bool)] = []
    private var collector = MeetingParticipants.Collector()
    private var savedParticipants = MeetingParticipants()
    private var sessionStart: Date
    private var muted: Bool?
    /// When a pass first saw no mute signal while the state was known; it goes unknown `staleAfter` later.
    private var signalLostAt: Date?
    private var timeline = MuteTimeline()
    private var shares = ShareSignals.Tracker()
    /// The host of the meeting page found in the window being walked, which picks the share phrases in a browser.
    private var pageHost: String?
    /// That page's `ShareSignals.Phrases.tileControls`, and the tile they found in the window being walked.
    private var tileControls: [String] = []
    private var tile: CGRect?
    /// For the raw log: the frames the tile was picked from, the control's first, then its holders nearest first.
    private var tileFrames: [CGRect] = []
    /// The meeting page's own frame in the window being walked: a page with no tile rule is kept whole, but only the
    /// page, never the browser's tabs and toolbars around it.
    private var pageFrame: CGRect?

    public convenience init(pid: pid_t, isBrowser: Bool, directory: URL, sessionStart: Date,
                            rawLog: Bool = MeetingStorage.debugLogging) {
        self.init(pid: pid, scope: isBrowser ? .meetingPages : .wholeApp, readsCallState: true, directory: directory,
                  sessionStart: sessionStart, rawLog: rawLog)
    }

    public convenience init(pid: pid_t, app: CallApp, directory: URL?, sessionStart: Date,
                            rawLog: Bool = MeetingStorage.debugLogging) {
        self.init(pid: pid, scope: app.scope, readsCallState: app.readsCallState, directory: directory,
                  sessionStart: sessionStart, rawLog: rawLog)
    }

    /// `readsCallState` false leaves mute unknown whatever the windows say: the app's phrases aren't
    /// known, and a chat line that happened to read "Unmute my audio" mustn't take your mic lines out.
    /// A nil `directory` keeps everything in memory until `attach`.
    public init(pid: pid_t, scope: AccessibilityScope, readsCallState: Bool, directory: URL?, sessionStart: Date,
                rawLog: Bool = MeetingStorage.debugLogging) {
        self.pid = pid
        self.scope = scope
        self.readsCallState = readsCallState
        self.sessionStart = sessionStart
        if let directory { attach(directory: directory, sessionStart: sessionStart, rawLog: rawLog) }
    }

    /// Starts writing into the recording's folder, with times from `sessionStart`. The mute changes read so far move
    /// onto that clock and go into mute.jsonl first; a change from before it becomes the state at 0. Participants seen
    /// so far are saved on the next pass. Only the first call does anything.
    public func attach(directory: URL, sessionStart start: Date, rawLog: Bool) {
        let raw = rawLog ? directory.appendingPathComponent(MeetingStorage.accessibilityFile) : nil
        let files = Files(mute: directory.appendingPathComponent(MeetingStorage.muteFile),
                          participants: directory.appendingPathComponent(MeetingStorage.participantsFile), raw: raw)
        lock.withLock {
            guard self.files == nil else { return }
            let shift = sessionStart.timeIntervalSince(start)
            let moved = unwritten.map { (t: $0.t + shift, muted: $0.muted, unknown: $0.unknown) }
            let before = moved.last { $0.t < 0 }.map { (t: 0.0, muted: $0.muted, unknown: $0.unknown) }
            let lines = (before.map { [$0] } ?? []) + moved.filter { $0.t >= 0 }
            var rebuilt = MuteTimeline()
            for line in lines { rebuilt.record(line.muted, at: line.t) }
            timeline = rebuilt
            unwritten = []
            sessionStart = start
            if let raw {
                FileManager.default.createFile(atPath: raw.path, contents: nil)
                if scope == .meetingPages { FileManager.default.createFile(atPath: Self.chromeURL(raw).path, contents: nil) }
            }
            let text = lines.map { Self.muteLine(muted: $0.muted, unknown: $0.unknown, at: $0.t) }.joined()
            FileManager.default.createFile(atPath: files.mute.path, contents: Data(text.utf8))
            self.files = files
        }
    }

    /// How long a mute state lasts once the call app stops showing any sign of it (a browser switched to another
    /// tab, a toolbar hidden): then it's unknown, and nothing more is left out.
    public static let staleAfter: TimeInterval = 30

    /// Roles a toolbar control has: only these can say the mute state with a toolbar phrase, so a chat line or a
    /// caption that happens to read "turn on microphone" says nothing.
    static let controlRoles: Set<String> = ["AXButton", "AXCheckBox", "AXMenuButton", "AXPopUpButton", "AXRadioButton",
                                            "AXToggle", "AXSwitch"]

    /// One logged line, "<depth> <role>/<subrole>: <text>", as its role and lowercased text.
    static func parse(_ line: String) -> (role: String, text: String) {
        let parts = line.split(separator: ":", maxSplits: 1)
        let text = parts.count == 2 ? parts[1].lowercased().trimmingCharacters(in: .whitespaces) : ""
        let head = parts.first.map(String.init) ?? ""
        let roleAndSubrole = head.split(separator: " ", maxSplits: 1).last.map(String.init) ?? ""
        return (roleAndSubrole.split(separator: "/", maxSplits: 1).first.map(String.init) ?? "", text)
    }

    /// The call's own mute state, strongest signal first. Zoom: the toolbar button "Unmute my audio" / "Mute my
    /// audio", the "You are muted now" banner, and the self tile "<my name>, Computer audio muted" (other people's
    /// tiles say the same about them, so the self name comes from "<name> (Host, me)" or the account
    /// button "Zoom, <name>, In a Zoom Meeting"). Meet: the "Turn on microphone" / "Turn off microphone" button.
    /// Teams, on its own pages (`site`): the "Unmute mic" / "Mute mic" button, only as an AXButton, since the lobby's
    /// "Mute mic" switch keeps its label whichever way it's set.
    /// Toolbar phrases count only on a control (`controlRoles`), and the banner only as a whole element's text.
    /// Order-free, since a snapshot replayed from diffs has no order.
    public static func muteState<S: Sequence>(_ lines: S, site: MeetingSite? = nil) -> Bool? where S.Element == String {
        let elements = lines.map(parse)
        let texts = elements.map(\.text)
        let controls = elements.filter { controlRoles.contains($0.role) }.map(\.text)
        let rules: [(String, Bool)] = [("unmute my audio", true), ("mute my audio", false),
                                       ("turn on microphone", true), ("turn off microphone", false)]
        let buttons = site == .teams ? elements.filter { $0.role == "AXButton" }.map(\.text) : []
        let teamsRules: [(String, Bool)] = [("unmute mic", true), ("mute mic", false)]
        // A participant's name can read like a control ("More options for Unmute my audio", or a tile's button named
        // "Unmute my audio"), so controls that disagree say nothing, and the signals below decide.
        let said = Set(rules.filter { phrase, _ in controls.contains { isControl($0, phrase) } }.map(\.1)
            + teamsRules.filter { phrase, _ in buttons.contains { isControl($0, phrase) } }.map(\.1))
        if said.count == 1, let muted = said.first { return muted }
        // An element's text joins its title, description, value and identifier with " | ".
        let banner = texts.contains { text in
            text.components(separatedBy: " | ").contains { $0.trimmingCharacters(in: CharacterSet(charactersIn: " .!")) == "you are muted now" }
        }
        if banner { return true }
        var me: String?
        for text in texts {
            if let range = text.range(of: " (host, me)") ?? text.range(of: " (me)") { me = String(text[..<range.lowerBound]); break }
            if text.hasPrefix("zoom, "), text.contains(", in a zoom meeting") {
                me = text.dropFirst(6).components(separatedBy: ", in a zoom meeting").first
            }
        }
        guard let me, !me.isEmpty else { return nil }
        // The self tile reads "<me>, Computer audio muted" or "<me> (Host, me), Computer audio muted".
        func selfTile(_ text: String, _ state: String) -> Bool {
            // The state is looked for only after the name: a name can itself read ", computer audio muted".
            guard text.hasPrefix(me) else { return false }
            let afterName = text.index(text.startIndex, offsetBy: me.count)
            guard let range = text.range(of: ", computer audio " + state, range: afterName..<text.endIndex) else { return false }
            let between = text[afterName..<range.lowerBound]
            return between.isEmpty || (between.hasPrefix(" (") && between.hasSuffix(")"))
        }
        if texts.contains(where: { selfTile($0, "unmuted") }) { return false }
        if texts.contains(where: { selfTile($0, "muted") }) { return true }
        return nil
    }

    /// Whether one part of a control's text is the phrase itself, or the phrase and its shortcut ("turn on microphone
    /// (⌘ + d)"). The phrase inside a longer label, such as "more options for unmute my audio", isn't the control.
    static func isControl(_ text: String, _ phrase: String) -> Bool {
        text.components(separatedBy: " | ").contains { part in
            let part = part.trimmingCharacters(in: CharacterSet(charactersIn: " .!"))
            guard part.hasPrefix(phrase) else { return false }
            let shortcut = part.dropFirst(phrase.count).trimmingCharacters(in: .whitespaces)
            return shortcut.isEmpty || (shortcut.hasPrefix("(") && shortcut.hasSuffix(")") && shortcut.contains { "⌘⌥⇧⌃+".contains($0) })
        }
    }

    /// Replays a recording's accessibility log into mute.jsonl, for logs taken before the rules changed. A recording
    /// without the raw log keeps its mute.jsonl as it is, and nil comes back.
    public static func rebuildMuteLog(directory: URL, sessionStart: Date) throws -> Int? {
        let logURL = directory.appendingPathComponent(MeetingStorage.accessibilityFile)
        guard FileManager.default.fileExists(atPath: logURL.path) else { return nil }
        let text = try String(contentsOf: logURL, encoding: .utf8)
        var current: Set<String> = []
        var state: Bool?
        var lostAt: Double?
        var output = ""
        var changes = 0
        for line in text.split(separator: "\n") {
            guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let t = row["t"] as? Double else { continue }
            // The same expiry as a live recording: no sign of the state for `staleAfter`, and it's unknown.
            if let lost = lostAt, state != nil, t >= lost + staleAfter {
                if state == true {
                    changes += 1
                    output += Self.muteLine(muted: false, unknown: true, at: lost + staleAfter - sessionStart.timeIntervalSince1970)
                }
                state = nil
                lostAt = nil
            }
            // Rows that only note sharing or an error don't describe the window.
            guard row["lines"] != nil || row["added"] != nil || row["removed"] != nil else { continue }
            if let lines = row["lines"] as? [String] { current = Set(lines) }
            current.subtract((row["removed"] as? [String]) ?? [])
            current.formUnion((row["added"] as? [String]) ?? [])
            // The pass's meeting pages, or for a log from before rows kept them, the page's own title line.
            let site = (row["hosts"] as? [String]).map { $0.lazy.compactMap(AccessibilityScope.site(host:)).first }
                ?? MeetingSite.inLog(current)
            if let muted = muteState(current, site: site) {
                lostAt = nil
                if muted != state {
                    state = muted
                    changes += 1
                    output += Self.muteLine(muted: muted, at: t - sessionStart.timeIntervalSince1970)
                }
            } else if state != nil, lostAt == nil {
                lostAt = t
            }
        }
        try output.write(to: directory.appendingPathComponent(MeetingStorage.muteFile), atomically: true, encoding: .utf8)
        return changes
    }

    /// What the call window says about screen sharing as of the last pass; `.none` until it says anything.
    public var share: CallShare { lock.withLock { shares.share } }

    /// The call's mute state as last read, or nil before the call app showed one.
    public var isMuted: Bool? { lock.withLock { muted } }

    /// Every mute change so far, on the session's clock: what mute.jsonl holds.
    public var muteTimeline: MuteTimeline { lock.withLock { timeline } }

    /// How long one Accessibility message to the call app may take; a pass that hits it stops early and tries again.
    static let messagingTimeout: Float = 0.5

    /// Starts reading on the probe's own queue; nothing here sends the call app a message on the caller's thread.
    public func start() {
        guard AXIsProcessTrusted() else {
            append(["t": Date().timeIntervalSince1970, "error": "Accessibility permission is off"])
            return
        }
        // Nothing to read: mute stays unknown and nothing is walked.
        if scope == .nothing { return }
        lock.withLock { running = true }
        queue.async { [self] in
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, Self.messagingTimeout)
            if scope == .meetingPages {
                // Chrome builds its web accessibility tree only for assistive clients.
                var value: CFTypeRef?
                AXUIElementCopyAttributeValue(app, "AXEnhancedUserInterface" as CFString, &value)
                enhancedWasSet = (value as? Bool) ?? false
                AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            }
            if scope.needsManualAccessibility {
                var value: CFTypeRef?
                AXUIElementCopyAttributeValue(app, "AXManualAccessibility" as CFString, &value)
                manualWasSet = (value as? Bool) ?? false
                AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            }
            loop(app)
        }
        if scope == .meetingPages {
            chromeQueue.async { [self] in
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, Self.messagingTimeout)
                chromeLoop(app)
            }
        }
    }

    /// Ends the loop, and any share with it; the app's Accessibility switches are put back on the probe's queue once
    /// the last pass is done.
    public func stop() {
        lock.withLock { running = false; shares = ShareSignals.Tracker() }
        queue.async { [self] in
            // The last pass may have read a share after `running` went false.
            lock.withLock { shares = ShareSignals.Tracker() }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, Self.messagingTimeout)
            if scope == .meetingPages, enhancedWasSet == false {
                AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
            }
            if scope.needsManualAccessibility, manualWasSet == false {
                AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanFalse)
            }
        }
    }

    private func loop(_ app: AXUIElement) {
        // The raw log this pass writes to: none before `attach`, and its first pass after writes the whole window.
        var logging: URL?
        while lock.withLock({ running }) {
            let started = Date()
            var read: [(title: String, lines: [String], phrases: ShareSignals.Phrases?, host: String?, tile: CGRect?,
                        page: CGRect?)] = []
            var frames: [CGRect] = []
            // Windows whose walk ran out of budget or time, for the raw log: a share's words may lie past where it stopped.
            var cut: [String] = []
            // In a browser, every window's own interface, for its sharing bar.
            var bars: [(title: String, lines: [String])] = []
            var windows: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) == .success,
               let windows = windows as? [AXUIElement] {
                for window in windows {
                    AXUIElementSetMessagingTimeout(window, Self.messagingTimeout)
                    var values: CFArray?
                    AXUIElementCopyMultipleAttributeValues(window, Self.windowAttributes, [], &values)
                    let array = (values as? [Any]) ?? []
                    func string(_ index: Int) -> String { index < array.count ? (array[index] as? String) ?? "" : "" }
                    let callWindow = CallWindow(role: string(0), subrole: string(1), title: string(2))
                    // Every window, not only those titled like a meeting: a browser window takes its visible tab's title.
                    if scope == .meetingPages { bars.append((callWindow.title, Self.readBar(window))) }
                    guard scope.reads(callWindow) else { continue }
                    var budget = scope.budget
                    var visited: Set<Int> = []
                    var windowLines: [String] = []
                    var holders: [AXUIElement] = []
                    pageHost = nil
                    tileControls = []
                    tile = nil
                    tileFrames = []
                    pageFrame = nil
                    walk(window, depth: 0, inWeb: scope.readsWholeWindow, into: &windowLines, budget: &budget, visited: &visited,
                         holders: &holders)
                    if budget == 0 { cut.append(callWindow.shape) }
                    read.append((callWindow.title, windowLines, ShareSignals.phrases(for: scope, pageHost: pageHost), pageHost, tile,
                                 pageFrame))
                    if !tileFrames.isEmpty { frames = tileFrames }
                }
            }
            let lines = read.flatMap(\.lines)
            let duration = Date().timeIntervalSince(started)
            // The meeting pages read this pass, whose own wording applies to their windows (Teams' names and mute).
            let hosts = read.compactMap(\.host)
            let site = hosts.lazy.compactMap(AccessibilityScope.site(host:)).first
            if readsCallState { updateMute(Self.muteState(lines, site: site), at: started) }
            let current = Set(lines)
            let added = lines.filter { !previous.contains($0) }
            for window in read {
                collector.add(window.lines.filter { !previous.contains($0) }, snapshot: window.lines,
                              site: AccessibilityScope.site(host: window.host))
            }
            // Read whatever `readsCallState` says: a wrong share costs a few kept frames, never the person's own lines.
            var reading = ShareSignals.share(in: read.compactMap { window in window.phrases.map { (window.title, window.lines, $0) } },
                                             me: collector.participants.me)
            // Someone else's share on a page that shows it in a tile: only the tile is kept. On a page with no tile rule,
            // the page.
            if let found = reading, found.active, !found.isSelf, let window = read.first(where: { $0.title == found.windowTitle }) {
                let inTile = window.phrases?.tileControls.isEmpty == false
                reading?.inTile = inTile
                reading?.tile = inTile ? window.tile : window.page
            }
            let (shareBefore, shareNow) = lock.withLock { () -> (CallShare, CallShare) in
                let before = shares.share
                shares.update(reading, tab: ShareSignals.sharedTab(in: bars), at: started)
                return (before, shares.share)
            }
            saveParticipantsIfChanged()
            let raw = lock.withLock { files?.raw }
            if raw != logging { logging = raw; lastFull = .distantPast }
            if raw != nil {
                let now = Date()
                if now.timeIntervalSince(lastFull) >= 60 {
                    lastFull = now
                    append(["t": now.timeIntervalSince1970, "kind": "full", "ms": Int(duration * 1_000), "lines": lines, "cut": cut,
                            "hosts": hosts])
                } else if current != previous {
                    append(["t": now.timeIntervalSince1970, "kind": "diff", "ms": Int(duration * 1_000),
                            "added": added, "removed": previous.subtracting(current).sorted(), "cut": cut, "hosts": hosts])
                }
                if shareNow != shareBefore {
                    append(["t": now.timeIntervalSince1970, "share": ["active": shareNow.active, "sharer": shareNow.sharer ?? "",
                            "self": shareNow.isSelf, "visible": shareNow.callVisible,
                            "tab": shareNow.sharedTab.map { ["window": CallWindow.titleShape($0.windowTitle), "visible": $0.visible,
                                                             "title": $0.title ?? ""] } ?? [:],
                            "window": CallWindow.titleShape(shareNow.windowTitle ?? ""),
                            "tile": shareNow.tile.map(Self.numbers) ?? [],
                            "tileFrames": frames.map(Self.numbers)]])
                }
            }
            previous = current
            Thread.sleep(forTimeInterval: max(0.5, 1 - duration))
        }
    }

    nonisolated(unsafe) private static let windowAttributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute] as CFArray

    /// In a browser only the page is walked (`AXWebArea` and below), never the tab strip or toolbar,
    /// so other tabs' titles stay out of the log. In a call window, lists and text entry are skipped.
    /// `holders` are the page's elements above this one, nearest last, for finding the share's tile.
    private func walk(_ element: AXUIElement, depth: Int, inWeb: Bool, into lines: inout [String], budget: inout Int,
                      visited: inout Set<Int>, holders: inout [AXUIElement]) {
        // Zoom's tree has cycles (the toolbar is its own descendant), so never visit an element twice.
        guard depth < 40, budget > 0, visited.insert(Int(bitPattern: CFHash(element))).inserted else { return }
        budget -= 1
        AXUIElementSetMessagingTimeout(element, Self.messagingTimeout)
        var values: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(element, Self.attributes as CFArray, [], &values)
        // The app stopped answering: end this pass rather than wait on every element left.
        if status == .cannotComplete { budget = 0; return }
        guard status == .success, let array = values as? [Any] else { return }
        func string(_ index: Int) -> String {
            guard index < array.count, let text = array[index] as? String else { return "" }
            return text.count > 160 ? String(text.prefix(160)) + "…" : text
        }
        let role = string(0), subrole = string(1)
        let text = [string(2), string(3), string(4), string(5)].filter { !$0.isEmpty }.joined(separator: " | ")
        if scope.skips(role: role, insidePage: inWeb) { return }
        // In a browser, a page counts only when its address is a meeting provider's; nothing in any other page is read.
        if scope == .meetingPages, role == "AXWebArea" {
            let url = Self.url(of: element)
            guard AccessibilityScope.isMeetingPage(url) else { return }
            pageHost = url?.host
            tileControls = ShareSignals.phrases(for: scope, pageHost: pageHost)?.tileControls ?? []
            pageFrame = Self.frame(of: element)
        }
        let inside = inWeb || role == "AXWebArea"
        if inside, !text.isEmpty { lines.append("\(depth) \(role)\(subrole.isEmpty ? "" : "/" + subrole): \(text)") }
        if tile == nil, inside, Self.controlRoles.contains(role), tileControls.contains(where: { Self.isControl(text.lowercased(), $0) }),
           let control = Self.frame(of: element) {
            var held: [CGRect] = []
            var stalled = false
            for holder in holders.reversed() {
                if let frame = Self.frame(of: holder, stalled: &stalled) { held.append(frame) }
                // The app stopped answering: stop asking, as the walk does, and pick from the frames already read.
                if stalled { budget = 0; break }
            }
            tile = ShareSignals.tile(control: control, holders: held)
            tileFrames = [control] + held
            if stalled { return }
        }
        if array.count > 6, let children = array[6] as? [AXUIElement] {
            let holds = inside && role != "AXWebArea"
            if holds { holders.append(element) }
            for child in children {
                walk(child, depth: depth + 1, inWeb: inside, into: &lines, budget: &budget, visited: &visited, holders: &holders)
            }
            if holds { holders.removeLast() }
        }
    }

    nonisolated(unsafe) private static let frameAttributes = [kAXPositionAttribute, kAXSizeAttribute] as CFArray

    /// An element's frame in screen points (top left of the main display), or nil when it doesn't give one; `stalled`
    /// is set when the app stopped answering.
    private static func frame(of element: AXUIElement) -> CGRect? {
        var stalled = false
        return frame(of: element, stalled: &stalled)
    }

    private static func frame(of element: AXUIElement, stalled: inout Bool) -> CGRect? {
        var values: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(element, frameAttributes, [], &values)
        if status == .cannotComplete { stalled = true }
        guard status == .success,
              let array = values as? [AnyObject], array.count == 2,
              CFGetTypeID(array[0]) == AXValueGetTypeID(), CFGetTypeID(array[1]) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(array[0] as! AXValue, .cgPoint, &origin), AXValueGetValue(array[1] as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }
        // Whole points, so a page's sub-point wobble doesn't move the crop every pass.
        return CGRect(origin: origin, size: size).integral
    }

    private static func numbers(_ rect: CGRect) -> [CGFloat] { [rect.minX, rect.minY, rect.width, rect.height] }

    /// A web area's address (`AXURL`), or nil when the browser doesn't give one.
    private static func url(of element: AXUIElement) -> URL? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &value) == .success, let value else { return nil }
        if CFGetTypeID(value) == CFURLGetTypeID() { return (value as! CFURL) as URL }
        return (value as? String).flatMap(URL.init(string:))
    }

    /// Applies one pass's reading. A state seen is kept; once no pass has shown one for `staleAfter`, it's unknown,
    /// and a mute that was on ends there, so a tab switched away from the call doesn't leave the mic out for good.
    func updateMute(_ state: Bool?, at date: Date) {
        lock.withLock {
            let t = date.timeIntervalSince(sessionStart)
            guard let change = muteChange(state, at: date, t: t) else { return }
            // Under the lock, so `attach` can't write mute.jsonl in between and put a change out of order.
            if let files { Self.appendMute(change.muted, unknown: change.unknown, at: t, to: files.mute) }
            else { unwritten.append((t, change.muted, change.unknown)) }
        }
    }

    /// The change one reading makes, if any. Call with the lock held.
    private func muteChange(_ state: Bool?, at date: Date, t: Double) -> (muted: Bool, unknown: Bool)? {
        if let state {
            signalLostAt = nil
            guard state != muted else { return nil }
            muted = state
            timeline.record(state, at: t)
            return (state, false)
        }
        guard muted != nil else { return nil }
        guard let lost = signalLostAt else { signalLostAt = date; return nil }
        guard date.timeIntervalSince(lost) >= Self.staleAfter else { return nil }
        let wasMuted = muted == true
        muted = nil
        signalLostAt = nil
        guard wasMuted else { return nil }
        timeline.record(false, at: t)
        return (false, true)
    }

    /// One mute.jsonl line; an expired mute is written as unmuted, marked unknown.
    static func muteLine(muted: Bool, unknown: Bool = false, at t: Double) -> String {
        "{\"t\":\(String(format: "%.2f", t)),\"muted\":\(muted)\(unknown ? ",\"unknown\":true" : "")}\n"
    }

    private static func appendMute(_ muted: Bool, unknown: Bool, at t: Double, to url: URL) {
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        // A full disk throws here rather than ending the app; the recording stops on its own audio's failed write.
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(Self.muteLine(muted: muted, unknown: unknown, at: t).utf8))
        try? handle.close()
    }

    /// participants.json follows the call as people join; written whole each time, so it's never half a file.
    private func saveParticipantsIfChanged() {
        let participants = collector.participants
        guard let url = lock.withLock({ files?.participants }), participants != savedParticipants,
              let data = try? JSONEncoder.pretty.encode(participants) else { return }
        do {
            try data.write(to: url, options: .atomic)
            savedParticipants = participants
        } catch {}
    }

    /// How far into a browser window its sharing bar is looked for, in levels from the window (0): Dia's bar sits at
    /// depth 1, Helium's (Chromium's infobar, under its vertical tab strip's layout) at depth 8. Depths 0–10 are read,
    /// leaving two levels for a Chromium browser that nests its bar deeper; Helium's tabs, at depth 11, stay unread.
    static let barDepth = 11
    /// Elements read per window per pass. The walk is breadth first, so the bar at depth d is read once every element
    /// at depths 0…d fits, whatever lies deeper; a tab's own children are skipped (`readBar`), so a long tab strip
    /// above the bar costs one element per tab.
    static let barBudget = 400

    /// One element as the sharing bar's walk reads it: its role, subrole, text ("<title> | <description> | …") and
    /// children, or why it couldn't be read.
    enum BarElement<Node> {
        case element(role: String, subrole: String, text: String, children: [Node])
        /// Couldn't be read: left out, with everything under it.
        case unreadable
        /// The app stopped answering: the walk ends with what it has.
        case stop
    }

    /// A browser window's own interface, shallowest first (breadth first, so a long tab strip can't use up the budget
    /// before the bar's level), never inside a web page. Kept in memory for the sharing bar only.
    private static func readBar(_ window: AXUIElement) -> [String] {
        readBar(window) { element in
            AXUIElementSetMessagingTimeout(element, messagingTimeout)
            var values: CFArray?
            let status = AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &values)
            if status == .cannotComplete { return .stop }
            guard status == .success, let array = values as? [Any] else { return .unreadable }
            func string(_ index: Int) -> String { index < array.count ? (array[index] as? String) ?? "" : "" }
            let text = [string(2), string(3), string(4), string(5)].filter { !$0.isEmpty }.joined(separator: " | ")
            return .element(role: string(0), subrole: string(1), text: text,
                            children: array.count > 6 ? (array[6] as? [AXUIElement]) ?? [] : [])
        }
    }

    /// The level-by-level walk behind `readBar`, over any tree `read` can open, as the probe's lines. A web page is
    /// neither logged nor entered, and a tab is logged but not entered: its close button and icons never hold the bar.
    static func readBar<Node>(_ window: Node, depth maxDepth: Int = barDepth, budget: Int = barBudget,
                              read: (Node) -> BarElement<Node>) -> [String] {
        var lines: [String] = []
        var level = [window]
        var budget = budget
        for depth in 0..<maxDepth {
            var next: [Node] = []
            for node in level {
                guard budget > 0 else { return lines }
                budget -= 1
                let role: String, subrole: String, text: String, children: [Node]
                switch read(node) {
                case let .element(r, s, t, c): (role, subrole, text, children) = (r, s, t, c)
                case .unreadable: continue
                case .stop: return lines
                }
                if role == "AXWebArea" { continue }
                if !text.isEmpty { lines.append("\(depth) \(role)\(subrole.isEmpty ? "" : "/" + subrole): \(text)") }
                if subrole != "AXTabButton" { next += children }
            }
            level = next
        }
        return lines
    }

    /// accessibility-browser.jsonl: a browser's own windows, written beside the raw log and only with it.
    static let chromeFile = "accessibility-browser.jsonl"
    private static func chromeURL(_ raw: URL) -> URL { raw.deletingLastPathComponent().appendingPathComponent(chromeFile) }

    /// For test captures only (the raw log on, a browser): about every 2 s, every window the browser has, floating
    /// bubbles and dialogs included, with its frame and its own interface (tab strip, toolbars, infobars, the "sharing"
    /// bar and bubble), but nothing inside a web page. It says which surface a share is of. One row per window, keyed by
    /// "<role>/<subrole> <title>" (with "#2"… for repeats): a full snapshot every 10 s, else only the windows that changed.
    private func chromeLoop(_ app: AXUIElement) {
        var previous: [String: (header: [String: Any], lines: [String])] = [:]
        var lastFull = Date.distantPast
        while lock.withLock({ running }) {
            let started = Date()
            var pickerOpen = false
            if let url = lock.withLock({ files?.raw.map(Self.chromeURL) }) {
                var current: [String: (header: [String: Any], lines: [String])] = [:]
                var keys: [String] = []
                // The browser, and macOS's own sharing picker, which runs in a process of its own.
                let browserName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "browser"
                let pickers = NSWorkspace.shared.runningApplications.filter(Self.isSystemPicker)
                let apps = [(app, browserName, false)] + pickers.map { picker in
                    let element = AXUIElementCreateApplication(picker.processIdentifier)
                    AXUIElementSetMessagingTimeout(element, Self.messagingTimeout)
                    return (element, picker.bundleIdentifier ?? picker.localizedName ?? "picker", true)
                }
                for (appElement, appName, isPicker) in apps {
                    var children: CFTypeRef?
                    AXUIElementCopyAttributeValue(appElement, kAXChildrenAttribute as CFString, &children)
                    for window in (children as? [AXUIElement]) ?? [] {
                        AXUIElementSetMessagingTimeout(window, Self.messagingTimeout)
                        var values: CFArray?
                        AXUIElementCopyMultipleAttributeValues(window, Self.chromeWindowAttributes, [], &values)
                        let array = (values as? [Any]) ?? []
                        func string(_ index: Int) -> String { index < array.count ? (array[index] as? String) ?? "" : "" }
                        let role = string(0), subrole = string(1), title = string(2)
                        if role == "AXMenuBar" { continue }
                        func read<T>(_ index: Int, _ type: AXValueType, into value: inout T) {
                            guard index < array.count, CFGetTypeID(array[index] as AnyObject) == AXValueGetTypeID() else { return }
                            AXValueGetValue(array[index] as! AXValue, type, &value)
                        }
                        var origin = CGPoint.zero, size = CGSize.zero
                        read(3, .cgPoint, into: &origin)
                        read(4, .cgSize, into: &size)
                        // Any window of the system picker, or a browser dialog or window about sharing (its own picker).
                        if isPicker || ["AXDialog", "AXSystemDialog"].contains(subrole) || title.localizedCaseInsensitiveContains("share") {
                            pickerOpen = true
                        }
                        var key = "\(appName) \(role)/\(subrole) \(title)"
                        let base = key
                        var repeatCount = 1
                        while current[key] != nil { repeatCount += 1; key = "\(base) #\(repeatCount)" }
                        var lines: [String] = []
                        var budget = Self.chromeBudget
                        var visited: Set<Int> = []
                        walkChrome(window, depth: 0, into: &lines, budget: &budget, visited: &visited)
                        let header: [String: Any] = ["app": appName, "role": role, "subrole": subrole, "title": title,
                                                     "frame": [origin.x, origin.y, size.width, size.height], "cut": budget == 0]
                        current[key] = (header, lines)
                        keys.append(key)
                    }
                }
                let ms = Int(Date().timeIntervalSince(started) * 1_000)
                let now = Date()
                if now.timeIntervalSince(lastFull) >= 10 {
                    lastFull = now
                    let windows = keys.map { key in current[key]!.header.merging(["key": key, "lines": current[key]!.lines]) { $1 } }
                    append(["t": now.timeIntervalSince1970, "kind": "full", "ms": ms, "windows": windows], to: url)
                } else {
                    let changed: [[String: Any]] = keys.compactMap { key in
                        let window = current[key]!
                        let before = previous[key]
                        let old = Set(before?.lines ?? [])
                        let new = Set(window.lines)
                        let moved = (before?.header["frame"] as? [CGFloat]) != (window.header["frame"] as? [CGFloat])
                        guard before == nil || moved || old != new else { return nil }
                        return window.header.merging(["key": key, "added": window.lines.filter { !old.contains($0) },
                                                      "removed": old.subtracting(new).sorted()]) { $1 }
                    }
                    let closed = previous.keys.filter { current[$0] == nil }.sorted()
                    if !changed.isEmpty || !closed.isEmpty {
                        append(["t": now.timeIntervalSince1970, "kind": "diff", "ms": ms, "windows": changed, "closed": closed], to: url)
                    }
                }
                previous = current
            }
            // Faster while a sharing picker is open, so the window or screen picked shows before it closes.
            Thread.sleep(forTimeInterval: max(0.5, (pickerOpen ? 1 : 2) - Date().timeIntervalSince(started)))
        }
    }

    /// macOS's content sharing picker, by bundle id or process name.
    private static func isSystemPicker(_ app: NSRunningApplication) -> Bool {
        if app.bundleIdentifier == "com.apple.screencaptureui" { return true }
        let name = (app.localizedName ?? "") + " " + (app.executableURL?.lastPathComponent ?? "")
        return name.localizedCaseInsensitiveContains("screencapture") || name.localizedCaseInsensitiveContains("ScreenCaptureKit")
    }

    /// Elements read per browser window per dump: a long tab strip and the toolbars fit; page content is never read.
    static let chromeBudget = 2_000

    nonisolated(unsafe) private static let chromeAttributes = (attributes + [kAXSelectedAttribute as CFString]) as CFArray

    nonisolated(unsafe) private static let chromeWindowAttributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute,
                                                                     kAXPositionAttribute, kAXSizeAttribute] as CFArray

    /// The browser's own interface in a window, as the probe's lines; a web page (`AXWebArea`) is noted, never entered.
    private func walkChrome(_ element: AXUIElement, depth: Int, into lines: inout [String], budget: inout Int,
                            visited: inout Set<Int>) {
        guard depth < 40, budget > 0, visited.insert(Int(bitPattern: CFHash(element))).inserted else { return }
        budget -= 1
        AXUIElementSetMessagingTimeout(element, Self.messagingTimeout)
        var values: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(element, Self.chromeAttributes, [], &values)
        if status == .cannotComplete { budget = 0; return }
        guard status == .success, let array = values as? [Any] else { return }
        func string(_ index: Int) -> String {
            guard index < array.count, let text = array[index] as? String else { return "" }
            return text.count > 160 ? String(text.prefix(160)) + "…" : text
        }
        let role = string(0), subrole = string(1)
        var text = [string(2), string(3), string(4), string(5)].filter { !$0.isEmpty }.joined(separator: " | ")
        // A picked row: selected, or a checkbox or radio button whose value is on.
        if array.count > 7, (array[7] as? Bool) == true { text += " [selected]" }
        if array.count > 4, let number = array[4] as? NSNumber, !(array[4] is String) { text += " [value=\(number)]" }
        if !text.isEmpty || role == "AXWebArea" { lines.append("\(depth) \(role)\(subrole.isEmpty ? "" : "/" + subrole): \(text)") }
        if role == "AXWebArea" { return }
        if array.count > 6, let children = array[6] as? [AXUIElement] {
            for child in children { walkChrome(child, depth: depth + 1, into: &lines, budget: &budget, visited: &visited) }
        }
    }

    private func append(_ object: [String: Any]) {
        append(object, to: lock.withLock({ files?.raw }))
    }

    private func append(_ object: [String: Any], to url: URL?) {
        guard let url, let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              let handle = try? FileHandle(forWritingTo: url) else { return }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data + Data([0x0A]))
        try? handle.close()
    }
}
#endif
