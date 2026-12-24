import CryptoKit
import Foundation

/// Which title a meeting shows. A name the person typed always wins; then a real name from the call app; then the
/// notes' title from what was said, when the call app's name says nothing (a Meet code, "Zoom Meeting"); then the
/// recorded name. The folder keeps the recorded name either way.
public enum MeetingTitles {
    /// `generated` is only read when it could win, so a list doesn't open notes.json for meetings with real names.
    public static func display(typed: String?, recorded: String, generated: @autoclosure () -> String?) -> String {
        if let typed, !typed.isEmpty { return typed }
        if isGeneric(recorded), let generated = generated(), !generated.isEmpty { return generated }
        return recorded
    }

    /// The title a meeting folder shows now, from meeting.json, session.json and notes.json.
    public static func display(directory: URL, session: MeetingSessionInfo?) -> String {
        let recorded = session?.title ?? MeetingStorage.title(fromFolderName: directory.lastPathComponent)
        return display(typed: MeetingMetadata.read(directory).title, recorded: recorded,
                       generated: MeetingNotesFile.title { try? Data(contentsOf: directory.appendingPathComponent($0)) })
    }

    /// The title for a meeting whose notes title is `generated` (a draft not saved yet).
    public static func display(directory: URL, generated: String?) -> String {
        let session = try? JSONDecoder.meeting.decode(MeetingSessionInfo.self,
                                                      from: Data(contentsOf: directory.appendingPathComponent(MeetingStorage.sessionFile)))
        return display(typed: MeetingMetadata.read(directory).title,
                       recorded: session?.title ?? MeetingStorage.title(fromFolderName: directory.lastPathComponent), generated: generated)
    }

    /// A title that names the app or a meeting code, not what the meeting was about.
    public static func isGeneric(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let lower = trimmed.lowercased()
        // "Meet – abc-defg-hij", with or without a profile name after it.
        if lower.range(of: "^(google )?meet\\s*[-–—:]?\\s*[a-z]{3}-[a-z]{4}-[a-z]{3}\\b", options: .regularExpression) != nil { return true }
        if lower.range(of: "^[a-z]{3}-[a-z]{4}-[a-z]{3}$", options: .regularExpression) != nil { return true }
        let generic: Set<String> = ["meet", "google meet", "zoom", "zoom meeting", "zoom webinar", "zoom workplace", "microsoft teams",
                                    "teams", "teams meeting", "meeting", "huddle", "slack", "slack huddle", "facetime", "webex",
                                    "discord", "call", "conversation", "simulation", "untitled", "new meeting"]
        if generic.contains(lower) { return true }
        // The app's words plus a person or a number, and nothing about the topic: "Zoom Meeting 2", "Huddle with Sam",
        // "FaceTime – Sam Okafor", "Call with Sam". "Zoom meeting integration review" is a topic.
        let forms = [#"^zoom meeting \d+$"#, #"^(slack )?huddle (with|in) [^,:;–—-]{1,40}$"#, #"^facetime\s*[-–—:]\s*[^,:;]{1,40}$"#,
                     #"^(call|meeting|chat) with \S+( \S+){0,2}$"#]
        return forms.contains { lower.range(of: $0, options: .regularExpression) != nil }
    }

    /// The model's title cleaned up, or nil when there's nothing usable: quotes, Markdown and "Title:" go, and it
    /// must be 1 to 10 words that aren't "Call with …".
    public static func sanitize(_ title: String) -> String? {
        var text = title.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        text = text.replacingOccurrences(of: "^(#+\\s*|title\\s*:\\s*)", with: "", options: [.regularExpression, .caseInsensitive])
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’`*_ ."))
        let words = text.split(separator: " ")
        // A title is kept as plain text, where a speaker token would stay "[S2]" for good.
        guard !text.isEmpty, text.uppercased() != "<EMPTY>", text.count <= 80, (1...10).contains(words.count),
              !isGeneric(text), MeetingNotesPrompt.tokenPattern.matches(in: text).isEmpty else { return nil }
        return text
    }
}

extension MeetingNotes {
    /// The notes with their active fixes applied to every text.
    public var corrected: MeetingNotes { MeetingNotesFixer.apply(fixes, to: self) }
}

/// Applies a meeting's spelling fixes to its transcript.
public enum MeetingNotesFixer {
    /// `heard` as a whole word or phrase, any case; the space between words may be any run of spaces.
    public static func pattern(for heard: String, caseSensitive: Bool = false) -> NSRegularExpression {
        let words = heard.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }
        let body = words.joined(separator: "\\s+")
        // A fixed pattern from escaped words compiles.
        // Marks count as part of a word, so "Jose" doesn't match the start of a decomposed "José".
        return (try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}\\p{M}])\(body)(?![\\p{L}\\p{N}\\p{M}])", options: caseSensitive ? [] : [.caseInsensitive]))
            ?? NSRegularExpression()
    }

    /// One active fix, ready to apply: what it looks for, and the spellings that already count as fixed.
    struct Compiled {
        var fix: MeetingNotes.SpellingFix
        var regex: NSRegularExpression
        /// The replacement as written, and every form the other fixes turn it into ("Alex Kym" for "Alex" → "Alex
        /// Kim" beside "Kim" → "Kym"), so applying the fixes again changes nothing.
        var kept: [NSRegularExpression]
        /// One word for one word, so word timings can take it too.
        var oneWord: Bool
    }

    /// The active fixes, longer phrases first so "Googel Meat" → "Google Meet" isn't pre-empted by "Googel" →
    /// "Google".
    static func compile(_ fixes: [MeetingNotes.SpellingFix]) -> [Compiled] {
        let active = fixes.filter(\.isActive).sorted { $0.heard.count > $1.heard.count }
        let plain = active.map { (fix: $0, regex: pattern(for: $0.heard)) }
        return plain.map { entry in
            // Every form the replacement takes as the other fixes act on it, until they stop changing it:
            // "Alex Kim", "Alex Kimberly", "Alex Kimberley" for a chain Kim → Kimberly → Kimberley.
            var forms = [entry.fix.meant]
            for _ in 0..<plain.count {
                let next = plain.reduce(forms[forms.count - 1]) { text, other in
                    other.fix == entry.fix ? text
                        : other.regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                               withTemplate: NSRegularExpression.escapedTemplate(for: other.fix.meant))
                }
                // Fixes that feed each other ("Bora" → "Bora Bora") would grow a form without end; past a few
                // times the replacement's own length it's no longer a spelling anyone wrote.
                if forms.contains(next) || next.count > max(200, entry.fix.meant.count * 4) { break }
                forms.append(next)
            }
            // A fix of the capitals alone ("goblin" → "Goblin") only counts the exact spelling as already right.
            let caseOnly = entry.fix.heard.caseInsensitiveCompare(entry.fix.meant) == .orderedSame
            let kept = forms.sorted { $0.count > $1.count }.map { pattern(for: $0, caseSensitive: caseOnly) }
            return Compiled(fix: entry.fix, regex: entry.regex, kept: kept,
                            oneWord: !entry.fix.heard.contains(where: \.isWhitespace) && !entry.fix.meant.contains(where: \.isWhitespace))
        }
    }

    /// `text` with every fix applied, pass after pass until nothing changes, so a chain of fixes lands on its last
    /// spelling at once and applying them again is a no-op. Bounded by the number of fixes.
    static func settle(_ text: String, _ compiled: [Compiled]) -> String { settleTracking(text, compiled).text }

    /// `settle`, also saying which fixes changed the text on any pass, a fix acting on another's replacement included.
    static func settleTracking(_ text: String, _ compiled: [Compiled]) -> (text: String, changed: [MeetingNotes.SpellingFix]) {
        var current = text
        var changed: [MeetingNotes.SpellingFix] = []
        for _ in 0...compiled.count {
            let start = current
            for fix in compiled {
                let next = replace(current, fix)
                if next != current, !changed.contains(fix.fix) { changed.append(fix.fix) }
                current = next
            }
            if current == start { break }
        }
        return (current, changed)
    }

    /// `text` with one fix applied. Where the right spelling is already there ("Alex Kim" for the fix "Alex" → "Alex
    /// Kim", or "Alex Kym" once "Kim" → "Kym" has run too), it's left alone rather than spelled out again.
    static func replace(_ text: String, _ compiled: Compiled) -> String {
        let whole = NSRange(text.startIndex..., in: text)
        let heard = compiled.regex.matches(in: text, range: whole).map(\.range)
        // What to leave alone: the right spelling where it already stands, longest first and not overlapping. A
        // match that lies inside something to fix ("Notion" in "Notion AI" for "Notion AI" → "Notion") is part of
        // that, not a spelling already right.
        var chosen: [NSRange] = []
        for kept in compiled.kept {
            for match in kept.matches(in: text, range: whole) {
                let range = match.range
                let insideHeard = heard.contains { $0.location <= range.location && NSMaxRange(range) <= NSMaxRange($0) && $0 != range }
                guard !insideHeard, !chosen.contains(where: { NSIntersectionRange($0, range).length > 0 }) else { continue }
                chosen.append(range)
            }
        }
        var protected: [String] = []
        var masked = text
        for range in chosen.sorted(by: { $0.location > $1.location }) {
            guard let bounds = Range(range, in: masked) else { continue }
            protected.append(String(masked[bounds]))
            masked.replaceSubrange(bounds, with: "\u{E000}\(protected.count - 1)\u{E001}")
        }
        var fixed = compiled.regex.stringByReplacingMatches(in: masked, range: NSRange(masked.startIndex..., in: masked),
                                                            withTemplate: NSRegularExpression.escapedTemplate(for: compiled.fix.meant))
        for (index, original) in protected.enumerated().reversed() {
            fixed = fixed.replacingOccurrences(of: "\u{E000}\(index)\u{E001}", with: original)
        }
        return fixed
    }

    /// Every text in the notes with the active fixes applied, so they spell names the way the transcript now does.
    public static func apply(_ fixes: [MeetingNotes.SpellingFix], to notes: MeetingNotes) -> MeetingNotes {
        let compiled = compile(fixes)
        guard !compiled.isEmpty else { return notes }
        func fix(_ text: String) -> String { settle(text, compiled) }
        var notes = notes
        notes.title = notes.title.map(fix)
        notes.summary = fix(notes.summary)
        for index in notes.decisions.indices { notes.decisions[index].text = fix(notes.decisions[index].text) }
        for index in notes.actionItems.indices {
            notes.actionItems[index].task = fix(notes.actionItems[index].task)
            notes.actionItems[index].owner = notes.actionItems[index].owner.map(fix)
            notes.actionItems[index].due = notes.actionItems[index].due.map(fix)
        }
        for section in notes.sections.indices {
            notes.sections[section].heading = fix(notes.sections[section].heading)
            for item in notes.sections[section].items.indices { notes.sections[section].items[item].text = fix(notes.sections[section].items[item].text) }
        }
        for index in notes.marks.indices { notes.marks[index].note = fix(notes.marks[index].note) }
        return notes
    }

    /// How many of `texts` the active fixes change, as transcript lines are respelled; the fixes compile once.
    public static func changedCount(_ texts: [String], with fixes: [MeetingNotes.SpellingFix]) -> Int {
        let compiled = compile(fixes)
        guard !compiled.isEmpty else { return 0 }
        return texts.filter { settle($0, compiled) != $0 }.count
    }

    /// The turns with every active fix applied to their text, and to the words of one-word fixes.
    public static func apply(_ fixes: [MeetingNotes.SpellingFix], to turns: [TranscriptTurn]) -> [TranscriptTurn] {
        let compiled = compile(fixes)
        guard !compiled.isEmpty else { return turns }
        return turns.map { turn in
            var turn = turn
            let settled = settleTracking(turn.text, compiled)
            turn.text = settled.text
            if !settled.changed.isEmpty { turn.respelled = settled.changed.map { TranscriptTurn.Respelling(heard: $0.heard, meant: $0.meant) } }
            // Word timings change only for one word swapped for one word; "Alex" → "Alex Kim" would put two words in
            // one timed slot (or double a "Kim" already timed beside it), so longer fixes stay in the text.
            let wordFixes = compiled.filter(\.oneWord)
            if !wordFixes.isEmpty {
                for index in turn.words.indices { turn.words[index].text = settle(turn.words[index].text, wordFixes) }
            }
            return turn
        }
    }
}

/// corrections.json: spellings the person fixed by hand in the transcript. They're kept apart from the notes, so they
/// hold with or without notes and through writing the notes again.
public enum MeetingCorrections {
    public static let file = "corrections.json"
    /// Longest heard or meant text a correction takes: a name or a short phrase, not a sentence.
    public static let maximumLength = 80

    public static func read(_ directory: URL) -> [MeetingNotes.SpellingFix] {
        decode(try? Data(contentsOf: directory.appendingPathComponent(file)))
    }

    /// `data` is corrections.json's; nil when there is none.
    static func decode(_ data: Data?) -> [MeetingNotes.SpellingFix] {
        data.flatMap { try? JSONDecoder.meeting.decode([MeetingNotes.SpellingFix].self, from: $0) } ?? []
    }

    static func write(_ fixes: [MeetingNotes.SpellingFix], to directory: URL) throws {
        let url = directory.appendingPathComponent(file)
        if fixes.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            return
        }
        try JSONEncoder.pretty.encode(fixes).write(to: url, options: .atomic)
    }

    /// Words as a person typed them: quotes and angle brackets dropped, runs of spaces made one, trimmed. Nil when
    /// nothing is left or it's too long to be a name or a phrase.
    public static func normalized(_ text: String) -> String? {
        // Double quotes and brackets go; single quotes only around the words, so “O’Connor” keeps its apostrophe.
        let cleaned = text.replacingOccurrences(of: "[<>\"“”]", with: "", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: "'‘’"))
            // Spaces just inside the quotes, so normalizing again gives the same words.
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty || cleaned.count > maximumLength ? nil : cleaned
    }

    /// Adds or replaces the correction of `heard`. Throws when either side is empty, too long, or the two are the same.
    static func set(heard: String, meant: String, in directory: URL) throws {
        guard let heard = normalized(heard), let meant = normalized(meant), heard != meant else {
            throw MeetingStoreError.invalidCorrection
        }
        var fixes = read(directory).filter { $0.heard.caseInsensitiveCompare(heard) != .orderedSame }
        fixes.append(MeetingNotes.SpellingFix(heard: heard, meant: meant, count: 0, kind: .applied))
        try write(fixes, to: directory)
    }

    static func remove(heard: String, in directory: URL) throws {
        try replace(heard: heard, with: nil, in: directory)
    }

    /// The entry for `heard` replaced by `entry`, or removed when it's nil: how Undo puts back what was there.
    static func replace(heard: String, with entry: MeetingNotes.SpellingFix?, in directory: URL) throws {
        var fixes = read(directory).filter { $0.heard.caseInsensitiveCompare(heard) != .orderedSame }
        if let entry { fixes.append(entry) }
        try write(fixes, to: directory)
    }

    /// The entry for `heard`, as kept.
    static func entry(heard: String, in directory: URL) -> MeetingNotes.SpellingFix? {
        read(directory).first { $0.heard.caseInsensitiveCompare(heard) == .orderedSame }
    }
}

/// notes-history/: earlier versions of notes.json, oldest first, so writing the notes again can be undone.
public enum MeetingNotesHistory {
    static let folder = "notes-history"
    /// Earlier versions kept; the oldest goes first.
    public static let limit = 5

    /// The kept versions, oldest first.
    static func files(_ directory: URL) -> [URL] {
        let url = directory.appendingPathComponent(folder, isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.sorted().map { url.appendingPathComponent($0) }
    }

    /// One kept version: its stable id (the file's name) and the notes as written (fixes not applied).
    public struct Version: Sendable, Equatable {
        public var id: String
        public var notes: MeetingNotes
    }

    /// The kept versions, newest first.
    public static func read(_ directory: URL) -> [Version] {
        files(directory).reversed().compactMap { url in
            (try? JSONDecoder.meeting.decode(MeetingNotes.self, from: Data(contentsOf: url))).map { Version(id: url.lastPathComponent, notes: $0) }
        }
    }

    static func url(of id: String, in directory: URL) -> URL? {
        guard !id.contains("/"), !id.hasPrefix("."), id.hasSuffix(".json") else { return nil }
        let url = directory.appendingPathComponent(folder, isDirectory: true).appendingPathComponent(id)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Before new notes replace notes.json: the current ones join the history. Throws when they can't be kept, so
    /// nothing replaces notes that weren't saved.
    static func keep(_ directory: URL) throws {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(MeetingNotesFile.notesFile)) else { return }
        let url = directory.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        // Sortable by name: milliseconds, zero-padded, then a counter for two writes in the same millisecond.
        let stamp = String(format: "%015.0f", Date().timeIntervalSince1970 * 1000)
        var name = stamp + ".json", counter = 1
        while FileManager.default.fileExists(atPath: url.appendingPathComponent(name).path) { name = "\(stamp)-\(counter).json"; counter += 1 }
        try data.write(to: url.appendingPathComponent(name), options: .atomic)
    }

    /// After new notes are saved: the oldest versions beyond `limit` go.
    static func prune(_ directory: URL) {
        for old in files(directory).dropLast(limit) { try? FileManager.default.removeItem(at: old) }
    }

    static func delete(_ directory: URL) throws {
        let url = directory.appendingPathComponent(folder, isDirectory: true)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}

/// notes.json and notes.md in a meeting folder.
public enum MeetingNotesFile {
    public static let notesFile = "notes.json"
    public static let markdownFile = "notes.md"

    /// The notes as shown: the model's text with the active fixes, and the person's own corrections, applied.
    public static func read(_ directory: URL) -> MeetingNotes? {
        stored(directory).map { MeetingNotesFixer.apply(allFixes(directory), to: $0) }
    }

    /// `read(_:)`'s title, without correcting the rest of the notes: each text is corrected on its own, so the title
    /// comes out the same. `read` gives a file's contents by name, nil when it isn't there.
    static func title(read: (String) -> Data?) -> String? {
        guard let notes = decode(read(notesFile)), let title = notes.title else { return nil }
        let fixes = allFixes(notes, corrections: MeetingCorrections.decode(read(MeetingCorrections.file)))
        return MeetingNotesFixer.settle(title, MeetingNotesFixer.compile(fixes))
    }

    /// Every spelling change the transcript takes: the notes' active fixes, then the person's corrections, which win
    /// over a fix of the same words.
    public static func allFixes(_ directory: URL) -> [MeetingNotes.SpellingFix] {
        allFixes(stored(directory), corrections: MeetingCorrections.read(directory))
    }

    private static func allFixes(_ notes: MeetingNotes?, corrections: [MeetingNotes.SpellingFix]) -> [MeetingNotes.SpellingFix] {
        let notes = (notes?.fixes ?? []).filter { fix in
            !corrections.contains { $0.heard.caseInsensitiveCompare(fix.heard) == .orderedSame }
        }
        return notes + corrections
    }

    /// notes.json as kept: the model's text as written, plus the fixes. Fixes are applied whenever the notes are read,
    /// as they are to the transcript when it's rendered, so changing one never re-corrects corrected text.
    static func stored(_ directory: URL) -> MeetingNotes? {
        decode(try? Data(contentsOf: directory.appendingPathComponent(notesFile)))
    }

    private static func decode(_ data: Data?) -> MeetingNotes? {
        data.flatMap { try? JSONDecoder.meeting.decode(MeetingNotes.self, from: $0) }
    }

    /// Writes notes.json, then notes.md with the voices' current names.
    /// `notes` is the model's text as written; the fixes are applied for notes.md and whenever it's read.
    public static func write(_ notes: MeetingNotes, to directory: URL) throws {
        try JSONEncoder.pretty.encode(notes).write(to: directory.appendingPathComponent(notesFile), options: .atomic)
        try writeMarkdown(notes, directory: directory)
    }

    /// SHA-256 of attributed.json: the transcript as processing left it, before names and fixes.
    public static func sourceHash(_ directory: URL) -> String {
        let data = (try? Data(contentsOf: directory.appendingPathComponent(MeetingStorage.attributedFile)))
            ?? (try? Data(contentsOf: directory.appendingPathComponent(MeetingStorage.transcriptFile))) ?? Data()
        return hash(data)
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The names to read the notes' speakers by: the current ones, or, once the meeting was processed again and its
    /// voices may be numbered differently, the names they had when the notes were written.
    public static func names(for notes: MeetingNotes, directory: URL) -> [String: String] {
        isStale(notes, directory: directory) ? (notes.written.names ?? [:]) : MeetingPostProcessor.speakerNames(directory)
    }

    /// Whether the meeting was processed again since its notes were written.
    public static func isStale(_ notes: MeetingNotes, directory: URL) -> Bool {
        notes.written.transcriptHash != sourceHash(directory)
    }

    public static func delete(in directory: URL) throws {
        for name in [notesFile, markdownFile] {
            let url = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }

    /// Called when the transcript is rendered: the notes' fixes go into the turns, and notes.md picks up renamed
    /// voices. Without notes, the turns come back as they were.
    public static func rendered(_ turns: [TranscriptTurn], directory: URL) -> [TranscriptTurn] {
        if let notes = stored(directory) { try? writeMarkdown(notes, directory: directory) }
        return MeetingNotesFixer.apply(allFixes(directory), to: turns)
    }

    static func writeMarkdown(_ stored: MeetingNotes, directory: URL) throws {
        let notes = MeetingNotesFixer.apply(allFixes(directory), to: stored)
        let session = try? JSONDecoder.meeting.decode(MeetingSessionInfo.self,
                                                      from: Data(contentsOf: directory.appendingPathComponent(MeetingStorage.sessionFile)))
        let title = MeetingTitles.display(typed: MeetingMetadata.read(directory).title,
                                          recorded: session?.title ?? MeetingStorage.title(fromFolderName: directory.lastPathComponent),
                                          generated: notes.title)
        try markdown(notes, title: title, names: names(for: notes, directory: directory),
                     typedNotes: MeetingTypedNotes.read(from: directory))
            .write(to: directory.appendingPathComponent(markdownFile), atomically: true, encoding: .utf8)
    }

    /// The notes as Markdown: summary, decisions, action items as checkboxes, the template's sections, marks, then
    /// what the person typed during the call as they typed it. Times are `[hh:mm:ss]`, as in transcript.md.
    public static func markdown(_ notes: MeetingNotes, title: String?, names: [String: String], typedNotes: String? = nil) -> String {
        func time(_ at: Double?) -> String { at.map { " [\(WordAssembly.timestamp($0))]" } ?? "" }
        func say(_ text: String) -> String { notes.resolve(text, names: names) }
        var lines: [String] = []
        if let title { lines += ["# \(title)", ""] }
        if !notes.summary.isEmpty { lines += [say(notes.summary), ""] }
        if !notes.decisions.isEmpty {
            lines.append("## Decisions")
            for decision in notes.decisions {
                let status = decision.status == .decided ? "" : " (\(decision.status == .open ? "open" : "disagreed"))"
                lines.append("- \(say(decision.text))\(status)\(time(decision.at))")
            }
            lines.append("")
        }
        if !notes.actionItems.isEmpty {
            lines.append("## Action items")
            for item in notes.actionItems {
                let owner = notes.ownerName(item, names: names).map { "**\($0)**: " } ?? ""
                let due = item.due.map { " (\(say($0)))" } ?? ""
                lines.append("- [\(item.done == true ? "x" : " ")] \(owner)\(say(item.task))\(due)\(time(item.at))")
            }
            lines.append("")
        }
        for section in notes.sections {
            lines.append("## \(say(section.heading))")
            lines += section.items.map { "- \(say($0.text))\(time($0.at))" }
            lines.append("")
        }
        if !notes.marks.isEmpty {
            lines.append("## Marks")
            lines += notes.marks.map { mark in
                "- [\(WordAssembly.timestamp(mark.t))] " + (mark.label.map { "\($0): " } ?? "") + say(mark.note)
            }
            lines.append("")
        }
        if let typed = typedNotes?.trimmingCharacters(in: .whitespacesAndNewlines), !typed.isEmpty {
            lines += ["## Your notes", typed, ""]
        }
        let model = [notes.written.source, notes.written.model, notes.written.effort].compactMap { $0 }.joined(separator: " · ")
        lines.append("_Notes by \(model), \(notes.written.template.name) template._")
        return lines.joined(separator: "\n") + "\n"
    }
}
