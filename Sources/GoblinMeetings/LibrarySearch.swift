import Foundation

/// A meeting or a recording, by what its page is opened with.
public enum LibraryItemID: Hashable, Sendable { case meeting(String), recording(UUID) }

/// A meeting or a recording that matches a search, and where in it.
public struct LibraryResult: Sendable, Equatable, Identifiable {
    public struct Item: Sendable, Equatable {
        public var id: LibraryItemID
        public var title: String
        public var date: Date
        public var duration: Double
        /// "Zoom", "In person", "YouTube · Studio Sessions".
        public var source: String
        /// Everyone in it who has a name.
        public var people: [String]
        /// Its categories.
        public var labels: [String] = []
    }

    /// Somewhere to go: a line that was said, written or on screen.
    public struct Place: Sendable, Equatable {
        public var source: PassageSource
        public var speaker: String?
        /// Seconds from the start; nil for text without a time, such as typed notes.
        public var at: Double?
        /// The shared screen or key picture it was read from.
        public var picture: Int?
        public var excerpt: [ExcerptPart]
        /// Only for a `.sight`: words looked for that say nothing about the picture. "red car" finds pictures of a car,
        /// and nobody checked for red.
        public var unchecked: [String] = []
    }

    public var item: Item
    /// Names and categories that match.
    public var matched: [String] = []
    /// Best first, at most `LibrarySearch.placeLimit`. What pictures look like always comes after words that are there.
    public var places: [Place]
    /// Places that match, including ones past the limit.
    public var placeCount: Int
    public var id: LibraryItemID { item.id }
}

/// Finds words across every meeting and recording: what was said, the notes and summaries, text on screen, titles,
/// people and categories. Everything is read into memory while Search is in use and nothing is written, so deleting a
/// meeting leaves no copy of it behind.
public actor LibrarySearch {
    public static let itemLimit = 40, placeLimit = 12

    private struct Line: Sendable {
        var source: PassageSource
        var speaker: String?
        var at: Double?
        var picture: Int?
        var text: String
        /// Places in `words`.
        var words: [Int32]
    }

    private struct Entry: Sendable {
        var item: LibraryResult.Item
        var stamp: [MeetingQuery.Stamp]
        /// A recording's voices, which People can name without any of its files changing.
        var names: [String: String]
        /// Which of those nobody gave.
        var guesses: [String: String]
        /// The title, the source, people and categories: found by themselves, and with any line's words ("mira pricing").
        var facts: [(text: String, words: [Int32])]
        var lines: [Line]
        var sights: [Sight]
    }

    /// A key picture and the things it looks like it shows. Apart from the lines: a guess never ranks among words that are
    /// really there, and never goes to a model.
    private struct Sight: Sendable {
        var picture: Int
        var at: Double
        var things: [(text: String, words: [Int32])]
    }

    private struct Hit {
        var id: LibraryItemID
        /// Nil: the title, the people, the source or a category.
        var line: Int?
        var score: Double
    }

    private struct Read: Sendable {
        var item: LibraryResult.Item
        var stamp: [MeetingQuery.Stamp]
        var names: [String: String] = [:]
        var guesses: [String: String] = [:]
        var passages: [MeetingQuery.Passage]
        var sights: [(moment: RecordingMoment, things: [String])] = []
    }

    private let meetings: MeetingStore
    private let recordings: RecordingStore
    private var entries: [LibraryItemID: Entry] = [:]
    /// How `entries` were read.
    private var isForAIApps = false
    /// Every distinct word, once: a line is a list of numbers, so looking through all of them is a table lookup a word.
    private var words: [SearchScorer.Word] = []
    private var numbers: [String: Int32] = [:]
    /// Speakers' names, whose words count for the lines they said.
    private var speakers: [String: [Int32]] = [:]

    public init(meetings: MeetingStore, recordings: RecordingStore) {
        self.meetings = meetings
        self.recordings = recordings
    }

    public var isEmpty: Bool { entries.isEmpty }

    /// What of these is still there, as of the last read: a deleted screen takes its text with it. Told by where a place is,
    /// not by its words, which a name or a spelling fix can change. Who said it in a recording is as of now.
    public func remaining(_ results: [LibraryResult]) -> [LibraryResult] {
        results.compactMap { result in
            var result = result
            let lines = entries[result.id]?.lines ?? []
            result.places = result.places.compactMap { place in
                guard let line = lines.first(where: { $0.source == place.source && $0.at == place.at && $0.picture == place.picture }) else { return nil }
                var place = place
                if case .recording = result.id { place.speaker = line.speaker }
                return place
            }
            if case .recording = result.id, let entry = entries[result.id] { result.item.people = entry.item.people }
            result.placeCount = result.places.count
            return result.places.isEmpty ? nil : result
        }
    }

    // MARK: Reading

    /// Reads what's new or changed since the last time and lets go of what was deleted. One call at a time. What isn't
    /// included is let go of too, and none of its files are opened. `forAIApps`, a private link's file name is never read
    /// in, from a title or a summary (`MCPBrowse`), so it can't be found by a guess either.
    public func refresh(meetings includesMeetings: Bool, recordings includesRecordings: Bool = true,
                        forAIApps: Bool = false) async {
        if isForAIApps != forAIApps { (entries, isForAIApps) = ([:], forAIApps) }
        var current: [LibraryItemID: Entry] = [:]
        var changed: [@Sendable () async -> Read] = []
        for meeting in includesMeetings ? await meetings.list() : [] {
            let item = Self.item(meeting), stamp = MeetingQuery.stamp(meeting)
            if let known = known(item, stamp) { current[item.id] = known } else {
                changed.append {
                    let content = MeetingQuery.load(meeting)
                    return Read(item: item, stamp: stamp, passages: content.turns + content.notes)
                }
            }
        }
        for recording in includesRecordings ? await recordings.list() : [] {
            let stamp = MeetingQuery.Stamp.of([RecordingStore.transcriptFile, RecordingStore.speakersFile, RecordingStore.notVoicesFile,
                                               RecordingStore.momentsFile, RecordingStore.summaryFile, RecordingSights.file], in: recordings.directory(recording.id))
            let (names, guesses) = await recordings.namesAndGuesses(recording.id), notVoices = await recordings.notVoices(recording.id)
            // What isn't a voice can still have another voice's label, from when the two were joined.
            let item = Self.item(recording, title: forAIApps ? MCPBrowse.title(recording) : recording.title,
                                 names: names.filter { !notVoices.contains($0.key) })
            if let known = known(item, stamp, names) { current[item.id] = known } else {
                changed.append { [recordings] in
                    let moments = await recordings.moments(recording.id)
                    let things = RecordingSights.load(moments, in: recordings.directory(recording.id))
                    return Read(item: item, stamp: stamp, names: names, guesses: guesses, passages: await Self.passages(recording, moments, names: names, forAIApps: forAIApps, in: recordings),
                                sights: moments.compactMap { moment in things[moment.id].map { (moment, $0) } })
                }
            }
        }
        await withTaskGroup(of: Read.self) { group in
            // A few at a time: text waiting to be numbered takes far more memory than it does after.
            var waiting = changed[...]
            for _ in 0..<MeetingQuery.readsAtOnce { if let read = waiting.popFirst() { group.addTask(operation: read) } }
            while let read = await group.next() {
                current[read.item.id] = entry(read)
                if let next = waiting.popFirst(), !Task.isCancelled { group.addTask(operation: next) }
            }
        }
        if !Task.isCancelled { entries = current }
    }

    /// Lets go of everything read.
    public func clear() {
        (entries, words, numbers, speakers) = ([:], [], [:], [:])
    }

    private func known(_ item: LibraryResult.Item, _ stamp: [MeetingQuery.Stamp], _ names: [String: String] = [:]) -> Entry? {
        // Another title can change what is taken out of a summary.
        guard var entry = entries[item.id], entry.stamp == stamp, entry.names == names, entry.item.title == item.title else { return nil }
        if entry.item != item { (entry.item, entry.facts) = (item, facts(item)) }
        return entry
    }

    private func entry(_ read: Read) -> Entry {
        Entry(item: read.item, stamp: read.stamp, names: read.names, guesses: read.guesses, facts: facts(read.item), lines: read.passages.map { passage in
            if let speaker = passage.speaker, speakers[speaker] == nil { speakers[speaker] = number(SearchScorer.words(speaker)) }
            return Line(source: passage.source, speaker: passage.speaker, at: passage.start, picture: passage.picture, text: passage.text,
                        words: number(passage.words))
        }, sights: read.sights.map { sight in
            Sight(picture: sight.moment.id, at: sight.moment.at, things: sight.things.map { ($0, number(SearchScorer.words($0))) })
        })
    }

    private func facts(_ item: LibraryResult.Item) -> [(text: String, words: [Int32])] {
        ([item.title, item.source] + item.people + item.labels).map { ($0, number(SearchScorer.words($0))) }
    }

    /// shortcut: words of deleted meetings and earlier names stay in the table until `clear`; they match nothing.
    private func number(_ found: [SearchScorer.Word]) -> [Int32] {
        found.map { word in
            if let number = numbers[word.normalized] { return number }
            let number = Int32(words.count)
            // The word alone, so it doesn't keep the whole text it came from.
            words.append(SearchScorer.Word(normalized: word.normalized, stem: word.stem, range: "".startIndex..<"".startIndex))
            numbers[word.normalized] = number
            return number
        }
    }

    private static func item(_ meeting: MeetingSummary) -> LibraryResult.Item {
        var people: [String] = []
        for name in meeting.speakers + meeting.participants
        where name != MeetingPostProcessor.microphoneLabel && !MeetingTimeline.isUnnamed(name) && !people.contains(name) { people.append(name) }
        return .init(id: .meeting(meeting.id), title: meeting.title, date: meeting.startedAt, duration: meeting.duration,
                     source: meeting.sourceName, people: people)
    }

    private static func item(_ recording: Recording, title: String, names: [String: String]) -> LibraryResult.Item {
        .init(id: .recording(recording.id), title: title, date: recording.addedAt, duration: recording.media?.duration ?? 0,
              source: [recording.source.name, recording.source.link?.channel].compactMap { $0 }.joined(separator: " · "),
              people: Set(names.values).sorted(), labels: recording.categories?.words ?? [])
    }

    private static func passages(_ recording: Recording, _ moments: [RecordingMoment], names: [String: String], forAIApps: Bool, in store: RecordingStore) async -> [MeetingQuery.Passage] {
        let turns = store.spoken(recording.id)?.turns ?? [], notVoices = await store.notVoices(recording.id)
        // One voice nobody named has nothing to say about who spoke.
        let named = !names.isEmpty || Set(turns.map { $0.label ?? $0.speaker }).count > 1
        // By `names`, which the entry is known by: they can have changed since.
        var found = turns.map { turn in
            let label = turn.label ?? turn.speaker
            return MeetingQuery.Passage(source: .transcript, speaker: named && !notVoices.contains(label) ? names[label] ?? label : nil, start: turn.start, end: turn.end, text: turn.text)
        }
        if var summary = await store.summary(recording.id) {
            if forAIApps { summary = MCPBrowse.shared(summary, of: recording, said: turns.map(\.text), names: names) }
            func add(_ text: String, at: Double?, picture: Int? = nil) {
                guard !text.isEmpty else { return }
                found.append(.init(source: .summary, speaker: nil, start: at, end: nil, text: summary.resolve(text, names: names), picture: picture))
            }
            add(summary.overview, at: nil)
            for point in summary.keyPoints { add(point.text, at: point.at, picture: point.moment) }
            for chapter in summary.chapters {
                add(chapter.title, at: chapter.start)
                for point in chapter.points { add(point.text, at: point.at, picture: point.moment) }
            }
        }
        for moment in moments {
            guard let text = moment.text, !text.isEmpty else { continue }
            found.append(.init(source: .screen, speaker: nil, start: moment.spans.first?.start ?? moment.at, end: nil,
                               text: text.split(whereSeparator: \.isWhitespace).joined(separator: " "), picture: moment.id))
        }
        return found
    }

    // MARK: Searching

    /// The best matches, best first. Any word can match and more of them rank higher; "quoted phrases" must appear as
    /// written; the last word also matches as the start of one while it isn't a word of its own here ("pric" finds pricing,
    /// "car" never finds card), since it may still be being typed. What pictures look like
    /// comes last, whatever it matches. `characters` is how long an excerpt gets. For a `question`, what counts is how telling
    /// the words found are, not how many: "might" and "our" are everywhere. In one of more than three words, a word also
    /// tells less the more meetings and recordings have it, and "keyword" hardly counts for "keyboard" where someone says keyboard.
    /// In one of a single word, places with only a near-miss come after every place with the word itself.
    public func search(_ text: String, characters: Int = 180, question: Bool = false) -> [LibraryResult] {
        page(text, characters: characters, question: question).results
    }

    /// Part of what `search` finds, and how many there are in all. `sights` is how many pictures by what they look like
    /// there's always room for, however many lines match.
    func page(_ text: String, characters: Int = 180, question: Bool = false, from offset: Int = 0, limit: Int = itemLimit,
              sights room: Int = 0) -> (results: [LibraryResult], total: Int) {
        let query = SearchQuery(text)
        let typing = text.last.map { $0.isLetter || $0.isNumber } ?? false
        let long = question && query.terms.count > 3
        let weights = weights(query, fuzzy: true, completing: typing, long: long)
        var found: [LibraryItemID: (facts: Double, lines: [Hit])] = [:]
        for hit in rank(query, weights, question: question, long: long) {
            if hit.line == nil { found[hit.id, default: (0, [])].facts = hit.score } else { found[hit.id, default: (0, [])].lines.append(hit) }
        }
        let sights = sights(query, weights)
        for id in sights.keys where found[id] == nil { found[id] = (0, []) }
        let order = found.map { id, hits in
            // Its best place, a little more for having several, and its title or a person first of all.
            (id: id, score: hits.facts * 1.5 + (hits.lines.first?.score ?? 0) + 0.15 * hits.lines.dropFirst().prefix(4).reduce(0) { $0 + $1.score },
             date: entries[id]!.item.date, name: "\(id)")
        }.sorted { ($0.score, $0.date, $0.name) > ($1.score, $1.date, $1.name) } // nothing but pictures scores 0; the name keeps pages apart
        let results = order.dropFirst(offset).prefix(limit).map { id, _, _, _ in
            let entry = entries[id]!, lines = found[id]!.lines, looks = sights[id] ?? []
            let names = entry.item.people + entry.item.labels
            return LibraryResult(item: entry.item,
                                 matched: found[id]!.facts > 0 ? entry.facts.filter { fact in names.contains(fact.text) && fact.words.contains { !weights[Int($0)].isEmpty } }.map(\.text) : [],
                                 places: lines.prefix(Self.placeLimit).map { place(entry.lines[$0.line!], query, weights, limit: characters) }
                                     + looks.prefix(max(room, Self.placeLimit - lines.count)),
                                 placeCount: lines.count + looks.count)
        }
        return (results, order.count)
    }

    /// Pictures that look like what's asked for, the ones covering most of it first. Stricter than words that were said:
    /// only the word itself counts, never its start or a near-miss, and the last word of what's on the picture has to be
    /// asked for, so a car seat isn't a car and red wine beside a car isn't a red car.
    private func sights(_ query: SearchQuery, _ weights: [[Double]]) -> [LibraryItemID: [LibraryResult.Place]] {
        let phrases = query.phrases.map { $0.map { numbers[$0] ?? -1 } }
        func terms(_ word: Int32) -> [Int] { weights[Int(word)].indices.filter { weights[Int(word)][$0] == 1 } }
        return entries.compactMapValues { entry in
            let places = entry.sights.compactMap { sight -> LibraryResult.Place? in
                let things = sight.things.filter { thing in
                    guard let last = thing.words.last else { return false }
                    return !terms(last).isEmpty || phrases.contains { $0.last == last && SearchScorer.contains(thing.words, $0) }
                }
                let covered = Set(things.flatMap(\.words).flatMap(terms))
                // A third of the words at least: one "person" in a long question says nothing.
                guard !things.isEmpty, covered.count * 3 >= query.terms.count,
                      phrases.allSatisfy({ phrase in things.contains { SearchScorer.contains($0.words, phrase) } }) else { return nil }
                return .init(source: .sight, at: sight.at, picture: sight.picture, excerpt: [ExcerptPart(text: things.map(\.text).joined(separator: ", "), isMatch: true)],
                             unchecked: query.terms.indices.filter { !covered.contains($0) }.map { query.terms[$0] })
            }
            return places.isEmpty ? nil : places.sorted { ($0.unchecked.count, $0.at ?? 0) < ($1.unchecked.count, $1.at ?? 0) }
        }
    }

    struct Excerpt: Sendable, Equatable {
        var item: LibraryResult.Item
        var place: LibraryResult.Place
        /// Names in its recording that nobody gave. All of them, as the title and a summary's text can have any.
        var guesses: [String: String] = [:]
        var text: String { place.excerpt.map(\.text).joined() }
    }

    /// All of it is still there, and voices still go by the names they were recognized under.
    func stillStands(_ excerpts: [Excerpt]) -> Bool {
        excerpts.allSatisfy { excerpt in
            guard let entry = entries[excerpt.item.id] else { return false }
            return RecordingStore.hold(excerpt.guesses, in: entry.names)
                && entry.lines.contains { $0.source == excerpt.place.source && $0.at == excerpt.place.at && $0.picture == excerpt.place.picture }
        }
    }

    /// The lines closest to any of these wordings, at most a few of each meeting or recording.
    func shortlist(_ wordings: [String], limit: Int, characters: Int) -> [Excerpt] {
        struct Key: Hashable { var id: LibraryItemID, line: Int }
        var found: [Key: (score: Double, excerpt: Excerpt)] = [:]
        for wording in wordings {
            // As words, whatever is quoted: a phrase the model made up needn't have been said that way.
            let query = SearchQuery(wording.filter { !"\"“”".contains($0) }), weights = weights(query, fuzzy: false, completing: false)
            for (place, hit) in rank(query, weights).lazy.filter({ $0.line != nil }).prefix(limit).enumerated() {
                let key = Key(id: hit.id, line: hit.line!), entry = entries[hit.id]!
                let score = 1 / Double(20 + place)
                if found[key] != nil { found[key]!.score += score; continue }
                var shown = self.place(entry.lines[key.line], query, weights, limit: characters)
                shown.excerpt = [ExcerptPart(text: shown.excerpt.map(\.text).joined(), isMatch: false)]
                found[key] = (score, Excerpt(item: entry.item, place: shown, guesses: entry.guesses))
            }
        }
        var taken: [LibraryItemID: Int] = [:]
        let order = found.sorted { a, b in
            (a.value.score, a.value.excerpt.item.date, b.key.line) > (b.value.score, b.value.excerpt.item.date, a.key.line)
        }
        return Array(order.map(\.value.excerpt).filter { excerpt in
            taken[excerpt.item.id, default: 0] += 1
            return taken[excerpt.item.id]! <= Self.placeLimit
        }.prefix(limit))
    }

    private func place(_ line: Line, _ query: SearchQuery, _ weights: [[Double]], limit: Int) -> LibraryResult.Place {
        let matched = Set(line.words.filter { !weights[Int($0)].isEmpty }.map { words[Int($0)].normalized } + query.phrases.joined())
        // Notes are Markdown; the rest is as it was said.
        let text = line.source == .notes ? line.text.replacingOccurrences(of: "**", with: "") : line.text
        return .init(source: line.source, speaker: line.speaker, at: line.at, picture: line.picture,
                     excerpt: MeetingQuery.excerpt(text, hit: .init(document: 0, score: 0, matched: matched, phrases: query.phrases), limit: limit))
    }

    /// Said, or in a title or a name. The table also has words of what was let go of, such as every meeting's once only
    /// recordings are searched.
    private func isSaid(_ word: Int32) -> Bool {
        entries.values.contains { $0.lines.contains { $0.words.contains(word) } || $0.facts.contains { $0.words.contains(word) } }
    }

    /// For each word in the library, how well it matches each term; empty for the many that match none.
    private func weights(_ query: SearchQuery, fuzzy: Bool, completing: Bool, long: Bool = false) -> [[Double]] {
        let scorer = SearchScorer(query: query, fuzzy: fuzzy)
        // Or what a picture shows, or in what a voice goes by, such as "Speaker 1".
        func isShown(_ word: Int32) -> Bool {
            let named = Set(speakers.filter { $0.value.contains(word) }.keys)
            return entries.values.contains { entry in
                entry.sights.contains { $0.things.contains { $0.words.contains(word) } } || !named.isEmpty && entry.lines.contains { $0.speaker.map(named.contains) == true }
            }
        }
        let last = completing ? query.terms.last.flatMap { term in
            term.count > 1 && !words.indices.contains { scorer.weight(term, words[$0]) == 1 && (isSaid(Int32($0)) || isShown(Int32($0))) } ? term : nil
        } : nil
        var rows = words.map { word in
            var row: [Double] = []
            for (index, term) in query.terms.enumerated() {
                var weight = scorer.weight(term, word)
                if weight < 0.8, term == last, word.normalized.hasPrefix(term) { weight = 0.8 }
                guard weight > 0 else { continue }
                if row.isEmpty { row = [Double](repeating: 0, count: query.terms.count) }
                row[index] = weight
            }
            return row
        }
        guard long else { return rows }
        // Someone says the word itself, so one a letter off is more likely another word than a misheard one. Still found,
        // as it can be misheard elsewhere. "feature" for "features" is no near-miss.
        for (index, term) in query.terms.enumerated() where rows.indices.contains(where: { !rows[$0].isEmpty && rows[$0][index] == 1 && isSaid(Int32($0)) }) {
            for word in rows.indices where !rows[word].isEmpty && rows[word][index] < 0.8 && !term.hasPrefix(words[word].normalized) { rows[word][index] *= 0.25 }
        }
        return rows
    }

    /// Lines and titles that match, best first, scored as `SearchScorer.rank` does. A line has to match by itself; its
    /// speaker and its meeting's title and people then count for the words it lacks.
    private func rank(_ query: SearchQuery, _ weights: [[Double]], question: Bool = false, long: Bool = false) -> [Hit] {
        let terms = query.terms.count, parts = Double(terms + query.phrases.count)
        let phrases = query.phrases.map { $0.compactMap { numbers[$0] } }
        // A quoted word that was never said anywhere.
        guard parts > 0, zip(phrases, query.phrases).allSatisfy({ $0.count == $1.count }) else { return [] }
        let wanted = weights.map { !$0.isEmpty }
        func best(_ words: [Int32]) -> [Double] {
            words.reduce(into: [Double](repeating: 0, count: terms)) { best, word in
                for (term, weight) in weights[Int(word)].enumerated() where weight > best[term] { best[term] = weight }
            }
        }

        var candidates: [(id: LibraryItemID, line: Int, counts: [Double])] = []
        var known: [LibraryItemID: [Double]] = [:]
        var frequency = [Double](repeating: 0, count: terms), spread = frequency, total = 0.0, length = 0.0
        for (id, entry) in entries {
            total += Double(entry.lines.count)
            let before = frequency, facts = best(entry.facts.flatMap(\.words))
            known[id] = facts
            for (index, line) in entry.lines.enumerated() {
                length += Double(line.words.count)
                var counts: [Double] = []
                for word in line.words where wanted[Int(word)] {
                    if counts.isEmpty { counts = [Double](repeating: 0, count: terms) }
                    for (term, weight) in weights[Int(word)].enumerated() { counts[term] += weight }
                }
                for (term, count) in counts.enumerated() where count > 0 { frequency[term] += 1 }
                // Every quoted phrase is a match by itself: the other words can be the speaker's name.
                guard !counts.isEmpty || !phrases.isEmpty, phrases.allSatisfy({ SearchScorer.contains(line.words, $0) }) else { continue }
                candidates.append((id, index, counts.isEmpty ? [Double](repeating: 0, count: terms) : counts))
            }
            for term in 0..<terms where frequency[term] > before[term] || facts[term] > 0 { spread[term] += 1 }
        }
        let average = max(1, length / max(1, total))
        func rarity(of count: Double, in total: Double) -> Double { log(1 + (total - count + 0.5) / (count + 0.5)) }
        // Small talk is in few lines but nearly every meeting; what a long question is about is in few of both.
        let rarity = zip(frequency, spread).map { rarity(of: $0, in: total) * (long ? rarity(of: $1, in: Double(entries.count)) : 1) }
        let phraseScore = query.phrases.reduce(0) { $0 + 3 * Double($1.count) }
        // How much of what was asked for each word is.
        let shares = question ? rarity.map { $0 / rarity.reduce(0, +) * Double(terms) } : [Double](repeating: 1, count: terms)

        // Small enough that no number of near-misses adds up to the word itself. Among themselves they rank as they did.
        let single = question && terms == 1 && phrases.isEmpty
        func standing(_ best: [Double]) -> Double { single && best[0] < 1 ? 1e-6 : 1 }

        var hits: [Hit] = []
        for (id, entry) in entries {
            let facts = known[id]!
            let found = zip(facts, shares).reduce(Double(phrases.count)) { $1.0 > 0 ? $0 + $1.1 * (long ? $1.0 : 1) : $0 }
            guard found > 0, phrases.allSatisfy({ phrase in entry.facts.contains { SearchScorer.contains($0.words, phrase) } }) else { continue }
            let score = zip(facts, rarity).reduce(phraseScore) { $0 + $1.0 * $1.1 * 2.2 }
            hits.append(Hit(id: id, line: nil, score: score * pow(found / parts, 2) * standing(facts)))
        }
        for (id, index, counts) in candidates {
            let line = entries[id]!.lines[index]
            let speaker = line.speaker.flatMap { speakers[$0] }.map(best), facts = known[id]!
            var score = phraseScore, found = Double(phrases.count)
            for term in 0..<terms {
                let count = counts[term], sure: Double
                if count > 0 {
                    sure = min(1, count)
                    score += rarity[term] * count * 2.2 / (count + 1.2 * (0.25 + 0.75 * Double(line.words.count) / average))
                } else if let speaker, speaker[term] > 0 {
                    sure = speaker[term]
                    score += rarity[term] * speaker[term]
                } else if facts[term] > 0 {
                    sure = facts[term]
                    score += rarity[term] * facts[term] * 0.5
                } else { continue }
                found += shares[term] * (long ? sure : 1)
            }
            hits.append(Hit(id: id, line: index, score: score * pow(found / parts, 2) * (single ? standing(best(line.words)) : 1)))
        }
        return hits.sorted { ($0.score, -($0.line ?? 0)) > ($1.score, -($1.line ?? 0)) }
    }
}
