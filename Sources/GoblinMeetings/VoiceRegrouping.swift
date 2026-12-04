import Foundation

/// The speaker model gives each voice it hears a slot, and now and then puts someone new in a slot another voice already
/// has: in one call a colleague's first two minutes went into the slot of someone who had spoken once, before the model
/// opened a slot of their own. That voice's voiceprint was then half of each, matched neither, and the lines read as one
/// unknown person. So after the call each voice is checked line by line: every line long enough gets its own voiceprint,
/// a voice's lines are grouped by how alike they sound, and a group that clearly sounds like another voice moves to it.
///
/// Calibrated on 22 calls and conversations with their audio: it moved the lines in both calls where the model had done
/// this (0.96 like the voice they belonged to, 0.66 and 0.79 like their own) and one line of a conversation that the
/// transcript showed was the person on both sides of it, and nothing else.
public enum VoiceRegrouping {
    /// Lines of one voice are one group while they're at least this alike on average. Within a call the two people put
    /// together were 0.60–0.78 alike, one person's lines 0.85–0.95. At 0.70 one mixed slot stayed one group; at 0.80 a
    /// person's own lines began to fall apart.
    static let groupThreshold: Float = 0.75
    /// A group moves only to a voice it's at least this like...
    static let moveThreshold: Float = 0.85
    /// ...and at least this much more like than the rest of its own voice.
    static let moveMargin: Float = 0.10
    /// The least clean speech a line's own voiceprint is made from, as for a voice's.
    static let minimumSeconds = VoiceStretches.minimumSeconds

    /// A line moved to another voice.
    public struct Move: Sendable, Equatable {
        public var index: Int
        public var from: String
        public var to: String
    }

    /// One line's voiceprint.
    struct Line {
        var index: Int
        var label: String
        /// The line's clean speech: how much of its voice it is.
        var seconds: Double
        var embedding: [Float]
        /// What its voiceprint was made from, which is as far as the voiceprint speaks for it.
        var sampled: Double { min(seconds, VoiceStretches.budget) }
    }

    /// `turns` on `track` with their lines moved where they belong; other tracks' turns are left alone. `audio` is that
    /// track's; `overlaps` where the speaker model heard two voices at once, and `excluded` anything else not to listen
    /// to (muted or dictated stretches on the microphone).
    static func regroup(_ turns: [TranscriptTurn], track: MeetingTrack, audio: [Float], overlaps: [ClosedRange<Double>] = [],
                        excluded: [ClosedRange<Double>] = [], embed: VoiceprintEmbed) async throws -> (turns: [TranscriptTurn], moves: [Move]) {
        guard !audio.isEmpty else { return (turns, []) }
        // Each line's voiceprint, from what of it nobody else was heard over.
        var lines: [Line] = []
        for index in turns.indices where turns[index].track == track {
            try Task.checkCancellation()
            // All of the line's clean speech says how much of the voice it is; the voiceprint is made from no more of
            // it than a voice's is.
            let clean = VoiceStretches.pieces(ofTurn: index, in: turns, overlaps: overlaps + excluded, budget: .infinity)
            let seconds = clean.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
            guard seconds >= minimumSeconds else { continue }
            let pieces = seconds <= VoiceStretches.budget ? clean : VoiceStretches.pieces(ofTurn: index, in: turns, overlaps: overlaps + excluded)
            let embedding = try await embed(VoiceStretches.samples(pieces, from: audio))
            lines.append(Line(index: index, label: turns[index].label ?? turns[index].speaker, seconds: seconds,
                              embedding: Voiceprint.normalized(embedding)))
        }
        try Task.checkCancellation()
        let moves = moves(lines)
        var result = turns
        for move in moves {
            result[move.index].label = move.to
            result[move.index].speaker = move.to
        }
        return (result, moves)
    }

    /// Which lines move. Each voice's lines are grouped; its group with the most speech is the voice itself, and every
    /// other group moves to the voice whose own group it's like enough, by `moveThreshold` and `moveMargin`.
    static func moves(_ lines: [Line]) -> [Move] {
        var labels: [String] = []
        for line in lines where !labels.contains(line.label) { labels.append(line.label) }
        let grouped = labels.map { label in groups(lines.filter { $0.label == label }) }
        let main = grouped.map { mean($0[0]) }
        var moves: [Move] = []
        for (voice, groups) in grouped.enumerated() {
            for group in groups.dropFirst() {
                let print = mean(group)
                let own = Voiceprint.similarity(print, main[voice])
                guard let (other, similarity) = main.indices.filter({ $0 != voice })
                    .map({ ($0, Voiceprint.similarity(print, main[$0])) }).max(by: { $0.1 < $1.1 }),
                    similarity >= moveThreshold, similarity - own >= moveMargin else { continue }
                moves += group.map { Move(index: $0.index, from: labels[voice], to: labels[other]) }
            }
        }
        return moves.sorted { $0.index < $1.index }
    }

    /// One voice's lines grouped by average linkage: the two groups most alike on average join while that's at least
    /// `groupThreshold`. Most speech first.
    static func groups(_ lines: [Line]) -> [[Line]] {
        let count = lines.count
        var alike = [[Float]](repeating: [Float](repeating: 0, count: count), count: count)
        for a in 0..<count {
            for b in a..<count {
                let similarity = Voiceprint.similarity(lines[a].embedding, lines[b].embedding)
                alike[a][b] = similarity
                alike[b][a] = similarity
            }
        }
        var groups: [[Int]] = (0..<count).map { [$0] }
        while groups.count > 1 {
            var best: (similarity: Float, a: Int, b: Int)?
            for a in groups.indices {
                for b in groups.indices where b > a {
                    var total: Float = 0
                    for x in groups[a] { for y in groups[b] { total += alike[x][y] } }
                    let similarity = total / Float(groups[a].count * groups[b].count)
                    if best == nil || similarity > best!.similarity { best = (similarity, a, b) }
                }
            }
            guard let best, best.similarity >= groupThreshold else { break }
            groups[best.a] += groups.remove(at: best.b)
        }
        func seconds(_ group: [Int]) -> Double { group.reduce(0) { $0 + lines[$1].seconds } }
        return groups.sorted { seconds($0) > seconds($1) }.map { $0.sorted().map { lines[$0] } }
    }

    /// A group's voiceprint: its lines' directions weighted by how much speech each was made from.
    static func mean(_ group: [Line]) -> [Float] {
        guard let first = group.first else { return [] }
        var sum = [Float](repeating: 0, count: first.embedding.count)
        for line in group where line.embedding.count == sum.count {
            for index in sum.indices { sum[index] += Float(line.sampled) * line.embedding[index] }
        }
        return Voiceprint.normalized(sum)
    }
}
