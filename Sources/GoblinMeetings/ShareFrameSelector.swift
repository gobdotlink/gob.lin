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
/// A screen is ready to keep once it has looked the same for three samples, which skips transitions, pages caught
/// half drawn and the blur of a share that's still sharpening. The latest such frame is held back, the sharpest of its samples, and kept when the
/// next change starts, on `finish`, or on `keepNow`. A change smaller than `newScreenFraction` of the frame (a clock
/// ticking over, a speaker's halo, a mute icon, an edited number) isn't a new screen: once the newer version has
/// settled too it replaces the held frame, so the newest settled version is the one kept. A held frame has always
/// settled, so `finish` never keeps one caught mid-change. Tiles that keep moving (camera tiles, a clock, a small video)
/// are left out of both "changed" and "settled". When most of the frame keeps moving (a video, a live demo), a frame
/// is kept at most every `motionKeepInterval`, plus the one it stops on. A screen that looks like one kept earlier
/// adds a span to it instead of a new image.
///
/// Pure: `Frame` is whatever the caller keeps a picture in, made only when it's held.
public struct ShareFrameSelector<Frame> {
    public enum Decision {
        /// A screen not seen before: keep `frame` as a new image. Kept screens are numbered 0, 1, 2… in this order.
        case keep(Frame, ScreenSignature, MeetingScreen.Span, marked: Bool)
        /// Screen `index`, kept earlier, was showing again (or still) during the span.
        case extend(Int, MeetingScreen.Span, marked: Bool)
    }

    /// How far apart a tile's brightness, spread or colour must be between samples to count as changed.
    static var changeThreshold: Int { 4 }
    /// Samples a screen must look the same for before it can be kept.
    static var settleSamples: Int { 3 }
    /// A tile that changed in at least this many of the last four samples is moving.
    static var movingSamples: Int { 3 }
    /// When moving tiles cover more than this share of the frame, it counts as continuous motion.
    static var motionFloor: Double { 0.4 }
    /// During continuous motion, keep a frame at most this often, in seconds.
    static var motionKeepInterval: Double { 25 }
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

    private var kept: [ScreenSignature] = []
    private var last: ScreenSignature?
    /// Per tile, whether it changed in each of the last four samples (bit 0 is the latest).
    private var history = [UInt8](repeating: 0, count: ScreenSignature.tileCount)
    private var changed = [Bool](repeating: false, count: ScreenSignature.tileCount)
    private var moving = [Bool](repeating: false, count: ScreenSignature.tileCount)
    private var movingFraction = 0.0
    private var held: (frame: Frame, signature: ScreenSignature, start: Double)?
    /// The screen changed a little since `held` was taken: replace it once the change has settled.
    private var heldStale = false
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
        // Small changes add up: drifting this far from the held frame makes a new screen too.
        if !newScreen, significant > 0, let held, held.signature.size == signature.size,
           Self.differingTiles(held.signature, signature, ignoring: moving) >= Self.newScreenTiles {
            newScreen = true
        }
        var decisions: [Decision] = []
        if newScreen {
            if let held {
                decisions.append(commit(held, end: time))
                self.held = nil
            }
            heldStale = false
            runStart = time
            stillRun = 1
            if inMotion {
                let since = max(motionStart ?? time, lastCommit)
                if motionStart == nil { motionStart = time }
                if time - since >= Self.motionKeepInterval {
                    decisions.append(commit((frame(), signature, time), end: time))
                }
            }
        } else {
            if significant > 0 {
                // The same screen, a little changed: it has to settle again before it's held.
                stillRun = 1
                heldStale = held != nil
            } else {
                stillRun += 1
            }
            if !inMotion {
                motionStart = nil
                if stillRun >= Self.settleSamples,
                   heldStale || held.map({ signature.sharpness > $0.signature.sharpness * 1.01 }) ?? true {
                    held = (frame(), signature, held?.start ?? runStart)
                    heldStale = false
                }
            }
        }
        return decisions
    }

    /// Mark This: keeps what's showing now, marked. When the screen has settled that's the held frame; mid-change
    /// it's `frame`, the latest sample.
    public mutating func keepNow(at time: Double, frame: () -> Frame) -> [Decision] {
        guard let last else { return [] }
        if let held {
            self.held = nil
            heldStale = false
            return [commit(held, end: time, marked: true)]
        }
        return [commit((frame(), last, time), end: time, marked: true)]
    }

    /// Keeps what's held and forgets the current screen, for when watching stops or moves to something else. Screens
    /// kept so far are still matched against.
    public mutating func finish(at time: Double) -> [Decision] {
        let decisions = held.map { [commit($0, end: time)] } ?? []
        last = nil
        held = nil
        heldStale = false
        stillRun = 0
        motionStart = nil
        history = [UInt8](repeating: 0, count: ScreenSignature.tileCount)
        moving = [Bool](repeating: false, count: ScreenSignature.tileCount)
        movingFraction = 0
        return decisions
    }

    private mutating func commit(_ candidate: (frame: Frame, signature: ScreenSignature, start: Double), end: Double,
                                 marked: Bool = false) -> Decision {
        lastCommit = end
        let span = MeetingScreen.Span(start: candidate.start, end: max(end, candidate.start))
        // Moving tiles are left out of the comparison, unless they're most of the frame and so no guide at all.
        let ignored = movingFraction > Self.motionFloor ? nil : moving
        if let index = kept.lastIndex(where: { Self.matches($0, candidate.signature, ignoring: ignored) }) {
            return .extend(index, span, marked: marked)
        }
        kept.append(candidate.signature)
        return .keep(candidate.frame, candidate.signature, span, marked: marked)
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
