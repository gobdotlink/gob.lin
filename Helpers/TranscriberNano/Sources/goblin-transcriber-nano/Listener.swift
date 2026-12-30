/// Words said without a long silence between them. `missing`: some of them could not be written down.
struct Passage: Encodable, Equatable {
    var event = "part"
    var start, end: Double
    var missing: Bool
    var words: [Spoken]
}

/// Turns blocks of a recording into passages, and sees to it that nothing said gets lost without a word about it.
struct Listener {
    let read: ([Float]) throws -> Reading
    let note: (String) -> Void
    /// Seconds of sound whose words are lost.
    private(set) var missing = 0.0

    init(read: @escaping ([Float]) throws -> Reading, note: @escaping (String) -> Void) {
        self.read = read
        self.note = note
    }

    /// Sound without words is heard again from this length on, and at most so many times.
    private static let gap = 3 * Sound.rate, rounds = 3

    private struct Said {
        var range: Range<Int>
        var words: [Spoken]
        var lost: Bool
        var cutLoop: Bool
    }

    /// The words of a block that begins `offset` seconds into the recording. `progress` hears the seconds of it that are done.
    mutating func hear(_ block: [Float], offset: Double, progress: (Double) throws -> Void) throws -> [Passage] {
        // The places with something to hear, one after the other without the silences between them.
        let places = Sound.occupied(block)
        let sound = places.flatMap { block[$0] }
        var at = 0
        let starts = places.map { place in
            defer { at += place.count }
            return at
        }
        func place(_ second: Double) -> Int { starts.lastIndex { Double($0) / Double(Sound.rate) <= second } ?? 0 }
        /// Where in the recording that second of place `i` lies. A word over a joint stays in its place.
        func original(_ i: Int, _ second: Double) -> Double {
            let inside = min(max(0, second * Double(Sound.rate) - Double(starts[i])), Double(places[i].count))
            return offset + (Double(places[i].lowerBound) + inside) / Double(Sound.rate)
        }

        var all: [Said] = []
        for piece in Sound.pieces(sound, 0..<sound.count) {
            all += try hear(piece, of: sound)
            let end = Double(piece.upperBound) / Double(Sound.rate)
            try progress(original(place(end), end) - offset)
        }
        // Of a piece in two languages the model can write down one only. Where there is sound but no word, it listens once more
        // to that alone. A retry that runs on is useful only if we found where the loop began.
        var tried: Set<Range<Int>> = []
        for _ in 0..<Self.rounds {
            let silent = gaps(all, sound).filter { !tried.contains($0) }
            if silent.isEmpty { break }
            for piece in silent {
                all += try hear(piece, of: sound).filter { !$0.words.isEmpty && (!$0.lost || $0.cutLoop) }
            }
            tried.formUnion(silent)
        }
        for said in all where said.lost {
            let end = seconds(said.range.upperBound)
            // Estimated words can fill the whole piece. Without a known end to the prefix, count the piece as before.
            if said.cutLoop, let last = said.words.last, thousandths(last.end) < thousandths(end) {
                missing += end - last.end
            } else {
                missing += seconds(said.range.count)
            }
        }

        var passages: [Passage] = [], current: (said: Int, place: Int)?
        let words = all.enumerated().flatMap { i, said in
            // One without words still says where they are missing.
            (said.words.isEmpty && said.lost ? [Spoken(text: "", start: seconds(said.range.lowerBound), end: seconds(said.range.upperBound))] : said.words)
                .map { (said: i, lost: said.lost, word: $0) }
        }
        for (said, lost, word) in words.enumerated().sorted(by: { ($0.element.word.start, $0.offset) < ($1.element.word.start, $1.offset) }).map(\.element) {
            let its = place((word.start + word.end) / 2)
            let (start, end) = (thousandths(original(its, word.start)), thousandths(original(its, word.end)))
            if current == nil || current! != (said, its) { passages.append(Passage(start: start, end: end, missing: false, words: [])) }
            current = (said, its)
            let i = passages.count - 1
            passages[i].end = max(passages[i].end, end)
            passages[i].missing = passages[i].missing || lost
            if !word.text.isEmpty { passages[i].words.append(Spoken(text: word.text, start: start, end: end)) }
        }
        return passages
    }

    /// The words of a piece the model takes. Where there is sound but no word it listens once more, as `hear` does.
    func glance(_ sound: [Float]) throws -> [Spoken] {
        var all = try hear(0..<sound.count, of: sound)
        for piece in gaps(all, sound) { all += try hear(piece, of: sound).filter { !$0.words.isEmpty && (!$0.lost || $0.cutLoop) } }
        // Words found later go between those around them. Each run from one hearing is a passage of its own.
        let words = all.enumerated().flatMap { i, said in said.words.map { (said: i, word: $0) } }.enumerated()
            .sorted { ($0.element.word.start, $0.offset) < ($1.element.word.start, $1.offset) }.map(\.element)
        var passages: [[Spoken]] = [], current: Int?
        for (said, word) in words {
            if said == current { passages[passages.count - 1].append(word) } else { passages.append([word]) }
            current = said
        }
        return Spoken.joined(passages)
    }

    private func thousandths(_ second: Double) -> Double { (second * 1000).rounded() / 1000 }
    private func seconds(_ samples: Int) -> Double { Double(samples) / Double(Sound.rate) }

    /// One piece. Where the model runs on, it hears the halves by themselves, down to a few seconds.
    private func hear(_ range: Range<Int>, of sound: [Float]) throws -> [Said] {
        let reading = try read(Array(sound[range]))
        if reading.ranOn, range.count >= Reading.divisible {
            let quarter = range.count / 4
            let middle = Sound.quietest(sound, range.lowerBound + quarter..<range.upperBound - quarter, for: Sound.rate / 10)
            return try hear(range.lowerBound..<middle, of: sound) + hear(middle..<range.upperBound, of: sound)
        }
        // What it wrote before it lost the sound was said.
        let text = reading.ranOn ? Reading.beforeLoop(reading.text) : reading.text, start = seconds(range.lowerBound)
        let timed = reading.timed.map { Spoken(text: $0.text, start: start + $0.start, end: start + $0.end) }
        let (words, guessed) = Spoken.words(of: text, timed: timed, in: start...seconds(range.upperBound))
        if guessed > 0 { note("\(guessed) of \(words.count) words have a time estimated from their neighbours") }
        return [Said(range: range, words: words, lost: reading.ranOn, cutLoop: text != reading.text)]
    }

    /// Where there is something to hear between two words, or before the first or after the last, in pieces the model takes.
    private func gaps(_ all: [Said], _ sound: [Float]) -> [Range<Int>] {
        var from = 0, gaps: [Range<Int>] = []
        // Lost sound has been heard already, as often as it can be.
        let taken = all.flatMap { said in said.lost ? [said.range] : said.words.map { Int($0.start * Double(Sound.rate))..<Int(max($0.start, $0.end) * Double(Sound.rate)) } }
        for range in taken.sorted(by: { $0.lowerBound < $1.lowerBound }) + [sound.count..<sound.count] {
            if range.lowerBound >= from + Self.gap {
                // Without the ends of the words around it, which are not quiet.
                let inside = from + Sound.rate / 2..<range.lowerBound - Sound.rate / 2
                if !Sound.isQuiet(sound, inside) { gaps += Sound.pieces(sound, from..<range.lowerBound) }
            }
            from = max(from, range.upperBound)
        }
        return gaps
    }
}
