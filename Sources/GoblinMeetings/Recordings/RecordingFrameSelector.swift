import Foundation

/// Chooses the moments of a finished video worth a picture, from visual samples in playback order.
///
/// A video is cut into stretches. A held stretch is one look that stays put for `settle`, however short, with tiles
/// that keep moving (a camera tile, a clock) left out; a moving one never does (a walk, a film), and is divided at its
/// cuts and every `coverage` seconds. A look that comes back adds a span to the moment it was, so each visit stays
/// separate. Fades, flashes and blank frames never hold, so they only end one stretch and begin the next.
///
/// Unlike `ShareFrameSelector`, which runs live on one sample a second, this works on real frame times and can judge
/// a stretch by what came after it. It keeps times, never pictures: the video is still there to take them from.
struct RecordingFrameSelector {
    typealias Span = MeetingScreen.Span

    struct Pick: Sendable {
        let id: Int
        /// The sharpest settled frame, and the stretch it has to come from.
        var at: Double
        var within: Span
        var spans: [Span]
        var reason: RecordingMoment.Reason
        /// Tiles that aren't as they were in the look before, leaving out places that change all the time. 0 for what's
        /// most likely the pointer.
        var change: Int
        /// No part of it ever held still.
        var moving: Bool
        /// A look soon after has all of this and more: the next line of a terminal, the next point of a slide.
        var addedTo = false
        /// What the ones it adds to were worth: it stands for them too.
        var carried = 0.0
        /// An earlier pick that differs only around what keeps moving in this one: most likely the same person again.
        var like: Int?
        var look: ScreenSignature
        /// 0 for tiles that moved while it was on.
        var still: [UInt8]
    }

    // Times, in seconds.
    /// How long a look has to stay put to count. Under half a second, so a dialog shown for that long does.
    static let settle = 0.25
    /// A look held for less than this counts only when it's a whole new screen after a clean cut, or an earlier one came
    /// back after it: typing, scrolling and animations pass through many. A change no bigger than a pointer has to hold
    /// this long too.
    static let rest = 1.0
    static let brief = 3.0
    static let coverage = 10.0
    /// Shorter than this between two showings, with nothing kept from it, it was on all along.
    static let gap = 2.0
    // Sizes, in tiles of 14,400.
    /// What a pointer moving over the screen touches: where it was and where it is.
    static let pointer = 24
    /// As for a live share: from here on it's another screen, not the same one with something changed.
    static let newScreen = ScreenSignature.tileCount / 100
    /// Subtitles and tickers stay under this, however often they change.
    static let overlay = ScreenSignature.tileCount / 20
    /// How near to a place that keeps moving a small change is put down to it.
    static let beside = 8
    /// Shares of the frame.
    static let motionFloor = 0.4
    static let cut = 0.35
    static let alike = 0.2

    private struct Look {
        var signature: ScreenSignature
        var at: Double
    }

    private struct Stretch {
        var start: Double
        var end = 0.0
        /// How it looks; nil while it keeps moving.
        var held: ScreenSignature?
        let first: Look
        var best: Look
        var change = ScreenSignature.tileCount
        /// Differs from the look before by no more than a pointer, or only where the picture changes all the time.
        var overlay = false
        /// It appeared at once, or a frame of it has since stayed exactly the same for `rest`. Text being typed does neither.
        var settled = false
        /// It replaced the look before from one frame to the next, or something that had only just come up itself.
        var clean = false
        /// It began with a cut.
        var cut = false
        /// A stretch carried on after `coverage` seconds, not a new shot.
        var continued = false
        /// How much of the frame changed on its first frame, on the frame that ended it, and on average between.
        var entry = 0.0, exit = 0.0, motion = 0.0, frames = 0.0
        var still: [UInt8] = []

        init(start: Double, end: Double = 0, held: ScreenSignature? = nil, best: Look, change: Int = ScreenSignature.tileCount,
             continued: Bool = false, entry: Double = 0) {
            (self.start, self.end, self.held, first, self.best) = (start, end, held, best, best)
            (self.change, self.continued, self.entry) = (change, continued, entry)
        }

        mutating func consider(_ look: Look) {
            if look.signature.sharpness > best.signature.sharpness * 1.02 { best = look }
        }

        /// A frame gone by without holding: a moving stretch's own.
        mutating func pass(_ look: Look) { if held == nil { consider(look) } }
    }

    /// A look that isn't the current one, waiting to see whether it holds.
    private struct Pending {
        /// The first frame of what may be holding, and the latest one that still looks like it.
        var anchor: Look
        var latest: Look
        var since: Double
        var sharpest: Look
        var small: Bool
        var entry: Double
        var cut: Bool
        /// How often it turned out not to be holding yet.
        var moves = 0
    }

    private(set) var picks: [Pick] = []
    private let limit: Int
    private let duration: Double
    private var nextID = 0
    private var last: Look?
    private var current: Stretch?
    /// Over, but what it was depends on what comes next.
    private var closed: Stretch?
    private var pending: Pending?
    /// The pick before `closed`.
    private var previous: Int?
    /// What's gone by since then without being worth a picture, as one stretch.
    private var skipped: Stretch?

    /// Per tile, whether it changed in each of the last 64 seconds (bit 0 is this one), and when it last did.
    private var history = [UInt64](repeating: 0, count: ScreenSignature.tileCount)
    /// The seconds of those in which much of the frame changed. A film says nothing about where the subtitles are.
    private var wide: UInt64 = 0
    private var changedAt = [Double](repeating: 0, count: ScreenSignature.tileCount)
    private static let allTiles = [UInt8](repeating: 1, count: ScreenSignature.tileCount)
    /// 0 for tiles changing in at least four of the last eight seconds, and their neighbours.
    private var still = Self.allTiles
    private var busy = 0
    private var second = 0
    /// The first frame of this second. Something drifting slowly is only seen to move against that.
    private var secondAgo: ScreenSignature?
    /// How much of the frame has been changing from one frame to the next, lately.
    private var pace = 0.0
    /// When enough tiles last changed a lot at once, when much of the frame last changed at all, and when a held look
    /// was last not quite itself.
    private var jumpedAt = -Double.infinity
    private var wavered = -Double.infinity
    private var movedAt = -Double.infinity
    /// Where the video last couldn't be read.
    private var brokeAt = -Double.infinity

    /// `limit` is how many picks to come out with at most, spread over `duration`.
    init(duration: Double, limit: Int) {
        self.duration = duration
        self.limit = limit
    }

    mutating func observe(_ signature: ScreenSignature, at time: Double) {
        guard !signature.isBlank else { return end(at: time) }
        // Before this frame is looked at: the one before it lasted until now, however long that is.
        holdIfSettled(at: time)
        let look = Look(signature: signature, at: time)
        defer { last = look }
        guard let before = last?.signature else {
            pending = Pending(anchor: look, latest: look, since: time, sharpest: look, small: false, entry: 1, cut: true)
            jumpedAt = time
            return
        }
        let moved = mark(before, signature, at: time)
        // What was moving says nothing about what will after a cut, unless it's as small as a camera tile.
        if isCut(moved), busy > ScreenSignature.tileCount / 10 { forget() }
        defer { pace = pace * 0.7 + moved * 0.3 }

        let off = current?.held.map { Self.differing($0, signature, in: still) }
        if off == 0 {
            pending = nil
            current?.consider(look)
            if let stretch = current, time - max(stretch.start, wavered) >= Self.rest { current?.settled = true }
        } else {
            wavered = time
            follow(look, small: (off ?? .max) <= Self.pointer, step: moved)
        }
        if current != nil, current?.held == nil {
            if isCut(moved) || time - current!.start >= Self.coverage {
                close(at: time, exit: moved)
                var next = Stretch(start: time, best: look, continued: !isCut(moved), entry: moved)
                next.cut = isCut(moved)
                current = next
            } else {
                current!.motion = (current!.motion * current!.frames + moved) / (current!.frames + 1)
                current!.frames += 1
            }
        } else if off == 0, let held = current, Double(busy) > 0.05 * Double(ScreenSignature.tileCount), time - held.start >= Self.coverage {
            // Something keeps moving in a screen that's otherwise still, and may have become something else by now.
            close(at: time, exit: 0)
            decide(next: nil)
            current = Stretch(start: time, held: held.held, best: look, change: held.change, continued: true)
        }
    }

    /// The video can't be read from `time` on, and may go on later. What kept moving until then says nothing about after.
    mutating func interrupt(at time: Double) {
        end(at: time)
        forget()
        secondAgo = nil
        previous = nil
        wide = 0
        pace = 0
        brokeAt = time
    }

    /// Everything's been seen. The picks, in time order, no more than `limit`.
    mutating func finish(at time: Double) -> [Pick] {
        let final = last
        end(at: time)
        // A clip too short for anything to settle still gets its picture, but not for a part that couldn't be read.
        if picks.isEmpty, let final { add(Stretch(start: brokeAt.isFinite ? final.at : 0, end: time, best: final), .scene) }
        return Self.trim(picks, over: duration, limit: limit)
    }

    // MARK: Stretches

    /// A frame that's mostly new, and stands out from how much was moving anyway: a shaky camera isn't a cut a second.
    private func isCut(_ step: Double) -> Bool { step >= Self.cut && step >= 3 * pace }

    private mutating func end(at time: Double) {
        holdIfSettled(at: time)
        // A held look that something had begun to replace was last seen when that began.
        let gone = pending.flatMap { $0.small || current?.held == nil ? nil : $0.since }
        close(at: gone ?? time, exit: 1)
        decide(next: nil)
        keepSkipped()
        pending = nil
        last = nil
    }

    /// The current look is gone, or at least covered: watches the new one until it holds, or has moved for too long to.
    private mutating func follow(_ look: Look, small: Bool, step: Double) {
        if var waiting = pending, waiting.small == small, !isCut(step) {
            if Self.differing(waiting.anchor.signature, look.signature, in: still) > (small ? 0 : Self.pointer) {
                // The anchor didn't hold, so it's part of the movement. Later frames can be the start of the next look.
                current?.pass(waiting.anchor)
                if waiting.anchor.signature.sharpness > waiting.sharpest.signature.sharpness { waiting.sharpest = waiting.anchor }
                if !small, current == nil || current?.held != nil, look.at - waiting.since > Self.rest {
                    close(at: waiting.since, exit: waiting.entry)
                    current = Stretch(start: waiting.since, best: waiting.sharpest, entry: waiting.entry)
                    current?.cut = waiting.cut
                }
                waiting.anchor = look
                waiting.moves += 1
            }
            waiting.latest = look
            pending = waiting
        } else {
            pending = Pending(anchor: look, latest: look, since: look.at, sharpest: look, small: small, entry: step, cut: isCut(step))
        }
    }

    /// A new look held: the current stretch ends where it was last seen, and this one starts.
    private mutating func holdIfSettled(at time: Double) {
        guard let look = pending, time - look.anchor.at >= (look.small ? Self.rest : Self.settle) else { return }
        // The latest frame of it: the first can still have the last of a fade on it.
        let signature = look.latest.signature
        var tiles = (current ?? closed).map { Self.differingTiles($0.held ?? $0.best.signature, signature, in: still) }
        if current?.held != nil, busy >= 2 * Self.newScreen, let tiles, tiles.count <= 2 * Self.pointer,
           tiles.allSatisfy({ Self.isBesideBusy($0, in: still) }) {
            // A camera tile's quieter corners, not something new. A spinner is smaller, and what comes up beside it can matter.
            current?.held = signature
            pending = nil
            return
        }
        var start = jumpedAt >= look.since ? min(jumpedAt, look.anchor.at) : look.anchor.at
        if look.small, let tiles { start = tiles.map { changedAt[$0] }.filter { $0 >= look.since }.min() ?? start }
        // It can have been there for a while, with something moving in a corner that wasn't known to keep doing that yet.
        if let moving = current, moving.held == nil { start = max(moving.start, min(start, lastChange(since: moving.start))) }
        var cut = false
        // A held look ends when it was last seen, a moving one when this began.
        close(at: look.small || current?.held == nil ? start : look.since, exit: 1)
        // Closing it can have given it another frame to be known by: its sharpest was already this look.
        if let moving = closed, moving.held == nil { tiles = Self.differingTiles(moving.best.signature, signature, in: still) }
        if let moving = closed, moving.held == nil,
           moving.end - moving.start < Self.settle || Self.differing(moving.best.signature, signature, in: still) <= Self.pointer {
            // No more than the cut to it, or the same but for what kept moving, such as someone in a corner: it was this
            // look all along.
            start = moving.start
            cut = moving.cut
            closed = nil
            tiles = before(start).map { Self.differingTiles(picks[$0].look, signature, in: still) }
        }
        let all = tiles?.count ?? ScreenSignature.tileCount
        let fresh = tiles?.count { (history[$0] & ~wide).nonzeroBitCount < 6 } ?? all
        var next = Stretch(start: start, held: signature, best: look.latest)
        next.cut = look.cut || cut
        next.change = look.small && Self.isPointer(tiles ?? []) ? 0 : all < Self.overlay ? fresh : all
        next.overlay = all < Self.overlay && fresh == 0
        next.settled = look.small || jumpedAt >= look.since
        next.clean = look.moves == 0 || look.moves == 1 && jumpedAt == look.anchor.at
        decide(next: next)
        current = next
        pending = nil
    }

    /// The pick that was showing until moments before `time`.
    private func before(_ time: Double) -> Int? {
        previous.flatMap { id in picks.firstIndex { $0.id == id } }.flatMap { time - (picks[$0].spans.last?.end ?? 0) < Self.gap ? $0 : nil }
    }

    private mutating func close(at time: Double, exit: Double) {
        guard var stretch = current else { return }
        if closed != nil { decide(next: stretch) }
        stretch.end = max(time, stretch.start)
        // Movement can run on into the next look before that's known to be one.
        if stretch.best.at >= stretch.end { stretch.best = stretch.first }
        stretch.exit = exit
        stretch.still = still
        // What moved says nothing, but what stayed put behind it does.
        if stretch.held == nil { for tile in still.indices where changedAt[tile] > stretch.start && changedAt[tile] < stretch.end { stretch.still[tile] = 0 } }
        closed = stretch
        current = nil
    }

    /// Whether the stretch that ended was worth a picture, now that it's known what followed.
    private mutating func decide(next: Stretch?) {
        guard let stretch = closed else { return }
        closed = nil
        let length = stretch.end - stretch.start
        // What came before belongs to another shot, not to this one.
        if stretch.cut { keepSkipped() }
        let worthIt: Bool
        if stretch.held == nil {
            // Between two cuts it's a shot; otherwise it's on the way from one look to the next.
            let shot = min(stretch.entry, stretch.exit) >= max(Self.cut, 3 * stretch.motion)
            worthIt = length >= (shot ? 0.4 : Self.brief)
        } else if stretch.overlay {
            worthIt = false
        } else if length < Self.rest {
            let cameBack = next?.held.map { look in picks.contains { Self.differing($0.look, look, in: still) <= Self.pointer } } ?? false
            // What follows can be the same screen with someone moving in it: then it was on for longer than this.
            let goesOn = next.map { Self.differing($0.held ?? $0.best.signature, stretch.best.signature, in: still) < Self.newScreen } ?? false
            worthIt = cameBack || stretch.change >= Self.newScreen && (stretch.clean || stretch.settled && goesOn)
        } else {
            worthIt = stretch.settled || stretch.change >= Self.newScreen
        }
        guard worthIt else {
            // Still the screen before, a letter further on or with someone moving in it.
            if let before = before(stretch.start),
               Self.differing(picks[before].look, stretch.best.signature, in: stretch.still) < Self.newScreen {
                extend(before, Span(start: stretch.start, end: stretch.end))
                skipped = nil
                return
            }
            var run = skipped ?? stretch
            run.consider(stretch.best)
            run.held = nil
            run.end = stretch.end
            run.still = stretch.still
            skipped = run
            if run.end - run.start >= Self.coverage { keepSkipped() }
            return
        }
        // Typing and animations end in the look they were leading up to.
        skipped = nil
        add(stretch, stretch.continued ? .coverage : stretch.change < Self.newScreen ? .change : .scene)
    }

    /// None of it was worth a picture by itself, but a long run of it is.
    private mutating func keepSkipped() {
        if let run = skipped, run.end - run.start >= Self.brief { add(run, .coverage) }
        skipped = nil
    }

    private mutating func add(_ stretch: Stretch, _ reason: RecordingMoment.Reason) {
        let look = stretch.best.signature, span = Span(start: stretch.start, end: stretch.end)
        let still = stretch.still.isEmpty ? self.still : stretch.still
        var same: (index: Int, distance: Int)?
        for (index, pick) in picks.enumerated() {
            // Around movement, near enough is the same. A still screen that's only alike can say something else, which
            // reading it will tell, and one that text rolled by to get to isn't what rolled by.
            let moving = stretch.held == nil
            let distance: Int
            if pick.within.start < brokeAt {
                // Across an unread gap neither motion mask can tell us what stayed the same.
                distance = Self.differing(pick.look, look, in: Self.allTiles)
                guard distance == 0 else { continue }
            } else {
                distance = Self.differing(pick.look, look, in: moving && !pick.moving ? pick.still : still,
                                          and: moving == pick.moving ? pick.still : nil)
            }
            guard distance <= (moving && pick.moving ? Self.pointer : 0), distance < same?.distance ?? .max,
                  Self.differingBlocks(pick.look, look) <= Self.alike else { continue }
            same = (index, distance)
        }
        if let same {
            extend(same.index, span)
            previous = picks[same.index].id
            return
        }
        var pick = Pick(id: nextID, at: stretch.best.at, within: span, spans: [span], reason: reason, change: stretch.change,
                        moving: stretch.held == nil, look: look, still: still)
        if pick.moving || still.count(where: { $0 == 0 }) >= 2 * Self.newScreen {
            pick.like = picks.first { other in
                guard other.within.start >= brokeAt, other.like == nil, Self.differingBlocks(other.look, look) <= Self.alike else { return false }
                let tiles = Self.differingTiles(other.look, look, in: still)
                return tiles.count <= Self.pointer || tiles.allSatisfy { Self.isBesideBusy($0, in: still) }
            }?.id
        }
        // Not only the one just before: a message can have covered it for a moment.
        for index in picks.indices.suffix(4) where !pick.moving && picks[index].within.start >= brokeAt && Self.adds(look, to: picks[index].look, in: still) {
            pick.carried = max(pick.carried, picks[index].worth)
            picks[index].addedTo = true
        }
        picks.append(pick)
        previous = nextID
        nextID += 1
        // A long busy video would otherwise hold on to a signature for every second of it.
        if picks.count > limit * 4 { picks = Self.trim(picks, over: duration, limit: limit * 3) }
    }

    private mutating func extend(_ index: Int, _ span: Span) { Self.add(span, to: &picks[index].spans) }

    /// Adds a visit, or makes the ones it touches one.
    static func add(_ span: Span, to spans: inout [Span]) {
        let touching = spans.filter { span.start <= $0.end && span.end >= $0.start } + [span]
        spans.removeAll { touching.contains($0) }
        spans.append(Span(start: touching.map(\.start).min()!, end: touching.map(\.end).max()!))
        spans.sort { $0.start < $1.start }
    }

    /// Whether everything that's new in `look` is something, most likely text, where `before` had nothing.
    private static func adds(_ look: ScreenSignature, to before: ScreenSignature, in still: [UInt8]) -> Bool {
        let tiles = differingTiles(before, look, in: still)
        return tiles.count > pointer && tiles.count { before.spread[$0] >= 4 } * 20 <= tiles.count && tiles.count { look.spread[$0] >= 4 } * 2 >= tiles.count
    }

    /// Two small spots and nothing else: most likely where the pointer was and where it went.
    private static func isPointer(_ tiles: [Int]) -> Bool {
        let columns = ScreenSignature.columns
        var spots: [[Int]] = []
        for tile in tiles {
            let near = spots.filter { $0.contains { abs($0 / columns - tile / columns) <= 2 && abs($0 % columns - tile % columns) <= 2 } }
            spots.removeAll { near.contains($0) }
            spots.append(near.flatMap(\.self) + [tile])
        }
        return spots.count == 2
    }

    // MARK: Budget

    /// The `limit` picks `spread` chooses. The time of one that's dropped goes to the one it was most likely the same as.
    static func trim(_ picks: [Pick], over duration: Double, limit: Int) -> [Pick] {
        let chosen = spread(picks, over: duration, limit: limit), ids = Set(chosen.map(\.id))
        return picks.filter { !ids.contains($0.id) }.sorted { $0.at < $1.at }.reduce(into: chosen) { chosen, pick in
            var same = chosen.firstIndex { $0.id == pick.like }
            // No more than a pointer's move from the one before, it was that one, going on.
            if same == nil, pick.change <= pointer, let before = chosen.lastIndex(where: { $0.at < pick.at }),
               let end = chosen[before].spans.last?.end, abs(pick.within.start - end) < 0.1 { same = before }
            if let same { for span in pick.spans { add(span, to: &chosen[same].spans) } }
        }
    }

    /// At most `limit` picks: the best of every part of the video first, then the second best of every part, and so on,
    /// so a busy stretch only gets what the quiet ones leave. Those that add next to nothing wait until all others have
    /// a place, wherever they are.
    static func spread(_ picks: [Pick], over duration: Double, limit: Int) -> [Pick] {
        guard picks.count > limit else { return picks.sorted { $0.at < $1.at } }
        let parts = max(1, limit / 3)
        let grouped = Dictionary(grouping: picks) { min(parts - 1, Int($0.at / max(duration, 0.001) * Double(parts))) }
        let ranked = grouped.flatMap { part, picks in
            // Between equals, parts take turns all over the video, not from its start: the places can run out halfway.
            let turn = (Double(part) * 0.618).truncatingRemainder(dividingBy: 1)
            return picks.sorted { ($1.worth, $0.at) < ($0.worth, $1.at) }.enumerated().map { (pick: $1, order: ($1.worth < 1 ? 1 : 0, $0, -$1.worth, turn)) }
        }
        return ranked.sorted { $0.order < $1.order }.prefix(limit).map(\.pick).sorted { $0.at < $1.at }
    }

    // MARK: Comparing

    /// Notes which tiles changed since the frame before. Returns how much of the frame looks different, from 0 to 1.
    private mutating func mark(_ a: ScreenSignature, _ b: ScreenSignature, at time: Double) -> Double {
        let now = Int(time)
        if now != second {
            if let secondAgo { for tile in Self.differingTiles(secondAgo, a, in: nil) { history[tile] |= 1 } }
            secondAgo = b
            if history.count(where: { $0 & 1 == 1 }) > ScreenSignature.tileCount / 5 { wide |= 1 }
            let passed = UInt64(min(64, max(0, now - second)))
            for tile in history.indices { history[tile] <<= passed }
            wide <<= passed
            second = now
            updateBusy()
        }
        let changed = Self.differingTiles(a, b, in: nil)
        for tile in changed {
            history[tile] |= 1
            changedAt[tile] = time
        }
        guard !changed.isEmpty else {
            settleHistory(at: time)
            return 0
        }
        if changed.count > ScreenSignature.tileCount / 50 { movedAt = time } else { settleHistory(at: time) }
        if changed.count > Self.pointer, Self.differing(a, b, in: still, by: 20) > Self.pointer { jumpedAt = time }
        return changed.count > ScreenSignature.tileCount / 10 ? Self.differingBlocks(a, b) : 0
    }

    /// When nearly all of it was moving and it stopped, what moved before says nothing about what will.
    private mutating func settleHistory(at time: Double) {
        guard Double(busy) > Self.motionFloor * Double(ScreenSignature.tileCount), time - movedAt >= 0.5 else { return }
        forget()
    }

    private mutating func forget() {
        for tile in history.indices { history[tile] = 0 }
        updateBusy()
    }

    private mutating func updateBusy() {
        let columns = ScreenSignature.columns, rows = ScreenSignature.rows
        for tile in still.indices { still[tile] = 1 }
        busy = 0
        for tile in history.indices where (history[tile] & 0xff).nonzeroBitCount >= 4 {
            let row = tile / columns, column = tile % columns
            for y in max(0, row - 2)...min(rows - 1, row + 2) {
                for x in max(0, column - 2)...min(columns - 1, column + 2) where still[y * columns + x] == 1 {
                    still[y * columns + x] = 0
                    busy += 1
                }
            }
        }
        // Most of the frame moving is no guide to what to leave out.
        if Double(busy) > Self.motionFloor * Double(ScreenSignature.tileCount) { for tile in still.indices { still[tile] = 1 } }
    }

    /// When more than a pointer's worth last changed, leaving out what changes all the time.
    private func lastChange(since start: Double) -> Double {
        let changes = still.indices.filter { still[$0] == 1 && changedAt[$0] > start }.map { changedAt[$0] }.sorted(by: >)
        return changes.count > Self.pointer ? changes[Self.pointer] : start
    }

    private static func isBesideBusy(_ tile: Int, in still: [UInt8]) -> Bool {
        let columns = ScreenSignature.columns, row = tile / columns, column = tile % columns
        return (max(0, row - beside)...min(ScreenSignature.rows - 1, row + beside)).contains { y in
            (max(0, column - beside)...min(columns - 1, column + beside)).contains { still[y * columns + $0] == 0 }
        }
    }

    /// A speaker can move a little beyond the area that was moving in the previous shot.
    static func sameShot(_ a: Pick, _ b: Pick) -> Bool {
        let mask = a.moving ? a.still : b.still
        var outside = 0
        for tile in differingTiles(a.look, b.look, in: mask) where !isBesideBusy(tile, in: mask) {
            outside += 1
            if outside > pointer { return false }
        }
        return true
    }

    /// How many tiles look different, of those that are 1 in both masks. `threshold` is far enough apart to be more
    /// than what compressing the same picture twice does to it.
    static func differing(_ a: ScreenSignature, _ b: ScreenSignature, in mask: [UInt8], and other: [UInt8]? = nil, by threshold: UInt8 = 8) -> Int {
        var count = 0
        compare(a, b, by: threshold) { tile, differs in count &+= Int(differs & mask[tile] & (other?[tile] ?? 1)) }
        return count
    }

    static func differingTiles(_ a: ScreenSignature, _ b: ScreenSignature, in mask: [UInt8]?) -> [Int] {
        var tiles: [Int] = []
        compare(a, b, by: 8) { tile, differs in if differs == 1, mask?[tile] != 0 { tiles.append(tile) } }
        return tiles
    }

    @inline(__always)
    private static func compare(_ a: ScreenSignature, _ b: ScreenSignature, by threshold: UInt8, _ each: (Int, UInt8) -> Void) {
        a.luma.withUnsafeBufferPointer { al in b.luma.withUnsafeBufferPointer { bl in
            a.spread.withUnsafeBufferPointer { asp in b.spread.withUnsafeBufferPointer { bs in
                a.blue.withUnsafeBufferPointer { ab in b.blue.withUnsafeBufferPointer { bb in
                    a.red.withUnsafeBufferPointer { ar in b.red.withUnsafeBufferPointer { br in
                        for tile in 0..<ScreenSignature.tileCount {
                            let light = max(al[tile], bl[tile]) &- min(al[tile], bl[tile])
                            let spread = max(asp[tile], bs[tile]) &- min(asp[tile], bs[tile])
                            let blue = max(ab[tile], bb[tile]) &- min(ab[tile], bb[tile])
                            let red = max(ar[tile], br[tile]) &- min(ar[tile], br[tile])
                            each(tile, max(light, max(blue, red)) > threshold || spread > threshold &+ threshold / 2 ? 1 : 0)
                        }
                    } }
                } }
            } }
        } }
    }

    /// The share of 4×4-tile blocks whose brightness or colour isn't the same: how different two pictures are at a
    /// glance, which a person shifting in their chair barely changes and a cut to another camera does.
    static func differingBlocks(_ a: ScreenSignature, _ b: ScreenSignature) -> Double {
        let columns = ScreenSignature.columns, block = 4
        var total = 0, differing = 0
        for top in stride(from: 0, to: ScreenSignature.rows, by: block) {
            for left in stride(from: 0, to: columns, by: block) {
                var light = 0, blue = 0, red = 0, count = 0
                for y in top..<min(top + block, ScreenSignature.rows) {
                    for tile in y * columns + left..<y * columns + min(left + block, columns) {
                        light += Int(a.luma[tile]) - Int(b.luma[tile])
                        blue += Int(a.blue[tile]) - Int(b.blue[tile])
                        red += Int(a.red[tile]) - Int(b.red[tile])
                        count += 1
                    }
                }
                total += 1
                if max(abs(light), abs(blue), abs(red)) > 12 * count { differing += 1 }
            }
        }
        return Double(differing) / Double(total)
    }
}

extension RecordingFrameSelector.Pick {
    /// Every time it showed, it was gone again within a few seconds.
    func isBrief(in duration: Double) -> Bool {
        reason != .coverage && spans.allSatisfy { $0.end - $0.start < RecordingFrameSelector.brief && $0.end < duration }
    }

    /// What it adds, to choose between picks of the same part of a video.
    var worth: Double {
        // Showing twice, it was a screen of its own.
        if addedTo, spans.count == 1 { return 0.25 }
        let size = min(1, Double(change) / Double(RecordingFrameSelector.newScreen))
        let own = switch reason {
        case .marked, .inspected: 4.0
        case .scene, .brief: 2 + size
        case .change: change == 0 ? 0.5 : change <= RecordingFrameSelector.pointer ? 0.75 : 1 + size
        case .coverage: 1.0
        }
        return max(like == nil ? own : min(own, 0.6), carried)
    }
}
