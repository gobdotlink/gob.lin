import Foundation

/// The Hoard as it travels between a person's devices: every find, and each shelf's number, for progress toward the
/// next treasure. iCloud keeps only the last copy written, so the copy itself merges: copies can meet in any order, any
/// number of times, and every device settles on the same Hoard. Treasures are never taken back, so merging only adds.
/// What's new since the last visit and what's waiting to be celebrated belong to each device and stay there.
public struct SyncedHoard: Codable, Equatable, Sendable {
    /// Where the copy lives in the iCloud key-value store, shared by every device.
    public static let cloudKey = "hoard"

    public struct Find: Codable, Equatable, Sendable {
        /// When the first device to find it did. Written as JSON's default for a date: seconds since 1 January 2001.
        public var date: Date
        /// Found when a Hoard first counted, from what was already there, so `date` isn't a day to show.
        public var before: Bool

        // ponytail: device clocks decide which find came first; a clock set wrong moves a treasure's date by as much.
        func wins(over other: Find) -> Bool {
            // The same instant: any rule works as long as every device applies the same one.
            date != other.date ? date < other.date : before && !other.before
        }
    }

    /// Raise this only when the copy gains something an older gob.lin would drop on writing it back, such as a field
    /// on a find. A gob.lin that reads a higher number leaves the copy alone until it's updated. New treasures and
    /// shelves don't need it: ids and shelf keys a build doesn't know pass through it untouched.
    var version = 1
    /// Keyed by `Treasure.id`. Ids this build doesn't know are kept, so an older gob.lin never loses a newer one's finds.
    public internal(set) var finds: [String: Find] = [:]
    /// Each shelf's number, keyed by `HoardShelf.rawValue`, in the units `HoardShelf.phrase` reads; a shelf that isn't
    /// here is at 0. Secrets have no number: they're in `finds`.
    // ponytail: the largest number any device counted. Dictations travel with History, so those shelves agree, but a
    // Mac counts only its own meetings, people and marks: two Macs with different meetings show the larger count, not
    // the two together. Keep a number per device and add them up if that ever matters.
    public internal(set) var numbers: [String: Int] = [:]

    public init() {}

    /// Nil when the copy can't be read, such as one from a newer gob.lin.
    public init?(data: Data) {
        guard let copy = try? JSONDecoder().decode(Self.self, from: data), copy.version == 1 else { return nil }
        self = copy
    }

    /// What this device has found and counted.
    init(_ ledger: HoardLedger, stats: HoardStats?, calendar: Calendar = .current) {
        finds = ledger.found.mapValues { Find(date: $0.date, before: $0.before) }
        guard let stats else { return }
        for shelf in HoardShelf.allCases where shelf != .secrets {
            let number = stats.value(shelf, calendar: calendar)
            if number > 0 { numbers[shelf.rawValue] = number }
        }
    }

    public func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(self)
    }

    /// Every find either copy has, each with its earlier date, and the larger of each shelf's numbers.
    func merging(_ other: Self) -> Self {
        var result = self
        result.finds.merge(other.finds) { mine, theirs in theirs.wins(over: mine) ? theirs : mine }
        result.numbers.merge(other.numbers, uniquingKeysWith: max)
        return result
    }
}

extension HoardLedger {
    /// One round of syncing this device's Hoard with `remote`, the copy in iCloud, if any; `stats` are its latest
    /// numbers, nil before its first count. Files what other devices found, then returns the copy to write to iCloud,
    /// or nil when iCloud is missing nothing from here, so two devices never keep answering each other. A copy this
    /// build can't read is left alone, because writing over it would drop what a newer gob.lin put there.
    public mutating func syncRound(remote: Data?, stats: HoardStats?, calendar: Calendar = .current) -> Data? {
        var copy = SyncedHoard()
        if let remote {
            guard let read = SyncedHoard(data: remote) else { return nil }
            copy = read
        }
        adopt(copy)
        let merged = copy.merging(SyncedHoard(self, stats: stats, calendar: calendar))
        return merged == copy ? nil : try? merged.data()
    }

    /// Files the treasures another device found first, with the date it found them. They aren't new and aren't
    /// celebrated here, even ones this device had also just found: that happened where they were found. `started`
    /// stays as it is, so this device's first count still files what was already there quietly.
    mutating func adopt(_ copy: SyncedHoard) {
        // A treasure this build doesn't know waits in the copy until a build that knows it reads it.
        for (id, theirs) in copy.finds where Hoard.treasure(id) != nil {
            if let mine = found[id], !theirs.wins(over: .init(date: mine.date, before: mine.before)) { continue }
            found[id] = Find(date: theirs.date, before: theirs.before)
            unseen.remove(id)
            pending.remove(id)
        }
    }
}
