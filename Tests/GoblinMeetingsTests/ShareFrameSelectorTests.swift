import Foundation
import Testing
@testable import GoblinMeetings

// Synthetic shares at one sample a second. Each frame is drawn as real 420f planes and read by
// `ScreenSignatureReader`, so the reader and the selector are tested together. The selector's frame is the sample's
// time, to see which sample was kept.

private typealias Decision = ShareFrameSelector<Double>.Decision

/// A frame `width`×`height` drawn by `pixel(x, y)` → (Y, Cb, Cr).
private func signature(_ width: Int = 320, _ height: Int = 180, _ pixel: (Int, Int) -> (UInt8, UInt8, UInt8)) -> ScreenSignature {
    var luma = [UInt8](repeating: 0, count: width * height)
    var chroma = [UInt8](repeating: 0, count: width * height / 2)
    for y in 0..<height {
        for x in 0..<width { luma[y * width + x] = pixel(x, y).0 }
    }
    for y in 0..<height / 2 {
        for x in 0..<width / 2 {
            let (_, blue, red) = pixel(x * 2, y * 2)
            chroma[y * width + x * 2] = blue
            chroma[y * width + x * 2 + 1] = red
        }
    }
    return luma.withUnsafeBufferPointer { luma in
        chroma.withUnsafeBufferPointer { chroma in
            ScreenSignatureReader().read(luma: luma.baseAddress!, lumaRowBytes: width, chroma: chroma.baseAddress!,
                                         chromaRowBytes: width, width: width, height: height)!
        }
    }
}

/// Written out for three numbers: it runs for every pixel, and an array and a closure per call are slow enough
/// unoptimized to hold up every other test on a small CI machine.
private func hash(_ a: Int, _ b: Int, _ c: Int) -> Int {
    var value = (17 * 31 &+ a &* 2_654_435_761) & 0x7fff_ffff
    value = (value &* 31 &+ b &* 2_654_435_761) & 0x7fff_ffff
    value = (value &* 31 &+ c &* 2_654_435_761) & 0x7fff_ffff
    return value >> 7
}

/// Page `page`: blocks of colour on a 37×21 grid laid out relative to the frame, so it scales with the window. The
/// page scrolls up by `scrolled` pixels.
private func page(_ page: Int, scrolled: Int = 0) -> (Int, Int, Int, Int) -> (UInt8, UInt8, UInt8) {
    { x, y, width, height in
        let column = x * 37 / width, row = (y + scrolled) * 21 / height
        let value = hash(page, column, row)
        return (UInt8(40 + value % 6 * 35), UInt8(108 + value / 6 % 5 * 10), UInt8(108 + value / 30 % 5 * 10))
    }
}

/// Noise in 4-pixel blocks that's different every `tick`: a camera tile or a playing video.
private func noise(_ tick: Int, _ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
    let value = hash(tick, x / 4, y / 4)
    return (UInt8(30 + value % 200), UInt8(100 + value / 200 % 56), UInt8(100 + value / 11_200 % 56))
}

private func draw(_ content: @escaping (Int, Int, Int, Int) -> (UInt8, UInt8, UInt8), _ width: Int = 320, _ height: Int = 180) -> ScreenSignature {
    signature(width, height) { content($0, $1, width, height) }
}

/// Runs one sample a second from t = 0 and finishes a second after the last. `decisions[t]` is what came of second t
/// (the last entry is `finish`).
private func run(_ samples: [ScreenSignature], keepNowAt marks: Set<Int> = []) -> [[Decision]] {
    var selector = ShareFrameSelector<Double>()
    var decisions: [[Decision]] = []
    for (second, sample) in samples.enumerated() {
        let time = Double(second)
        decisions.append(selector.observe(sample, at: time) { time })
        if marks.contains(second) { decisions[second] += selector.keepNow(at: time) { time } }
    }
    return decisions + [selector.finish(at: Double(samples.count))]
}

/// A kept screen as the recorder ends up with it: the sample its image is from, its spans (one carried on by a span
/// starting within two seconds of its end, as the recorder joins them), whether it's marked and how often its image
/// was written.
private struct Kept {
    var frame: Double
    var spans: [MeetingScreen.Span]
    var marked: Bool
    var writes = 1
}

private func kept(_ decisions: [[Decision]]) -> [Kept] {
    var screens: [Kept] = []
    for decision in decisions.joined() {
        switch decision {
        case .keep(let frame, _, let span, let marked):
            screens.append(Kept(frame: frame, spans: [span], marked: marked))
        case .extend(let index, let span, let marked):
            if let last = screens[index].spans.last, span.start <= last.end + 2 {
                screens[index].spans[screens[index].spans.count - 1].end = max(last.end, span.end)
            } else {
                screens[index].spans.append(span)
            }
            if marked { screens[index].marked = true }
        case .replace(let index, let frame, _):
            screens[index].frame = frame
            screens[index].writes += 1
        }
    }
    return screens
}

/// The second each screen was first kept.
private func keptAt(_ decisions: [[Decision]]) -> [Int] {
    decisions.indices.filter { second in
        decisions[second].contains { if case .keep = $0 { true } else { false } }
    }
}

private func repeated(_ signature: ScreenSignature, _ seconds: Int) -> [ScreenSignature] {
    Array(repeating: signature, count: seconds)
}

struct ShareFrameSelectorTests {
    @Test func aPageShownForThreeSecondsIsKept() {
        let a = draw(page(1)), b = draw(page(2)), c = draw(page(3))
        let decisions = run(repeated(a, 10) + repeated(b, 3) + repeated(c, 10))
        let screens = kept(decisions)
        #expect(screens.count == 3)
        // Each is kept on its third sample, before anything changes.
        #expect(keptAt(decisions) == [2, 12, 15])
        // B showed from 10 to 13 and was kept once it had held still for three samples.
        #expect(screens[1].spans == [MeetingScreen.Span(start: 10, end: 13)])
        #expect(screens[1].frame == 12)
    }

    @Test func aStillPageIsKeptAfterThreeSamplesWithoutWaitingForAChange() {
        let decisions = run(repeated(draw(page(1)), 3))
        #expect(keptAt(decisions) == [2])
        #expect(kept(decisions).first?.spans == [MeetingScreen.Span(start: 0, end: 3)])
    }

    @Test func aPageCaughtHalfDrawnForTwoSamplesIsNotKept() {
        // A tab switch that stalls: the new page on top, the old one below, for two samples, then the whole new page.
        let a = draw(page(1)), b = draw(page(2))
        let half = draw { x, y, width, height in (y < height / 2 ? page(2) : page(1))(x, y, width, height) }
        let screens = kept(run(repeated(a, 5) + repeated(half, 2) + repeated(b, 5)))
        #expect(screens.map { $0.spans[0].start } == [0, 7])
    }

    @Test func aPageShownForOneSampleIsTreatedAsATransition() {
        let a = draw(page(1)), b = draw(page(2)), c = draw(page(3))
        #expect(kept(run(repeated(a, 10) + [b] + repeated(c, 10))).count == 2)
    }

    @Test func scrollingKeepsThePlacesItStopsNotEveryStep() {
        var samples = repeated(draw(page(1)), 5)
        var offset = 0
        for _ in 0..<2 {
            for _ in 0..<5 {
                offset += 7
                samples.append(draw(page(1, scrolled: offset)))
            }
            samples += repeated(draw(page(1, scrolled: offset)), 5)
        }
        let screens = kept(run(samples))
        #expect(screens.count == 3)
        #expect(screens.map { $0.spans[0].start } == [0, 9, 19])
    }

    @Test func aScreenShownAgainAddsASpanInsteadOfAnImage() {
        let a = draw(page(1)), b = draw(page(2))
        let screens = kept(run(repeated(a, 6) + repeated(b, 6) + repeated(a, 6)))
        #expect(screens.count == 2)
        #expect(screens[0].spans == [MeetingScreen.Span(start: 0, end: 6), MeetingScreen.Span(start: 12, end: 18)])
        #expect(screens.map(\.writes) == [1, 1])
    }

    /// The call window: a camera strip down the right that never stops moving, beside the shared page.
    private func callWindow(_ content: @escaping (Int, Int, Int, Int) -> (UInt8, UInt8, UInt8), tick: Int) -> ScreenSignature {
        draw { x, y, width, height in x >= width * 88 / 100 ? noise(tick, x, y) : content(x, y, width, height) }
    }

    @Test func aMovingCameraStripNeitherKeepsTheFrameUnsettledNorTriggersPeriodicKeeps() {
        // Forty seconds of A, then forty of B, the strip moving throughout: one frame for each page and nothing else.
        let samples = (0..<80).map { second in callWindow(page(second < 40 ? 1 : 2), tick: second) }
        let screens = kept(run(samples))
        #expect(screens.count == 2)
        // The strip takes three samples to be learnt as moving, so A counts from then.
        #expect(screens.map(\.spans) == [[MeetingScreen.Span(start: 2, end: 40)], [MeetingScreen.Span(start: 40, end: 80)]])
        // Nor does it make the image be written again.
        #expect(screens.map(\.writes) == [1, 1])
    }

    @Test func aScreenShownAgainBesideAMovingCameraStripStillMatches() {
        let screens = kept(run((0..<30).map { second in callWindow(page(second / 10 % 2 + 1), tick: second) }))
        #expect(screens.count == 2)
        #expect(screens[0].spans.count == 2)
    }

    @Test func fullFrameVideoKeepsAFrameAboutEveryTwentyFiveSeconds() {
        // A still frame, 100 s of video, then the frame it paused on.
        let paused = draw { x, y, _, _ in noise(999, x, y) }
        let samples = repeated(draw(page(1)), 5) + (5..<105).map { tick in draw { x, y, _, _ in noise(tick, x, y) } } + repeated(paused, 5)
        let screens = kept(run(samples))
        let periodic = screens.filter { $0.spans.count == 1 && $0.spans[0].start == $0.spans[0].end }
        #expect(periodic.count == 3)
        for (earlier, later) in zip(periodic, periodic.dropFirst()) { #expect(later.frame - earlier.frame >= 25) }
        // The still frame before it, the periodic ones and the paused one.
        #expect(screens.count == 5)
        #expect(screens.last?.spans == [MeetingScreen.Span(start: 105, end: 110)])
    }

    @Test func blackFramesAreNeverKept() {
        let black = signature { _, _ in (0, 128, 128) }
        let a = draw(page(1))
        #expect(kept(run(repeated(black, 10))).isEmpty)
        let screens = kept(run(repeated(a, 5) + repeated(black, 3) + repeated(a, 5)))
        #expect(screens.count == 1)
        #expect(screens[0].spans.count == 1)
    }

    @Test func aResizedWindowShowingTheSamePageIsNotANewScreen() {
        let screens = kept(run(repeated(draw(page(1), 480, 270), 6) + repeated(draw(page(1), 400, 225), 6)))
        #expect(screens.count == 1)
        #expect(screens[0].spans == [MeetingScreen.Span(start: 0, end: 12)])
        // A different page at the new size is new.
        #expect(kept(run(repeated(draw(page(1), 480, 270), 6) + repeated(draw(page(2), 400, 225), 6))).count == 2)
    }

    @Test func markThisKeepsTheSettledScreenOrTheFrameMidChange() {
        let a = draw(page(1)), b = draw(page(2))
        // Settled on A: A, already kept, is marked.
        let settled = kept(run(repeated(a, 10) + repeated(b, 5), keepNowAt: [5]))
        #expect(settled.map(\.marked) == [true, false])
        #expect(settled.map(\.spans.count) == [1, 1])
        // Mid-change, on B's first sample: that very frame, marked.
        let moving = kept(run(repeated(a, 10) + repeated(b, 5), keepNowAt: [10]))
        #expect(moving.map(\.frame) == [2, 10])
        #expect(moving.map(\.marked) == [false, true])
    }

    /// Page 1 with the rectangle `xs`×`ys` painted bright: an edited number, a clock digit, a status icon.
    private func painted(_ xs: Range<Int>, _ ys: Range<Int>, _ value: UInt8 = 230) -> ScreenSignature {
        draw { x, y, width, height in xs.contains(x) && ys.contains(y) ? (value, 128, 128) : page(1)(x, y, width, height) }
    }

    @Test func anEditedNumberReplacesTheKeptImageAndAnEditedRowIsANewScreen() {
        // The grid is 2 px a tile on a 320×180 frame: a 6×8 px number covers 12 tiles, a 100×12 px row 300.
        let table = draw(page(1)), number = painted(250..<256, 100..<108), row = painted(150..<250, 100..<112)
        let decisions = run(repeated(table, 5) + repeated(number, 5))
        // Kept before the edit, then the same screen's image replaced once the edit settled: no second screen.
        #expect(keptAt(decisions) == [2])
        #expect(kept(decisions).map(\.writes) == [2])
        #expect(kept(decisions).map(\.frame) == [7])
        // An edit that settles too soon after the image was written waits, and is still written on the way out.
        let soon = kept(run(repeated(table, 3) + repeated(number, 4)))
        #expect(soon.map(\.frame) == [5])
        #expect(soon.map(\.writes) == [2])
        #expect(kept(run(repeated(table, 5) + repeated(row, 5))).count == 2)
    }

    @Test func aSmallBlinkBeforeTheFirstKeepDoesNotStopThePageBeingKept() {
        // A status dot on for two seconds and off for two, from the moment the page appears.
        let off = draw(page(1)), on = painted(250..<256, 100..<108)
        let screens = kept(run((0..<20).map { second in second % 4 < 2 ? on : off }))
        #expect(screens.count == 1)
        #expect(screens.first?.spans == [MeetingScreen.Span(start: 0, end: 20)])
    }

    @Test func aRevisitOnlyAddsTimeAndDriftingFromItMakesANewScreen() {
        // A dashboard, another page, then the dashboard back with one panel changed (a revisit), then a second panel
        // changed too: each step is small, but together they're as far from the saved dashboard as a new screen.
        let panel = { (xs: [Range<Int>]) in
            draw { x, y, width, height in
                xs.contains { $0.contains(x) } && (20..<40).contains(y) ? (230, 128, 128) : page(1)(x, y, width, height)
            }
        }
        let dashboard = draw(page(1)), other = draw(page(2))
        let screens = kept(run(repeated(dashboard, 6) + repeated(other, 6) + repeated(panel([20..<40]), 6)
                               + repeated(panel([20..<40, 60..<80]), 6)))
        #expect(screens.count == 3)
        // The first showing's image is untouched; the revisit only added its span.
        #expect(screens[0].frame == 2)
        #expect(screens[0].writes == 1)
        #expect(screens[0].spans == [MeetingScreen.Span(start: 0, end: 6), MeetingScreen.Span(start: 12, end: 18)])
        #expect(screens[2].spans == [MeetingScreen.Span(start: 18, end: 24)])
    }

    @Test func markThisOnAnEditedRevisitKeepsTheEditAsAScreenOfItsOwn() {
        // A dashboard, another page, then the dashboard back with one panel changed (a revisit, below the new-screen
        // floor), marked once the edit has settled: the edit is kept as its own marked screen, and the first showing's
        // image stays as it was.
        let edited = draw { x, y, width, height in
            (20..<40).contains(x) && (20..<40).contains(y) ? (230, 128, 128) : page(1)(x, y, width, height)
        }
        let dashboard = draw(page(1)), other = draw(page(2))
        let screens = kept(run(repeated(dashboard, 6) + repeated(other, 6) + repeated(edited, 6), keepNowAt: [16]))
        #expect(screens.count == 3)
        #expect(screens[0].frame == 2 && screens[0].writes == 1 && !screens[0].marked)
        #expect(screens[2].frame == 16 && screens[2].marked)
    }

    @Test func anUneditedReturnGoesToTheUneditedScreenNotAMarkedEditedCopy() {
        // The dashboard, another page, the dashboard back with one panel edited and marked (kept as its own screen),
        // another page again, then the dashboard unedited: that last showing is the first screen's, not the edited copy's.
        let edited = draw { x, y, width, height in
            (20..<40).contains(x) && (20..<40).contains(y) ? (230, 128, 128) : page(1)(x, y, width, height)
        }
        let dashboard = draw(page(1)), other = draw(page(2))
        let screens = kept(run(repeated(dashboard, 6) + repeated(other, 6) + repeated(edited, 6) + repeated(other, 6)
                               + repeated(dashboard, 6), keepNowAt: [16]))
        #expect(screens.count == 3)
        #expect(screens[0].spans.last == MeetingScreen.Span(start: 24, end: 30))
        #expect(screens[2].spans.allSatisfy { $0.end <= 18 })
    }

    @Test func aSharperVersionOfTheSameScreenReplacesItsImage() {
        // A share that sharpens: the same page, then with fine detail too small to move any tile's numbers much.
        let soft = draw(page(1))
        let sharp = draw { x, y, width, height in
            let (luma, blue, red) = page(1)(x, y, width, height)
            return (UInt8(Int(luma) + ((x + y) % 2 == 0 ? 3 : -3)), blue, red)
        }
        #expect(sharp.sharpness > soft.sharpness * 1.05)
        let screens = kept(run(repeated(soft, 5) + repeated(sharp, 10)))
        #expect(screens.count == 1)
        #expect(screens.map(\.frame) == [5])
        #expect(screens.map(\.writes) == [2])
        // Going back to the softer one replaces nothing.
        #expect(kept(run(repeated(sharp, 5) + repeated(soft, 10))).map(\.writes) == [1])
    }

    @Test func aOneTileChangeEveryMinuteMakesNoNewScreens() {
        // A clock's minute digit in the corner of an otherwise still slide, for five minutes.
        let minutes = (0..<5).map { minute in painted(2..<4, 2..<4, UInt8(60 + minute * 40)) }
        let screens = kept(run((0..<300).map { second in minutes[second / 60] }))
        #expect(screens.count == 1)
        #expect(screens[0].spans.count == 1)
    }

    @Test func aBlinkingSpeakerHaloMakesNoNewScreens() {
        // A 2 px ring around a still avatar, on for five seconds and off for four, for a minute.
        let off = draw(page(1))
        let on = draw { x, y, width, height in
            let inRing = (98..<162).contains(x) && (58..<102).contains(y) && !((100..<160).contains(x) && (60..<100).contains(y))
            return inRing ? (220, 90, 160) : page(1)(x, y, width, height)
        }
        let screens = kept(run((0..<63).map { second in second % 9 < 5 ? on : off }))
        #expect(screens.count == 1)
        #expect(screens[0].spans.count == 1)
        // Rewritten no more than once every five seconds.
        #expect(screens[0].writes <= 1 + 63 / 5)
    }
}
