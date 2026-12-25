import Foundation

/// Finding things in meetings and recordings for an AI app: words or a whole question in, the places that fit best out.
/// It's the search the app itself has, on this Mac; no model is asked.
enum MCPFind {
    static let excerptCharacters = 400, excerptLimit = 5, guessLimit = 2, queryCharacters = 1_000

    static var tools: [JSONValue] {
        [["name": "search_library",
          "title": "Search meetings and recordings",
          "description": "Searches meetings and recordings (videos and audio added to gob.lin) at once: what was said, notes, summaries, titles, people, categories, text on screen, and what key pictures look like they show. Give words, a \"quoted phrase\" or a whole question. It matches words and close spellings, not meaning, so try other words for the same thing when little comes back. To find a picture, search for just the thing in it, such as car. Returns the best meetings and recordings first, each with its ID and its best excerpts: the time, who said it, and picture_ids for get_key_pictures.",
          "inputSchema": ["type": "object", "additionalProperties": false, "required": ["query"], "properties": [
            "query": ["type": "string", "maxLength": .number(Double(queryCharacters)), "description": "Words or a question. Any word may match, and places with more of them rank higher. Put a phrase in double quotes to require it as written."],
            "scope": ["type": "string", "enum": ["both", "meetings", "recordings"], "default": "both", "description": "Where to look."],
            "limit": ["type": "integer", "minimum": 1, "maximum": .number(Double(LibrarySearch.itemLimit)), "default": 10, "description": "How many meetings and recordings to return."],
            "offset": ["type": "integer", "minimum": 0, "default": 0, "description": "How many to skip: the offset a previous answer gave."],
          ]],
          "annotations": MeetingsMCPServer.readOnly]]
    }

    static func call(_ name: String, _ args: JSONValue, context: MCPLibraryContext) async throws -> [JSONValue] {
        guard name == "search_library" else { throw MeetingQuery.Failure.badArgument("There's no tool called \(name).") }
        let reader = MeetingsMCPServer.Arguments(args, now: Date(), timeZone: .current)
        guard let query = reader.string("query") else { throw MeetingQuery.Failure.badArgument("search_library needs a query.") }
        guard query.count <= queryCharacters else { throw MeetingQuery.Failure.badArgument("query is too long: use up to \(queryCharacters) characters.") }
        let scope = reader.string("scope") ?? "both"
        guard ["both", "meetings", "recordings"].contains(scope) else { throw MeetingQuery.Failure.badArgument("scope must be both, meetings or recordings.") }
        let limit = try reader.integer("limit", default: 10, range: 1...LibrarySearch.itemLimit)
        let offset = try reader.integer("offset", default: 0, range: 0...Int.max)

        // Only what's asked for and switched on is opened.
        let meetings = scope != "recordings" && context.meetingsEnabled(), recordings = scope != "meetings" && context.recordingsEnabled()
        let off: [MCPLibraryAccess.Source] = (scope != "recordings" && !meetings ? [.meetings] : []) + (scope != "meetings" && !recordings ? [.recordings] : [])
        let refusal = off.compactMap(context.refusal).joined(separator: " ")
        guard meetings || recordings else { throw MeetingQuery.Failure.badArgument(refusal) }
        // ponytail: another scope reads its files again; keep both in memory if switching between them gets slow.
        await context.search.refresh(meetings: meetings, recordings: recordings, forAIApps: true)
        try Task.checkCancellation()
        // The space says the last word is finished, so it isn't taken as the start of a longer one.
        let (page, total) = await context.search.page(query + " ", characters: excerptCharacters, question: true, from: offset, limit: limit, sights: guessLimit)

        let looked = [meetings ? "meetings" : nil, recordings ? "recordings" : nil].compactMap { $0 }.joined(separator: " and ")
        var lines: [String] = []
        if total == 0 {
            lines.append("Nothing in \(looked) matches \(MeetingQuery.quoted(flat(query))). Try other words for it, or fewer.")
        } else if page.isEmpty {
            lines.append("No more: \(total) matched in \(looked).")
        } else {
            lines.append("\(offset + 1)–\(offset + page.count) of \(total) in \(looked), best first. Words that match are in **bold**.")
        }
        if !off.isEmpty { lines.append("Only \(looked) were searched. \(refusal)") }
        for (index, result) in page.enumerated() { lines += [""] + describe(result, number: offset + index + 1) }
        if !page.isEmpty, offset + page.count < total { lines += ["", "[More: call search_library again with offset \(offset + page.count).]"] }
        return [["type": "text", "text": .string(lines.joined(separator: "\n"))]]
    }

    private static func describe(_ result: LibraryResult, number: Int) -> [String] {
        let item = result.item
        var isMeeting = false
        var lines = ["\(number). \(flat(item.title))"]
        switch item.id {
        case .meeting(let id): (isMeeting, lines) = (true, lines + ["   meeting_id: \(id)"])
        case .recording(let id): lines.append("   recording_id: \(id.uuidString)")
        }
        let day = item.date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        lines.append("   " + [isMeeting ? "meeting on \(day)" : "recording added \(day)", item.duration > 0 ? MeetingQuery.length(item.duration) : "", flat(item.source)]
            .filter { !$0.isEmpty }.joined(separator: " · "))
        if !item.people.isEmpty { lines.append("   people: " + item.people.map(flat).joined(separator: ", ")) }
        if !item.labels.isEmpty { lines.append("   categories: " + item.labels.map(flat).joined(separator: ", ")) }

        // Guesses are last in `places`, so they get room of their own.
        let shown = result.places.filter { $0.source != .sight }.prefix(excerptLimit) + result.places.filter { $0.source == .sight }.prefix(guessLimit)
        lines += shown.map { "   - " + describe($0, isMeeting: isMeeting) }
        if shown.isEmpty { lines.append("   - Only its title, source, people or categories match.") }
        if result.placeCount > shown.count { lines.append("   - \(result.placeCount - shown.count) more places match.") }
        return lines
    }

    private static func describe(_ place: LibraryResult.Place, isMeeting: Bool) -> String {
        var from = switch place.source {
        case .transcript: "said"
        case .notes: "notes"
        case .typedNotes: "typed during the meeting"
        case .summary: "summary"
        case .screen: isMeeting ? "on shared screen" : "on screen"
        case .sight: "a guess at what a picture shows"
        }
        // get_key_pictures knows a recording's pictures; a meeting's screens are numbered in its notes.
        if let picture = place.picture { from += isMeeting ? " \(picture)" : ", picture_ids [\(picture)]" }
        if let speaker = place.speaker { from += " by \(flat(speaker))" }
        // To the thousandth, rounded up, for get_recording_transcript: another paragraph can start in the same second.
        let isExact = !isMeeting && place.source == .transcript
        let time = place.at.map { at in
            let seconds = isExact ? (max(0, at) * 1000).rounded(.up) / 1000 : max(0, at).rounded(.down)
            return "[\(MeetingQuery.clock(at)), at \(Int(exactly: seconds).map(String.init) ?? String(seconds))] "
        } ?? ""
        let text = flat(place.excerpt.map { $0.isMatch && place.source != .sight ? "**\($0.text)**" : $0.text }.joined())
        let unchecked = place.unchecked.isEmpty ? "" : ". Nobody checked for: \(place.unchecked.joined(separator: ", "))"
        return "\(time)\(from): \(text)\(unchecked)"
    }

    /// On one line, so nothing quoted can pass for another line of the answer.
    private static func flat(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
}
