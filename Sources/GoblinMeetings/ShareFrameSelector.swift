import Accelerate
import Foundation

/// A frame of a shared screen boiled down to what's needed to tell whether it changed: brightness, its spread and
/// colour, per tile of a fixed grid laid over the frame, plus how sharp it is. The grid is the same for every frame
/// size, so a window that's only been resized lines up tile for tile with how it looked before.
public struct ScreenSignature: Sendable, Equatable {
    /// 160×90 tiles: 16 px square on a 2560×1440 frame, small enough that one changed number in a table moves a tile.
    public static let columns = 160
    public static let rows = 90
    public static var tileCount: Int { columns * rows }

    /// Per tile, row by row: mean brightness, its standard deviation, and mean Cb and Cr.
    public var luma: [UInt8]
    public var spread: [UInt8]
    public var blue: [UInt8]
    public var red: [UInt8]
    /// The frame's size in pixels.
    public var width: Int
    public var height: Int
    /// Mean squared difference between neighbouring pixels: higher is sharper. Only comparable at the same size.
    public var sharpness: Float

    public init(luma: [UInt8], spread: [UInt8], blue: [UInt8], red: [UInt8], width: Int, height: Int, sharpness: Float) {
        self.luma = luma
        self.spread = spread
        self.blue = blue
        self.red = red
        self.width = width
        self.height = height
        self.sharpness = sharpness
    }

    /// Nothing worth keeping: black (protected content, a minimized window) or one flat colour (a loading screen).
    public var isBlank: Bool {
        var dark = 0, lowest = UInt8.max, highest = UInt8.min, roughest = UInt8.min
        for tile in luma.indices {
            if luma[tile] < 16, spread[tile] < 4 { dark += 1 }
            lowest = min(lowest, luma[tile])
            highest = max(highest, luma[tile])
            roughest = max(roughest, spread[tile])
        }
        return dark * 1000 >= luma.count * 995 || (Int(highest) - Int(lowest) < 6 && roughest < 3)
    }

    var size: (Int, Int) { (width, height) }
}

/// Reduces `420f` frames (full-range Y plane plus interleaved half-size CbCr plane) to signatures with vDSP, reusing
/// its buffers from frame to frame. Not thread-safe: one per capture queue.
public final class ScreenSignatureReader {
    private var capacity = 0
    private var sums: UnsafeMutablePointer<Float>
    private var squares: UnsafeMutablePointer<Float>
    private var line: UnsafeMutablePointer<Float>
    private var previous: UnsafeMutablePointer<Float>
    private var difference: UnsafeMutablePointer<Float>
    private var colour: UnsafeMutablePointer<Float>
    private var colourLine: UnsafeMutablePointer<Float>

    public init() {
        sums = .allocate(capacity: 1)
        squares = .allocate(capacity: 1)
        line = .allocate(capacity: 1)
        previous = .allocate(capacity: 1)
        difference = .allocate(capacity: 1)
        colour = .allocate(capacity: 1)
        colourLine = .allocate(capacity: 1)
    }

    deinit {
        for buffer in [sums, squares, line, previous, difference, colour, colourLine] { buffer.deallocate() }
    }

    private func reserve(_ width: Int) {
        guard width > capacity else { return }
        for buffer in [sums, squares, line, previous, difference, colour, colourLine] { buffer.deallocate() }
        sums = .allocate(capacity: width)
        squares = .allocate(capacity: width)
        line = .allocate(capacity: width)
        previous = .allocate(capacity: width)
        difference = .allocate(capacity: width)
        colour = .allocate(capacity: width)
        colourLine = .allocate(capacity: width)
        capacity = width
    }

    /// `luma` and `chroma` point at the top-left of the area to read in each plane. Nil when the area is too small to
    /// tile (under 320×180 pixels).
    public func read(luma: UnsafePointer<UInt8>, lumaRowBytes: Int, chroma: UnsafePointer<UInt8>, chromaRowBytes: Int,
                     width: Int, height: Int) -> ScreenSignature? {
        let columns = ScreenSignature.columns, rows = ScreenSignature.rows
        guard width >= columns * 2, height >= rows * 2 else { return nil }
        reserve(width)
        let tiles = ScreenSignature.tileCount
        var means = [UInt8](repeating: 0, count: tiles), spreads = means, blues = means, reds = means
        let colourWidth = width / 2, colourHeight = height / 2
        let n = vDSP_Length(width), pairs = vDSP_Length(colourWidth * 2)
        var gradient: Float = 0

        for row in 0..<rows {
            // Brightness: add up the band's lines column by column, then each tile's run of columns.
            let top = row * height / rows, bottom = (row + 1) * height / rows
            vDSP_vclr(sums, 1, n)
            vDSP_vclr(squares, 1, n)
            for y in top..<bottom {
                vDSP_vfltu8(luma + y * lumaRowBytes, 1, line, 1, n)
                vDSP_vadd(line, 1, sums, 1, sums, 1, n)
                vDSP_vma(line, 1, line, 1, squares, 1, squares, 1, n)
                var energy: Float = 0
                vDSP_vsub(line, 1, line + 1, 1, difference, 1, n - 1)
                vDSP_svesq(difference, 1, &energy, n - 1)
                gradient += energy
                if y > 0 {
                    vDSP_vsub(previous, 1, line, 1, difference, 1, n)
                    vDSP_svesq(difference, 1, &energy, n)
                    gradient += energy
                }
                swap(&line, &previous)
            }
            // Colour, at half size: Cb and Cr alternate along each line.
            let colourTop = row * colourHeight / rows, colourBottom = (row + 1) * colourHeight / rows
            vDSP_vclr(colour, 1, pairs)
            for y in colourTop..<colourBottom {
                vDSP_vfltu8(chroma + y * chromaRowBytes, 1, colourLine, 1, pairs)
                vDSP_vadd(colourLine, 1, colour, 1, colour, 1, pairs)
            }
            for column in 0..<columns {
                let tile = row * columns + column
                let left = column * width / columns, right = (column + 1) * width / columns
                var sum: Float = 0, square: Float = 0
                vDSP_sve(sums + left, 1, &sum, vDSP_Length(right - left))
                vDSP_sve(squares + left, 1, &square, vDSP_Length(right - left))
                let count = Float((bottom - top) * (right - left))
                let mean = sum / count
                means[tile] = UInt8(clamping: Int(mean.rounded()))
                spreads[tile] = UInt8(clamping: Int(max(0, square / count - mean * mean).squareRoot().rounded()))

                let colourLeft = column * colourWidth / columns, colourRight = (column + 1) * colourWidth / columns
                var blue: Float = 0, red: Float = 0
                vDSP_sve(colour + colourLeft * 2, 2, &blue, vDSP_Length(colourRight - colourLeft))
                vDSP_sve(colour + colourLeft * 2 + 1, 2, &red, vDSP_Length(colourRight - colourLeft))
                let colourCount = Float((colourBottom - colourTop) * (colourRight - colourLeft))
                blues[tile] = UInt8(clamping: Int((blue / colourCount).rounded()))
                reds[tile] = UInt8(clamping: Int((red / colourCount).rounded()))
            }
        }
        return ScreenSignature(luma: means, spread: spreads, blue: blues, red: reds, width: width, height: height,
                               sharpness: gradient / Float(width * height))
    }
}

/// Decides which frames of a shared screen to keep, from one signature per sample (about one a second).
///
/// A screen is kept once it has looked the same for three samples, which skips transitions, pages caught half drawn
/// and the blur of a share that's still sharpening, so it's kept about three seconds after it lands. While it stays on,
/// a better version replaces its image: one clearly sharper, or one where a change smaller than `newScreenFraction` of
/// the frame (a clock ticking over, a speaker's halo, a mute icon, an edited number, a page finishing drawing) has
/// settled too. Replacements come at most every `replaceInterval`, and the latest is always given before the screen
/// is left, so the newest settled version is the one kept. Tiles that keep moving (camera tiles, a clock, a small
/// video) are left out of both "changed" and "settled". When most of the frame keeps moving (a video, a live demo), a
/// frame is kept at most every `motionKeepInterval`, plus the one it stops on. A screen that looks like one the same
/// sharer showed earlier adds a span to it instead of a new image, and only adds time: a revisit never replaces the
/// image, and drifting from it as far as a new screen makes one.
///
/// Pure: `Frame` is whatever the caller keeps a picture in, made only when it's kept.
public struct ShareFrameSelector<Frame> {
    public enum Decision {
        /// A screen not seen before: keep `frame` as a new image. Kept screens are numbered 0, 1, 2… in this order.
        case keep(Frame, ScreenSignature, MeetingScreen.Span, marked: Bool)
        /// Screen `index`, kept earlier, was showing again (or still) during the span.
        case extend(Int, MeetingScreen.Span, marked: Bool)
        /// Screen `index` is still showing and `frame` is a better version of it: replace its image.
        case replace(Int, Frame, ScreenSignature)
    }

    /// How far apart a tile's brightness, spread or colour must be between samples to count as changed.
    static var changeThreshold: Int { 4 }
    /// Samples a screen must look the same for before it's kept.
    static var settleSamples: Int { 3 }
    /// A tile that changed in at least this many of the last four samples is moving.
    static var movingSamples: Int { 3 }
    /// When moving tiles cover more than this share of the frame, it counts as continuous motion.
    static var motionFloor: Double { 0.4 }
    /// During continuous motion, keep a frame at most this often, in seconds.
    static var motionKeepInterval: Double { 25 }
    /// A screen's image is replaced at most this often, in seconds.
    static var replaceInterval: Double { 5 }
    /// A settled sample this much sharper than the version kept replaces it.
    static var sharperBy: Float { 1.05 }
    /// A change covering less than this share of the frame's tiles, moving ones aside, is the same screen updated;
    /// a kept screen matches when fewer of its tiles than this differ. One number for both, so no change falls between
    /// "too small to be new" and "too big to match" and gets lost.
    static var newScreenFraction: Double { 0.01 }
    static var newScreenTiles: Int { Int(Double(ScreenSignature.tileCount) * newScreenFraction) }
    /// At the same size, a tile differs from a kept screen's when it's further apart than this.
    static var matchThreshold: Int { 6 }
    /// At a different size, compared on 4×4-tile blocks: a block differs when brightness or colour is this far
    /// apart, and the screens match when no more than `resizedMatchFraction` of blocks differ.
    static var resizedMatchThreshold: Int { 12 }
    static var resizedMatchFraction: Double { 0.05 }

    /// Whose share is being watched; nil when not known.
    public var sharer: String?

    private var kept: [ScreenSignature] = []
    private var keptSharers: [String?] = []
    private var last: ScreenSignature?
    /// Per tile, whether it changed in each of the last four samples (bit 0 is the latest).
    private var history = [UInt8](repeating: 0, count: ScreenSignature.tileCount)
    private var changed = [Bool](repeating: false, count: ScreenSignature.tileCount)
    private var moving = [Bool](repeating: false, count: ScreenSignature.tileCount)
    private var movingFraction = 0.0
    /// The kept screen showing now, since `start`: `version` is its latest settled sample, `written` when its image
    /// was last given, and `pending` a better version not given yet. On a `revisit` the version stays the one saved.
    private var current: (index: Int, start: Double, version: ScreenSignature, written: Double, pending: Frame?, revisit: Bool)?
    /// The screen changed a little since `current.version`: take a new version once the change has settled.
    private var stale = false
    private var runStart = 0.0
    private var stillRun = 0
    private var motionStart: Double?
    private var lastCommit = -Double.infinity

    public init() {}

    /// How many screens have been kept.
    public var keptCount: Int { kept.count }

    public mutating func observe(_ signature: ScreenSignature, at time: Double, frame: () -> Frame) -> [Decision] {
        guard !signature.isBlank else { return [] }
        defer { last = signature }
        guard let previous = last else {
            runStart = time
            stillRun = 1
            return []
        }
        var changedTiles = 0, significant = 0
        if previous.size != signature.size {
            // Resized: new content until it settles at the new size. The moving tiles stay as they were.
            changedTiles = ScreenSignature.tileCount
            significant = changedTiles
        } else {
            for tile in 0..<ScreenSignature.tileCount {
                let differs = Self.difference(previous, signature, tile) > Self.changeThreshold
                changed[tile] = differs
                history[tile] = (history[tile] << 1 | (differs ? 1 : 0)) & 0b1111
                if differs { changedTiles += 1 }
            }
            updateMoving()
            for tile in 0..<ScreenSignature.tileCount where changed[tile] && !moving[tile] { significant += 1 }
        }

        let inMotion = movingFraction > Self.motionFloor
        var newScreen = significant >= Self.newScreenTiles || (inMotion && changedTiles > 0)
        // Small changes add up: drifting this far from the kept version makes a new screen too.
        if !newScreen, significant > 0, let current, current.version.size == signature.size,
           Self.differingTiles(current.version, signature, ignoring: moving) >= Self.newScreenTiles {
            newScreen = true
        }
        var decisions: [Decision] = []
        if newScreen {
            decisions += leave(at: time)
            runStart = time
            stillRun = 1
            if inMotion {
                let since = max(motionStart ?? time, lastCommit)
                if motionStart == nil { motionStart = time }
                if time - since >= Self.motionKeepInterval {
                    decisions.append(commit(frame(), signature, start: time, end: time).decision)
                }
            }
        } else {
            if significant > 0, current != nil {
                // The same screen, a little changed: it has to settle again before it's taken. Before it's first kept a
                // small change doesn't restart the count, or a blinking icon would keep it from ever being kept.
                stillRun = 1
                stale = true
            } else {
                stillRun += 1
            }
            if !inMotion {
                motionStart = nil
                if stillRun >= Self.settleSamples {
                    if current == nil {
                        let (decision, index) = commit(frame(), signature, start: runStart, end: time)
                        decisions.append(decision)
                        // A screen shown before only adds time: its saved image stays, and drifting from it as far
                        // as a new screen makes one.
                        if case .extend = decision {
                            current = (index, runStart, kept[index], time, nil, true)
                        } else {
                            current = (index, runStart, signature, time, nil, false)
                        }
                    } else if let showing = current, !showing.revisit,
                              stale || signature.size == showing.version.size
                                && signature.sharpness > showing.version.sharpness * Self.sharperBy
                                && (signature.size != kept[showing.index].size
                                    || signature.sharpness > kept[showing.index].sharpness * Self.sharperBy) {
                        current?.version = signature
                        current?.pending = frame()
                        stale = false
                    }
                }
            }
            if let current, current.pending != nil, time - current.written >= Self.replaceInterval {
                decisions += flush(at: time)
            }
        }
        return decisions
    }

    /// Mark This: marks what's showing now. When a kept screen is on that's it, at its latest version; mid-change
    /// it's `frame`, the latest sample.
    public mutating func keepNow(at time: Double, frame: () -> Frame) -> [Decision] {
        guard let last else { return [] }
        if let current {
            guard current.revisit else {
                return flush(at: time) + [.extend(current.index, span(current.start, time), marked: true)]
            }
            // On a revisit the saved image is the earlier showing's and never changes, so Mark This keeps what's on
            // screen now as a screen of its own: an edit made since isn't lost, at the cost of a near-duplicate at most.
            let decisions = flush(at: time) + [.extend(current.index, span(current.start, time), marked: false)]
            kept.append(last)
            keptSharers.append(sharer)
            lastCommit = time
            self.current = (kept.count - 1, time, last, time, nil, false)
            stale = false
            return decisions + [.keep(frame(), last, span(time, time), marked: true)]
        }
        return [commit(frame(), last, start: time, end: time, marked: true).decision]
    }

    /// Ends the current screen and forgets it, for when watching stops or moves to something else. Screens kept so
    /// far are still matched against.
    public mutating func finish(at time: Double) -> [Decision] {
        let decisions = leave(at: time)
        last = nil
        stillRun = 0
        motionStart = nil
        history = [UInt8](repeating: 0, count: ScreenSignature.tileCount)
        moving = [Bool](repeating: false, count: ScreenSignature.tileCount)
        movingFraction = 0
        return decisions
    }

    /// The current screen is going: its latest version, then its span up to `time`.
    private mutating func leave(at time: Double) -> [Decision] {
        guard let current else { return [] }
        let decisions = flush(at: time) + [.extend(current.index, span(current.start, time), marked: false)]
        self.current = nil
        stale = false
        return decisions
    }

    /// Gives the current screen's pending version, if any.
    private mutating func flush(at time: Double) -> [Decision] {
        guard let current, let frame = current.pending else { return [] }
        kept[current.index] = current.version
        self.current?.pending = nil
        self.current?.written = time
        return [.replace(current.index, frame, current.version)]
    }

    private func span(_ start: Double, _ end: Double) -> MeetingScreen.Span {
        MeetingScreen.Span(start: start, end: max(end, start))
    }

    private mutating func commit(_ frame: Frame, _ signature: ScreenSignature, start: Double, end: Double,
                                 marked: Bool = false) -> (decision: Decision, index: Int) {
        lastCommit = end
        // Moving tiles are left out of the comparison, unless they're most of the frame and so no guide at all.
        let ignored = movingFraction > Self.motionFloor ? nil : moving
        let sharer = sharer
        // Of the screens it matches, the closest: a dashboard shown again unedited goes to its unedited screen, not to an
        // edited copy Mark This kept later. Same-size screens are compared tile by tile; among equals, the newest wins.
        let matching = kept.indices.reversed().filter { index in
            (keptSharers[index] == nil || sharer == nil || keptSharers[index] == sharer)
                && Self.matches(kept[index], signature, ignoring: ignored)
        }
        if let index = matching.min(by: { a, b in
            func distance(_ index: Int) -> Int {
                kept[index].size == signature.size ? Self.differingTiles(kept[index], signature, ignoring: ignored) : .max
            }
            return distance(a) < distance(b)
        }) {
            return (.extend(index, span(start, end), marked: marked), index)
        }
        kept.append(signature)
        keptSharers.append(sharer)
        return (.keep(frame, signature, span(start, end), marked: marked), kept.count - 1)
    }

    /// Moving: changed in `movingSamples` of the last four, spread to the eight neighbours so the edges of a camera
    /// tile or the digit beside a ticking one count too.
    private mutating func updateMoving() {
        let columns = ScreenSignature.columns, rows = ScreenSignature.rows
        for tile in 0..<ScreenSignature.tileCount { moving[tile] = false }
        var count = 0
        for row in 0..<rows {
            for column in 0..<columns where history[row * columns + column].nonzeroBitCount >= Self.movingSamples {
                for y in max(0, row - 1)...min(rows - 1, row + 1) {
                    for x in max(0, column - 1)...min(columns - 1, column + 1) where !moving[y * columns + x] {
                        moving[y * columns + x] = true
                        count += 1
                    }
                }
            }
        }
        movingFraction = Double(count) / Double(ScreenSignature.tileCount)
    }

    static func difference(_ a: ScreenSignature, _ b: ScreenSignature, _ tile: Int) -> Int {
        max(abs(Int(a.luma[tile]) - Int(b.luma[tile])), abs(Int(a.spread[tile]) - Int(b.spread[tile])),
            abs(Int(a.blue[tile]) - Int(b.blue[tile])), abs(Int(a.red[tile]) - Int(b.red[tile])))
    }

    static func differingTiles(_ a: ScreenSignature, _ b: ScreenSignature, ignoring moving: [Bool]?) -> Int {
        var count = 0
        for tile in 0..<ScreenSignature.tileCount where moving?[tile] != true && difference(a, b, tile) > matchThreshold {
            count += 1
        }
        return count
    }

    static func matches(_ a: ScreenSignature, _ b: ScreenSignature, ignoring moving: [Bool]?) -> Bool {
        if a.size == b.size {
            let compared = moving.map { $0.count { !$0 } } ?? ScreenSignature.tileCount
            return compared > 0 && differingTiles(a, b, ignoring: moving) < newScreenTiles
        }
        // Different sizes: tile edges fall on different pixels, so compare averages over 4×4 tiles, brightness and
        // colour only (the spread changes with scaling).
        let columns = ScreenSignature.columns, block = 4
        var compared = 0, differing = 0
        for top in stride(from: 0, to: ScreenSignature.rows, by: block) {
            for left in stride(from: 0, to: columns, by: block) {
                var sums = (0, 0, 0, 0, 0, 0), count = 0, skip = false
                for y in top..<min(top + block, ScreenSignature.rows) {
                    for x in left..<min(left + block, columns) {
                        let tile = y * columns + x
                        if moving?[tile] == true { skip = true }
                        count += 1
                        sums.0 += Int(a.luma[tile]); sums.1 += Int(b.luma[tile])
                        sums.2 += Int(a.blue[tile]); sums.3 += Int(b.blue[tile])
                        sums.4 += Int(a.red[tile]); sums.5 += Int(b.red[tile])
                    }
                }
                if skip { continue }
                compared += 1
                if max(abs(sums.0 - sums.1), abs(sums.2 - sums.3), abs(sums.4 - sums.5)) > resizedMatchThreshold * count {
                    differing += 1
                }
            }
        }
        return compared > 0 && Double(differing) <= Double(compared) * resizedMatchFraction
    }
}

extension ShareFrameSelector.Decision: Sendable where Frame: Sendable {}
