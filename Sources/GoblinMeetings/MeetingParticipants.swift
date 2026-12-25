import Foundation

/// Who the call app said was in the meeting, gathered from the call window while recording and kept in participants.json.
/// Zoom: tiles "<name>, Computer audio muted" and "More options for <name>"; Meet: the name on each tile, between the
/// People button and the captions and side panel, and "More options for <name>", or a whole tile read as one group,
/// "Pin <name> to your main screen … More options for <name> <name>".
/// Teams, on its own pages only: tiles, a menu item "<name>" (or "<name> More options") with the same text as an
/// AXStaticText; profile pictures ".../defaultProfilePictureV2?displayName=<name>"; "<name> joined the call" and
/// "<name> left the call". Self is "<name> (Host, me)", Zoom's account button "Zoom, <name>, In a Zoom Meeting", the
/// Meet tile with "Backgrounds and effects" on it, a Teams guest's lobby greeting "Hi, <name>. Someone will let you in
/// shortly.", or this Mac's user name.
/// A recording with the raw accessibility log (`meetingsDebugAccessibilityLog`) is re-read from that log instead,
/// so changed rules apply to old test captures.
public struct MeetingParticipants: Codable, Sendable, Hashable {
    public var all: [String] = []
    public var me: String?
    public var others: [String] { all.filter { $0.caseInsensitiveCompare(me ?? "") != .orderedSame } }

    public init(all: [String] = [], me: String? = nil) {
        self.all = all
        self.me = me
    }

    /// participants.json as recording or processing left it.
    static func saved(_ directory: URL) -> MeetingParticipants? {
        (try? Data(contentsOf: directory.appendingPathComponent(MeetingStorage.participantsFile)))
            .flatMap { try? JSONDecoder().decode(MeetingParticipants.self, from: $0) }
    }

    public static func read(_ directory: URL) -> MeetingParticipants {
        let saved = saved(directory)
        // Only a Mac reads a call window, so only a Mac has the raw log to read again.
        #if os(macOS)
        if let text = try? String(contentsOf: directory.appendingPathComponent(MeetingStorage.accessibilityFile), encoding: .utf8) {
            var parsed = parse(text)
            // The raw log starts when the recording does, after a guest's lobby greeting may already have named them.
            if parsed.me == nil, let me = saved?.me {
                var all = parsed.all
                if !all.contains(where: { $0.caseInsensitiveCompare(me) == .orderedSame }) { all.insert(me, at: 0) }
                parsed = MeetingParticipants(all: all, me: me)
            }
            return parsed
        }
        #endif
        return saved ?? MeetingParticipants()
    }

    #if os(macOS)
    /// Parses accessibility.jsonl rows (`lines` of full snapshots, `added` and `removed` of diffs), keeping the window
    /// as it stood so Teams tiles pair as they did live. The site is the row's page `hosts`, or for an older log, the
    /// page's title in it.
    static func parse(_ text: String) -> MeetingParticipants {
        var collector = Collector()
        // A full snapshot keeps its order and later additions are appended in log order (a diff has no positions), so
        // a replay always names people in the same order, though not always the order the live pass did.
        var current: [String] = []
        for line in text.split(separator: "\n") {
            guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            let full = row["lines"] as? [String]
            let added = (row["added"] as? [String]) ?? []
            if let full { current = full }
            let removed = Set((row["removed"] as? [String]) ?? [])
            if !removed.isEmpty { current.removeAll { removed.contains($0) } }
            var present = Set(current)
            for line in added where present.insert(line).inserted { current.append(line) }
            let site = (row["hosts"] as? [String]).map { $0.lazy.compactMap(AccessibilityScope.site(host:)).first }
                ?? MeetingSite.inLog(current)
            collector.add((full ?? []) + added, snapshot: site == nil ? nil : current, site: site)
        }
        return collector.participants
    }

    /// Gathers names from the call window's text as it's read (`"<depth> <role>: <text>"` lines), so a recording
    /// keeps who was there without keeping the window's text.
    public struct Collector: Sendable {
        private var names: [String] = []
        private var me: String?
        /// Your own name from a Teams guest's lobby greeting: what you typed to join, so it beats any other reading.
        private var greeted: String?

        public init() {}

        /// Reads the lines new since the last pass. `snapshot` is the whole window as it stands now (the new lines when
        /// nil), which a Teams tile's two halves are paired in; `site` is the meeting page's, so its rules apply only there.
        public mutating func add<S: Sequence>(_ entries: S, snapshot: [String]? = nil, site: MeetingSite? = nil)
            where S.Element == String {
            let entries = Array(entries)
            if site == .teams { addTeams(entries, snapshot: snapshot ?? entries) }
            else {
                Self.meetTileNames(snapshot ?? entries).forEach { add(name: $0) }
                me = Self.meetOwnName(snapshot ?? entries) ?? me
            }
            for entry in entries {
                guard let colon = entry.range(of: ": ") else { continue }
                let role = entry[..<colon.lowerBound]
                let value = String(entry[colon.upperBound...])
                if role.hasSuffix("AXTabGroup"), let range = value.range(of: ", Computer audio") ?? value.range(of: ", No audio connected") {
                    add(name: String(value[..<range.lowerBound]))
                }
                for part in value.components(separatedBy: " | ") {
                    if part.hasPrefix("More options for ") {
                        let name = part.dropFirst("More options for ".count).components(separatedBy: ",").first ?? ""
                        if !name.hasSuffix("Zoom Meeting"), !name.contains("'s Zoom") { add(name: name) }
                    } else if part.hasPrefix("Pin "), part.contains("More options for ") {
                        // Meet also reads a whole tile as one group ("Pin <name> to your main screen … More options for
                        // <name> <name>"). The tile's label runs on after the last name, so the name comes from the start,
                        // cut at a comma as the button's is.
                        let rest = part.dropFirst("Pin ".count)
                        guard let end = rest.range(of: " to your main screen") else { continue }
                        add(name: rest[..<end.lowerBound].components(separatedBy: ",").first ?? "")
                    }
                }
                if let range = value.range(of: " (Host, me)") ?? value.range(of: " (me)") { me = String(value[..<range.lowerBound]) }
                if value.hasPrefix("Zoom, "), value.contains(", In a Zoom Meeting") {
                    me = value.dropFirst(6).components(separatedBy: ", In a Zoom Meeting").first
                }
            }
        }

        /// The name on every tile of a Meet page. A tile's buttons, which carry the name too, only exist while the pointer
        /// is over it, and on some calls another person's never do.
        /// The tiles come after the People button, deeper than it, and before the captions and the side panel; Meet's
        /// own notices there ("You are presenting") are no deeper than the button. A page without that shape names nobody.
        static func meetTileNames(_ lines: [String]) -> [String] {
            guard let button = lines.firstIndex(where: { $0.hasSuffix("AXPopUpButton: People") }),
                  let depth = Self.depth(lines[button]) else { return [] }
            var names: [String] = []
            for line in lines[(button + 1)...] {
                let head = line.prefix { $0 != ":" }
                if head.hasSuffix("AXComboBox") || head.contains("/AXLandmark") || head.hasSuffix("/AXEmptyGroup") { return names }
                let (role, value) = element(line)
                if role == "AXStaticText", let own = Self.depth(line), own > depth + 1 {
                    // Cut at a comma, as the button's name is.
                    names.append(value.components(separatedBy: ",").first ?? value)
                }
            }
            return []
        }

        /// Your own name from your Meet tile, the only one with "Backgrounds and effects" on it, which comes right before
        /// its "More options for <name>": as two buttons, or read as one group ending "More options for <name> <name>".
        /// Whatever account the call was joined with, the name is yours, so it beats this Mac's user name.
        private static func meetOwnName(_ lines: [String]) -> String? {
            var afterOwnControl = false
            for line in lines {
                let (role, value) = element(line)
                let part = value.components(separatedBy: " | ").first ?? ""
                let follows = afterOwnControl
                afterOwnControl = role == "AXButton" && part == "Backgrounds and effects"
                let named: String
                if follows, part.hasPrefix("More options for ") {
                    named = String(part.dropFirst("More options for ".count))
                } else if role == "AXGroup", let range = part.range(of: "Backgrounds and effects More options for ") {
                    let words = part[range.upperBound...].split(separator: " ")
                    guard words.count.isMultiple(of: 2), words.prefix(words.count / 2) == words.suffix(words.count / 2) else { continue }
                    named = words.prefix(words.count / 2).joined(separator: " ")
                } else {
                    continue
                }
                // Cut at a comma, as the same button's name is for the list.
                let name = (named.components(separatedBy: ",").first ?? "").trimmingCharacters(in: .whitespaces)
                if !name.isEmpty, !name.contains("…") { return name }
            }
            return nil
        }

        private static func depth(_ line: String) -> Int? { Int(line.prefix { $0 != " " }) }

        /// Teams' page. A tile is a menu item named for the person, sometimes "<name> More options", over an AXStaticText
        /// of the name; Teams' own More and View menus are menu items too, so a name needs both halves in the window and
        /// mustn't be one of `teamsMenuLabels`. A tile's halves can come in different passes, so pairing looks at the
        /// whole window, but only when a pass brings a menu item or a static text.
        private mutating func addTeams(_ entries: [String], snapshot: [String]) {
            let elements = entries.map(Self.element)
            if elements.contains(where: { $0.role == "AXMenuItem" || $0.role == "AXStaticText" }) {
                let window = snapshot.map(Self.element)
                let texts = Set(window.filter { $0.role == "AXStaticText" }.map { $0.value.components(separatedBy: " | ").first ?? "" })
                for item in window where item.role == "AXMenuItem" {
                    var name = item.value.components(separatedBy: " | ").first ?? ""
                    if name.hasSuffix(" More options") { name = String(name.dropLast(" More options".count)) }
                    guard texts.contains(name), !Self.teamsMenuLabels.contains(name.lowercased()) else { continue }
                    add(name: name)
                }
            }
            for (role, value) in elements {
                // Profile pictures while joining: "/defaultProfilePictureV2?displayName=<URL-encoded name>&size=…".
                // Only the picture itself: a pasted link in the chat names nobody in the call.
                if role == "AXImage", let start = value.range(of: "defaultProfilePictureV2?displayName=") {
                    let encoded = value[start.upperBound...].prefix { $0 != "&" && $0 != " " && $0 != "|" }
                    // A long line is cut with "…", which may fall inside the name.
                    if !encoded.contains("…"), let name = String(encoded).replacingOccurrences(of: "+", with: " ").removingPercentEncoding {
                        add(name: name)
                    }
                }
                guard role == "AXStaticText" || role == "AXHeading" else { continue }
                for part in value.components(separatedBy: " | ") {
                    let part = part.trimmingCharacters(in: .whitespaces)
                    // The lobby's own heading, not the same words quoted in the chat.
                    if role == "AXHeading", let match = part.wholeMatch(of: /Hi, (.+)\. Someone will let you in shortly\.?/) {
                        greeted = String(match.1).trimmingCharacters(in: .whitespaces)
                    } else if let match = part.wholeMatch(of: /(.+) (?:joined|left) the call\.?/) {
                        // "3 participants joined the call" and "You left the call" name nobody, nor does a chat line
                        // such as "ok I joined the call": a name starts with a letter that isn't lower case (a capital,
                        // or one with no case, as in Chinese or Japanese) and has a few words at most.
                        let name = String(match.1)
                        guard let initial = name.first, initial.isLetter, !initial.isLowercase, name.split(separator: " ").count <= 5,
                              name.wholeMatch(of: /(?i)\d+ (?:participants?|people|others?)|you|i|he|she|they|we|someone|everyone/) == nil
                        else { continue }
                        add(name: name)
                    }
                }
            }
        }

        /// Teams' own menu items that could sit beside the same text somewhere on the page: the More, View and tile
        /// menus. Taken from Teams' documented menus, not a capture: no log yet has one of these menus open.
        static let teamsMenuLabels: Set<String> = [
            "gallery", "large gallery", "together mode", "speaker", "focus on content", "full screen", "exit full screen",
            "settings", "device settings", "audio settings", "video settings", "meeting options", "meeting info",
            "record and transcribe", "start recording", "stop recording", "start transcription", "stop transcription",
            "turn on live captions", "turn off live captions", "captions", "language and speech", "video effects",
            "video effects and settings", "call health", "help", "report a problem", "turn off incoming video",
            "don't show chat bubbles", "pin", "pin for me", "unpin", "unpin for me", "spotlight", "spotlight for everyone",
            "stop spotlighting", "mute", "mute participant", "disable mic", "disable camera", "remove from meeting",
            "hide for me", "make an attendee", "make a presenter", "fit to frame", "fill frame", "view", "more", "people",
            "chat", "share", "raise", "react", "leave", "camera", "mic", "rooms", "apps", "notes", "breakout rooms",
        ]

        /// One line's role (without its subrole) and text.
        private static func element(_ line: String) -> (role: String, value: String) {
            guard let colon = line.range(of: ": ") else { return ("", "") }
            let head = line[..<colon.lowerBound]
            let role = head.split(separator: " ", maxSplits: 1).last.map { $0.split(separator: "/").first.map(String.init) ?? "" } ?? ""
            return (role, String(line[colon.upperBound...]))
        }

        private mutating func add(name: String) {
            // Zoom tiles can read "<name> (Host, me), Computer audio muted"; the role is not part of the name.
            let name = name.replacingOccurrences(of: "\\s\\((Host|Co-host|Guest|me|Host, me|Co-host, me)\\)$", with: "",
                                                 options: [.regularExpression, .caseInsensitive])
                .trimmingCharacters(in: .whitespaces)
            // A long line is cut with "…": what's left of a name there isn't one.
            guard !name.isEmpty, name.count < 80, !name.contains("…"), !names.contains(name) else { return }
            names.append(name)
        }

        /// Everyone seen so far, this Mac's person first when the call never said who they were. A Teams guest's name
        /// from the lobby is what they joined as, so it beats the other readings and this Mac's user name.
        public var participants: MeetingParticipants {
            var names = names
            let me = greeted ?? me ?? names.first { $0.caseInsensitiveCompare(NSFullUserName()) == .orderedSame }
            if let me, !names.contains(where: { $0.caseInsensitiveCompare(me) == .orderedSame }) { names.insert(me, at: 0) }
            return MeetingParticipants(all: names, me: me)
        }
    }
    #endif
}
