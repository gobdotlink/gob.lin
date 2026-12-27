/// Where there is something to hear. Told apart from silence as the engine of the larger model does (see THIRD_PARTY_NOTICES.md).
enum Sound {
    static let rate = 16_000
    /// The longest piece the model takes.
    static let longest = 35 * rate
    /// The model often mishears a last piece that is shorter.
    private static let shortestLast = 3 * rate
    private static let tenth = rate / 10
    private static let moment = rate / 20
    /// What lies around a sound stays with it.
    private static let around = rate

    /// `range` in pieces the model takes, each but the last ending in the quietest tenth of a second of its last five.
    static func pieces(_ samples: [Float], _ range: Range<Int>) -> [Range<Int>] {
        var all: [Range<Int>] = [], start = range.lowerBound
        while range.upperBound - start > longest {
            let latest = min(start + longest, range.upperBound - shortestLast)
            let end = quietest(samples, latest - 5 * rate..<latest, for: tenth)
            all.append(start..<end)
            start = end
        }
        if start < range.upperBound { all.append(start..<range.upperBound) }
        return all
    }

    /// The middle of the quietest `length` samples in `range`, where a cut goes through no word.
    static func quietest(_ samples: [Float], _ range: Range<Int>, for length: Int) -> Int {
        var best = range.upperBound, least = Float.infinity
        for at in stride(from: range.lowerBound, through: range.upperBound - length, by: max(1, length / 3)) {
            let power = power(samples, at..<at + length)
            if power < least { (least, best) = (power, at + length / 2) }
        }
        return best
    }

    /// The places that stand out of the room, with a second around each. The model overlooks a short remark that stands in a
    /// long silence, and hears it once the silence is gone.
    static func occupied(_ samples: [Float]) -> [Range<Int>] {
        let levels = levels(samples, 0..<samples.count, hiss)
        // Seven decibels over the room may be a faint voice, −46 dB is never empty, and under −90 dB there is nothing.
        let empty = min(max(room(levels) * 5, 1e-9), loud)
        var all: [Range<Int>] = []
        for (i, level) in levels.enumerated() where level > empty {
            let place = max(0, i * moment - around)..<min(samples.count, (i + 1) * moment + around)
            if let last = all.last, place.lowerBound <= last.upperBound + 2 * rate {
                all[all.count - 1] = last.lowerBound..<place.upperBound
            } else {
                all.append(place)
            }
        }
        return all
    }

    /// Nothing stands out of the room in `range`, for which the second on each side counts too. A loud room is never quiet,
    /// and neither is one that hisses more than it hums: both can hide a voice.
    static func isQuiet(_ samples: [Float], _ range: Range<Int>) -> Bool {
        func wider(by margin: Int) -> Range<Int> { max(0, range.lowerBound - margin)..<min(samples.count, range.upperBound + margin) }
        let (wide, near) = (wider(by: rate), wider(by: rate / 4))
        let (hisses, hums) = (room(levels(samples, wide, hiss)), room(levels(samples, wide, power)))
        return hisses <= loud && hisses <= hums && (levels(samples, near, hiss).max() ?? 0) <= hisses * 2
            && (levels(samples, near, power).max() ?? 0) <= hums * 10
    }

    private static let loud: Float = 2.5e-5

    private static func levels(_ samples: [Float], _ range: Range<Int>, _ level: ([Float], Range<Int>) -> Float) -> [Float] {
        stride(from: range.lowerBound, through: range.upperBound - moment, by: moment).map { level(samples, $0..<$0 + moment) }
    }

    /// The quietest tenth, without the moments in which a device gave nothing at all.
    private static func room(_ levels: [Float]) -> Float {
        let sounding = levels.filter { $0 > 0 }.sorted()
        return sounding.isEmpty ? 0 : sounding[sounding.count / 10]
    }

    private static func power(_ samples: [Float], _ range: Range<Int>) -> Float {
        samples.withUnsafeBufferPointer { s in
            var sum: Float = 0
            for i in range { sum += s[i] * s[i] }
            return sum / Float(range.count)
        }
    }

    /// The power of the difference between a sample and the next, in which a hum counts little.
    private static func hiss(_ samples: [Float], _ range: Range<Int>) -> Float {
        samples.withUnsafeBufferPointer { s in
            var sum: Float = 0
            for i in range.dropFirst() {
                let d = s[i] - s[i - 1]
                sum += d * d
            }
            return sum / Float(range.count)
        }
    }
}
