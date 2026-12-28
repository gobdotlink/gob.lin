import Foundation
import ImageIO

/// The MCP tools that read recordings: which there are, what one is and says in short, its transcript a page at a time,
/// and its key pictures as images. They read through `RecordingStore` alone, and answer with what's on a recording's
/// page: never its media or where that is, voiceprints, or what was asked about it. The server has already checked that
/// recordings may be read and that the arguments are of the kinds in `tools`.
enum MCPBrowse {
    static func call(_ name: String, _ args: JSONValue, context: MCPLibraryContext) async throws -> [JSONValue] {
        let reader = MeetingsMCPServer.Arguments(args, now: Date(), timeZone: .current), store = context.recordings
        switch name {
        case "list_recordings": return [text(try await list(reader, store))]
        case "get_recording": return [text(await details(try await recording(reader, store), store))]
        case "get_recording_transcript": return [text(try await transcript(reader, store))]
        case "get_key_pictures": return try await pictures(reader, store)
        default: throw MeetingQuery.Failure.badArgument("There's no tool called \(name).")
        }
    }

    // MARK: Recordings

    private static func list(_ reader: MeetingsMCPServer.Arguments, _ store: RecordingStore) async throws -> String {
        let since = try reader.date("since"), until = try reader.date("until", endOfDay: true)
        let category = reader.string("category").map(MeetingQuery.fold), channel = reader.string("channel").map(MeetingQuery.fold)
        let person = reader.string("person").map(MeetingQuery.fold)
        let limit = try reader.integer("limit", default: 20, range: 1...100), offset = try reader.integer("offset", default: 0, range: 0...Int.max)
        let all = await store.list()
        var found: [(recording: Recording, people: [String])] = []
        for recording in all {
            if let since, recording.addedAt < since { continue }
            if let until, recording.addedAt >= until { continue }
            if let category, !(recording.categories?.words ?? []).contains(where: { MeetingQuery.fold($0) == category }) { continue }
            if let channel, !MeetingQuery.fold(recording.source.link?.channel ?? "").contains(channel) { continue }
            let people = await people(recording.id, store)
            // Whole words of a name: Ann doesn't find Joanne.
            if let person, !people.contains(where: { " \(MeetingQuery.fold($0)) ".contains(" \(person) ") }) { continue }
            found.append((recording, people))
        }
        guard !found.isEmpty else {
            let known = Set(all.flatMap { $0.categories?.words ?? [] }).sorted()
            return "No recordings match." + (category == nil || known.isEmpty ? "" : " The categories in use are \(known.joined(separator: ", ")).")
        }
        let page = found.dropFirst(offset).prefix(limit)
        return ([found.count == 1 ? "1 recording:" : "\(found.count) recordings, the last added first:"]
                + page.map { describe($0.recording, people: $0.people) }
                + more(offset + page.count, of: found.count, "list_recordings", " and the same filters")).joined(separator: "\n\n")
    }

    private static func details(_ recording: Recording, _ store: RecordingStore) async -> String {
        let id = recording.id, transcript = await store.transcript(id), moments = await store.moments(id)
        var blocks = [describe(recording, people: await people(id, store))]
        if recording.source.link != nil { blocks[0] += "\nLink: \(page(recording) ?? "\(recording.source.name) (only the site: the full address can be private)")" }
        if let transcript, !transcript.turns.isEmpty { blocks[0] += "\nTranscript: \(transcript.turns.count) paragraphs, from get_recording_transcript" }
        if let summary = await store.summary(id) {
            blocks.append("## Summary")
            if summary.written.evidence != (await store.evidenceRevision(id)) {
                blocks.append("_The transcript or the pictures changed after this was written._")
            }
            let names = await store.speakerNames(id)
            blocks.append(RecordingSummaryMarkdown.export(shared(summary, of: recording, transcript, names: names), moments: moments, names: names))
        } else {
            blocks.append("Nobody has had a summary written.")
        }
        if let chapters = recording.chapters, !chapters.isEmpty {
            blocks.append("## The source's own chapters\n\n" + chapters.map { "- [\(MeetingQuery.clock($0.start))] \($0.title)" }.joined(separator: "\n"))
        }
        if moments.isEmpty {
            blocks.append("No key pictures.")
        } else {
            let listed = moments.prefix(200).map { "\($0.id) [\(MeetingQuery.clock($0.at))]" }.joined(separator: ", ")
            blocks.append("## Key pictures\n\n\(moments.count) by picture_id and time, from get_key_pictures:\n\n\(listed)"
                          + (moments.count > 200 ? ", and \(moments.count - 200) later ones: ask for those by time." : ""))
        }
        return blocks.joined(separator: "\n\n")
    }

    /// What it is, in a few lines. Why something failed isn't among them: a site's own words can quote the link.
    private static func describe(_ recording: Recording, people: [String]) -> String {
        let added = recording.addedAt.formatted(Date.ISO8601FormatStyle(timeZone: .current))
        let facts = [recording.source.name, recording.source.link?.channel.map { "channel \($0)" }, recording.media.map { MeetingQuery.length($0.duration) },
                     "added \(added)"].compactMap { $0 }
        let states: [(String, RecordingWork.Status)] = [("ready", .done), ("waiting", .waiting), ("in progress", .running), ("failed", .failed), ("cancelled", .cancelled)]
        let work = states.compactMap { word, status -> String? in
            let stages = RecordingStage.allCases.filter { recording[$0].status == status && !($0 == .download && status == .done) }
            return stages.isEmpty ? nil : "\(stages.map(\.rawValue).joined(separator: ", ")) \(word)"
        }
        let categories = recording.categories?.words ?? []
        return ["# \(title(recording))", "recording_id: \(recording.id.uuidString)", facts.joined(separator: " · "),
                categories.isEmpty ? nil : "Categories: \(categories.joined(separator: ", "))",
                people.isEmpty ? nil : "People named in it: \(people.joined(separator: ", "))",
                work.isEmpty ? nil : "Work: \(work.joined(separator: "; "))"].compactMap { $0 }.joined(separator: "\n")
    }

    /// Only names a person gave a voice, never who one sounds like. What isn't a voice can still have another voice's label,
    /// from when the two were joined.
    private static func people(_ id: UUID, _ store: RecordingStore) async -> [String] {
        let notVoices = await store.notVoices(id)
        return Set(await store.speakerNames(id).filter { !notVoices.contains($0.key) }.values).sorted()
    }

    /// The link to a YouTube video or a post on X, built again from its ID, with which of a post's videos it is after the first;
    /// nil for any other, since anywhere else the path itself can be what lets someone in ("/share/…").
    static func page(_ recording: Recording) -> String? {
        guard let link = recording.source.link.flatMap({ try? RecordingLink($0.page.absoluteString) }) else { return nil }
        if link.saved.identity.hasPrefix("youtube:") { return link.saved.page.absoluteString }
        guard ["x.com", "mobile.x.com", "twitter.com", "mobile.twitter.com"].contains(link.site),
              let post = link.saved.page.path().prefixMatch(of: #//([A-Za-z0-9_]{1,15}|i/web)/status/([0-9]{1,20})(?:/|$)/#) else { return nil }
        let page = "https://x.com/\(post.1)/status/\(post.2)"
        if let clip = link.saved.page.path().dropFirst(post.0.count).wholeMatch(of: #/video/([1-9][0-9]{0,5})/?/#), clip.1 != "1" {
            return page + "/video/" + clip.1
        }
        return page
    }

    /// A media link is called by its file name until someone renames it, and that name is part of the address too.
    static func title(_ recording: Recording) -> String {
        guard !recording.titled, let link = recording.source.link, page(recording) == nil,
              [link.page.lastPathComponent, link.page.deletingPathExtension().lastPathComponent].contains(recording.title) else { return recording.title }
        return "\(recording.source.name) recording"
    }

    /// A summary was written knowing the title, so it can say a private link's file name, also after a rename. That's taken
    /// out as whole words, however they're joined: "q3-board_review" is also "Q3 board review". A name that the title, a
    /// voice's name or what was said has too, as "talk.mp4" can, gives nothing away and stays. Of an ordinary name, such as
    /// "12.mp3" or "video.mp4", only the whole file name is taken out: "$12 million" and "the video" aren't about the file.
    static func shared(_ summary: RecordingSummary, of recording: Recording, _ transcript: RecordingTranscript?, names: [String: String]) -> RecordingSummary {
        guard let link = recording.source.link, page(recording) == nil,
              title(recording) != recording.title || (try? RecordingLink(link.page.absoluteString))?.kind == .media else { return summary }
        let file = link.page.deletingPathExtension().lastPathComponent, ending = link.page.pathExtension
        let words = file.split { !$0.isLetter && !$0.isNumber }
        var name = "(?<![\\p{L}\\p{N}])" + words.joined(separator: "[^\\p{L}\\p{N}]*") + "(?![\\p{L}\\p{N}])"
        // Few enough that anyone could try them all. A longer number, or any other word, can be a secret however short.
        if file.wholeMatch(of: #/(?i)(?:(?:audio|clip|episode|movie|podcast|recording|video)[ _-]?)?[0-9]{0,2}/#) != nil {
            guard !ending.isEmpty else { return summary }
            name += "(?=\\.\(NSRegularExpression.escapedPattern(for: ending))(?![\\p{L}\\p{N}]))"
        }
        let known = [title(recording)] + names.values + (transcript?.turns ?? []).map(\.text)
        guard !words.isEmpty, !known.contains(where: { $0.range(of: name, options: [.regularExpression, .caseInsensitive]) != nil }) else { return summary }
        func clean(_ text: String) -> String {
            summary.resolve(text, names: names).replacingOccurrences(of: name, with: "…", options: [.regularExpression, .caseInsensitive])
        }
        func clean(_ points: [RecordingSummary.Point]) -> [RecordingSummary.Point] { points.map { .init(text: clean($0.text), at: $0.at, moment: $0.moment) } }
        return RecordingSummary(title: summary.title.map(clean), overview: clean(summary.overview), keyPoints: clean(summary.keyPoints), chapters: summary.chapters.map {
            .init(title: clean($0.title), start: $0.start, end: $0.end, points: clean($0.points), moments: $0.moments)
        }, written: summary.written)
    }

    // MARK: Transcript

    private static func transcript(_ reader: MeetingsMCPServer.Arguments, _ store: RecordingStore) async throws -> String {
        let recording = try await recording(reader, store), at = try time(reader, in: recording)
        let limit = try reader.integer("limit", default: 100, range: 1...500), offset = try reader.integer("offset", default: 0, range: 0...Int.max)
        // Some clients send every default along, so an offset of 0 says nothing.
        guard at == nil || offset == 0 else { throw MeetingQuery.Failure.badArgument("Give either at or offset, not both.") }
        let saved = await store.transcript(recording.id)
        guard let transcript = saved, !transcript.turns.isEmpty else {
            return (saved?.missingNote ?? "There's no transcript of this recording.") + "\n\n" + describe(recording, people: [])
        }
        let turns = transcript.turns, named = transcript.showsSpeakers
        // A whole second stands for all of its second, as in `lastStart`, and for a start that search rounded up to it.
        let start = at.map { at in
            turns.firstIndex { at == at.rounded(.down) && $0.start > at - 0.001 && $0.start < at + 1 } ?? turns.lastIndex { $0.start <= at } ?? 0
        } ?? offset
        var lines: [String] = [], used = 0
        for turn in turns.dropFirst(start).prefix(limit) {
            let line = "[\(MeetingQuery.clock(turn.start))] " + (named ? "\(turn.speaker): " : "") + MeetingQuery.truncate(turn.text, nil)
            used += line.count
            // Always at least one, so a very long paragraph still comes back.
            if !lines.isEmpty, used > 20_000 { break }
            lines.append(line)
        }
        guard !lines.isEmpty else { return "This recording has only \(turns.count) paragraphs." }
        let next = start + lines.count
        return (["\(title(recording)): paragraphs \(start + 1)–\(next) of \(turns.count)" + [transcript.speakersNote, transcript.missingNote].compactMap { $0.map { "\n\($0)" } }.joined(),
                 lines.joined(separator: "\n")] + more(next, of: turns.count, "get_recording_transcript")).joined(separator: "\n\n")
    }

    // MARK: Key pictures

    /// Most pictures in one answer, and the base64 they may come to together: clients refuse a result of about a megabyte.
    static let mostPictures = 6, mostImageCharacters = 700_000

    private static func pictures(_ reader: MeetingsMCPServer.Arguments, _ store: RecordingStore) async throws -> [JSONValue] {
        let recording = try await recording(reader, store), at = try time(reader, in: recording), ids = try pictureIDs(reader)
        guard at == nil || ids == nil else { throw MeetingQuery.Failure.badArgument("Give either picture_ids or at, not both.") }
        let moments = await store.moments(recording.id)
        guard !moments.isEmpty else { return [text("This recording has no key pictures.\n\n" + describe(recording, people: []))] }
        var order = moments, missing: [Int] = [], gap: [String] = []
        if let ids {
            order = ids.compactMap { id in moments.first { $0.id == id } }
            missing = ids.filter { id in !moments.contains { $0.id == id } }
        } else if let at {
            // What was on screen then, the last to come up first, and after that whatever was on nearest to it.
            func away(_ moment: RecordingMoment) -> (Int, Double, Double) {
                if let start = lastStart(moment, at) { return (0, -start, abs(moment.at - at)) }
                return (1, moment.spans.map { max($0.start - at, at - $0.end) }.min() ?? .infinity, abs(moment.at - at))
            }
            order.sort { away($0) < away($1) }
            if !moments.contains(where: { lastStart($0, at) != nil }) {
                gap = ["None of the key pictures was on screen at \(MeetingQuery.clock(at)), so these are the nearest."]
            }
        }
        let limit = try reader.integer("limit", default: ids == nil ? 3 : mostPictures, range: 1...mostPictures)
        let offset = try reader.integer("offset", default: 0, range: 0...Int.max), shown = order.dropFirst(offset).prefix(limit)
        let unknown = missing.isEmpty ? [] : ["There's no picture \(missing.map(String.init).joined(separator: ", ")). get_recording lists the ones there are."]
        guard !shown.isEmpty else { throw MeetingQuery.Failure.badArgument(unknown.first ?? "There are only \(order.count) pictures.") }

        let rest = more(offset + shown.count, of: order.count, "get_key_pictures", " and the same arguments")
        var blocks = [text((["\(title(recording)): \(shown.count) of \(moments.count) key pictures"] + unknown + gap + rest).joined(separator: "\n\n"))]
        for moment in shown {
            let image = isOwn(moment.file) ? jpeg(store.imageURL(moment, of: recording.id), most: mostImageCharacters / shown.count) : nil
            blocks.append(text(caption(moment) + (image == nil ? "\nThe picture itself can't be opened." : "")))
            if let image { blocks.append(["type": "image", "data": .string(image), "mimeType": "image/jpeg"]) }
        }
        return blocks
    }

    /// When the showing that's on at a time began; nil when none is. A showing ends as the next begins, so it isn't on at
    /// its end. Times are given out as whole seconds, rounded down, so one of those stands for all of its second.
    private static func lastStart(_ moment: RecordingMoment, _ at: Double) -> Double? {
        let isWhole = at == at.rounded(.down)
        return moment.spans.filter { ($0.start <= at || isWhole && $0.start < at + 1) && (at < $0.end || at <= $0.start) }.map(\.start).max()
    }

    /// Everything a model that takes no images still learns from it.
    private static func caption(_ moment: RecordingMoment) -> String {
        let spans = moment.spans.prefix(10).map { "\(MeetingQuery.clock($0.start))–\(MeetingQuery.clock($0.end))" }.joined(separator: ", ")
        let read: String = switch moment.text {
        case nil: "Its text hasn't been read."
        case ""?: "No text on it."
        case let words?: "Text on it:\n" + words.prefix(4_000) + (words.count > 4_000 ? "…" : "")
        }
        return "picture_id \(moment.id) at \(MeetingQuery.clock(moment.at)), on screen \(spans)"
            + (moment.spans.count > 10 ? " and \(moment.spans.count - 10) more times" : "") + "\n" + read
    }

    /// A name that stays inside the recording's own pictures.
    private static func isOwn(_ file: String) -> Bool { !file.isEmpty && !file.hasPrefix(".") && !file.contains("/") }

    /// A picture as a JPEG in base64, as large as fits in `most` characters; nil when it can't be opened. Made from the
    /// pixels alone, so nothing else the file says comes along.
    static func jpeg(_ url: URL, most: Int) -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        for side in [1280, 1024, 768, 512, 320] {
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                           kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary
            let data = NSMutableData()
            guard let picture = CGImageSourceCreateThumbnailAtIndex(source, 0, options),
                  let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, picture, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return nil }
            if (data.length + 2) / 3 * 4 <= most { return (data as Data).base64EncodedString() }
        }
        return nil
    }

    // MARK: Arguments and answers

    private static func recording(_ reader: MeetingsMCPServer.Arguments, _ store: RecordingStore) async throws -> Recording {
        guard let id = reader.string("recording_id").flatMap(UUID.init), let recording = try? await store.recording(id) else {
            throw MeetingQuery.Failure.badArgument("There's no recording with that recording_id. Use one from list_recordings or search_library.")
        }
        return recording
    }

    private static func given(_ key: String, _ reader: MeetingsMCPServer.Arguments) -> Bool { reader.values[key].map { $0 != .null } ?? false }

    /// `at`, in the recording; nil when it wasn't given.
    private static func time(_ reader: MeetingsMCPServer.Arguments, in recording: Recording) throws -> Double? {
        guard given("at", reader) else { return nil }
        // A second over, for a time that was rounded.
        let end = recording.media?.duration ?? 1e9
        guard let at = try reader.offset("at"), at <= end + 1 else {
            throw MeetingQuery.Failure.badArgument("at must be seconds from the start of the recording, which ends at \(Int(end)).")
        }
        return at
    }

    private static func pictureIDs(_ reader: MeetingsMCPServer.Arguments) throws -> [Int]? {
        guard given("picture_ids", reader), let value = reader.values["picture_ids"] else { return nil }
        guard case .array(let values) = value, (1...mostPictures).contains(values.count) else {
            throw MeetingQuery.Failure.badArgument("picture_ids must be a list of 1 to \(mostPictures) picture ids.")
        }
        return try values.reduce(into: []) { ids, value in
            guard let id = value.number.flatMap({ Int(exactly: $0) }) else { throw MeetingQuery.Failure.badArgument("picture_ids must be whole numbers.") }
            if !ids.contains(id) { ids.append(id) }
        }
    }

    private static func text(_ text: String) -> JSONValue { ["type": "text", "text": .string(text)] }

    /// How to go on, when there's more.
    private static func more(_ next: Int, of count: Int, _ tool: String, _ same: String = "") -> [String] {
        next < count ? ["[\(count - next) more. Call \(tool) again with offset \(next)\(same).]"] : []
    }

    // MARK: Tools

    private static let recordingID: JSONValue = ["type": "string", "description": "From list_recordings or search_library."]
    private static let offset: JSONValue = ["type": "integer", "minimum": 0, "default": 0, "description": "How many to skip: the offset the page before gave."]

    static let tools: [JSONValue] = [
        ["name": "list_recordings",
         "title": "List recordings",
         "description": "Lists the recordings in gob.lin's library, such as videos, podcasts and voice memos the person added, the last added first: title, recording_id, source, channel, length, when it was added, categories and the people named in it. Meetings aren't among them. To find something said or shown, use search_library.",
         "inputSchema": ["type": "object", "additionalProperties": false, "properties": [
            "category": ["type": "string", "description": "Only this format or topic, as listed: Podcast, Tutorial, Technology."],
            "channel": ["type": "string", "description": "Only from channels with this in their name."],
            "since": ["type": "string", "description": "Only recordings added from this time on: an ISO date (2026-11-20) or date-time, today, yesterday, or an age like 7d, 36h, 2w."],
            "until": ["type": "string", "description": "Only recordings added before this time. A bare date includes that whole day."],
            "person": ["type": "string", "description": "Only recordings where someone gave a voice this name."],
            "limit": ["type": "integer", "minimum": 1, "maximum": 100, "default": 20],
            "offset": offset,
         ]],
         "annotations": MeetingsMCPServer.readOnly],
        ["name": "get_recording",
         "title": "Read about a recording",
         "description": "Reads what a recording is and its summary: its source (with the link for YouTube and X, only the site for others), categories, people, the overview, key points and chapters with their times, the source's own chapters, and the ids and times of its key pictures. Never writes a summary; says so when there is none.",
         "inputSchema": ["type": "object", "additionalProperties": false, "required": ["recording_id"], "properties": ["recording_id": recordingID]],
         "annotations": MeetingsMCPServer.readOnly],
        ["name": "get_recording_transcript",
         "title": "Read a recording's transcript",
         "description": "Reads what was said in a recording as timed paragraphs, with who said each when voices were told apart. Long transcripts come in pages: when more remains, the answer ends with the offset to pass next. Pass at to start at a time.",
         "inputSchema": ["type": "object", "additionalProperties": false, "required": ["recording_id"], "properties": [
            "recording_id": recordingID,
            "at": ["type": "number", "minimum": 0, "description": "Seconds from the start: begins with the paragraph being said then or, for a whole second, the first that starts within it. Not together with offset."],
            "limit": ["type": "integer", "minimum": 1, "maximum": 500, "default": 100, "description": "Paragraphs. A page can end sooner when they're long."],
            "offset": offset,
         ]],
         "annotations": MeetingsMCPServer.readOnly],
        ["name": "get_key_pictures",
         "title": "Look at a recording's pictures",
         "description": "Shows key pictures from a recording's video as images, each with its picture_id, the times it was on screen and the text read on it. Pick them by picture_ids, or by at for what was on screen at a time; without either they come in time order.",
         "inputSchema": ["type": "object", "additionalProperties": false, "required": ["recording_id"], "properties": [
            "recording_id": recordingID,
            "picture_ids": ["type": "array", "items": ["type": "integer"], "minItems": 1, "maxItems": .number(Double(mostPictures)),
                            "description": "From get_recording or search_library."],
            "at": ["type": "number", "minimum": 0, "description": "Seconds from the start: what was on screen then comes first, then the nearest. Not together with picture_ids."],
            "limit": ["type": "integer", "minimum": 1, "maximum": .number(Double(mostPictures)), "description": "3 unless picture_ids are given."],
            "offset": offset,
         ]],
         "annotations": MeetingsMCPServer.readOnly],
    ]
}
