import AVFoundation
import Foundation
import ImageIO
import Testing
@testable import GoblinMeetings

private typealias Span = MeetingScreen.Span

/// Runs the whole scan over a drawn video. The folder with its pictures is only there during `check`.
private func scan(_ video: DrawnVideo, _ check: ([RecordingMoment], URL) async throws -> Void) async throws {
    let folder = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("video.mp4"), pictures = folder.appendingPathComponent("pictures")
    try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
    try await video.write(to: url)
    let progress = Reported()
    let facts = RecordingMediaFacts(duration: video.duration, hasAudio: false, hasVideo: true, width: video.width, height: video.height)
    let moments = try await RecordingPictures.scan(url, facts: facts, into: pictures, pause: { try Task.checkCancellation() },
                                                   progress: { progress.append($0 ?? -1) }, log: { _ in })
    #expect(moments.map(\.id) == Array(1...max(1, moments.count)))
    #expect(moments.map(\.at) == moments.map(\.at).sorted())
    #expect(try FileManager.default.contentsOfDirectory(atPath: pictures.path).sorted() == moments.map(\.file).sorted())
    #expect(progress.all == progress.all.sorted() && progress.all.allSatisfy { (0...1).contains($0) })
    try await check(moments, url)
}

private final class Reported: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    var all: [Double] { lock.withLock { values } }
    func append(_ value: Double) { lock.withLock { values.append(value) } }
}

private func near(_ a: Span, _ start: Double, _ end: Double) -> Bool { abs(a.start - start) < 0.1 && abs(a.end - end) < 0.1 }

// Each scan already uses concurrent decoders and OCR workers. Run one movie at a time on small CI hosts.
@Suite(.serialized) struct RecordingVideoTests {
    /// The release gate: a silent screen recording where an error shows for a moment and goes.
    @Test(arguments: [9...11, 9.3...10.3, 9.25...9.75])
    func aWarningNobodyReadsOutIsKept(_ shown: ClosedRange<Double>) async throws {
        var video = DrawnVideo.pickerScript(warning: shown)
        video.fps = 15
        try await scan(video) { moments, _ in
            #expect(moments.count <= 5)
            let form = try #require(moments.first { $0.text?.contains("No folder selected") == true })
            #expect(form.spans.count == 2 && near(form.spans[0], 0, 4) && near(form.spans[1], shown.upperBound, 16))
            let warning = try #require(moments.first { $0.text?.contains("Folder unavailable") == true })
            #expect(warning.reason == .brief && shown.contains(warning.at))
            #expect(warning.spans.count == 1 && near(warning.spans[0], shown.lowerBound, shown.upperBound))
            #expect(warning.text?.contains("The disk was disconnected") == true)
            #expect(moments.contains { $0.text?.contains("Imported 128 photos") == true && near($0.spans[0], 16, 22) })
        }
    }

    /// One number is a new picture. A pointer that moved to it and a clock that ticks aren't.
    @Test func aNumberThatChangesIsKeptAndAPointerIsNot() async throws {
        func board(_ orders: String) -> (Canvas, Double) -> Void {
            { canvas, time in
                canvas.fill(Canvas.gray(0.97))
                canvas.text("Orders today\nPaid\nShipped\nReturned", 80, 60, 32)
                canvas.text("\n1,204\n\(orders)\n17", 420, 60, 32)
                canvas.text(String(format: "10:41:%02d", Int(time)), 1100, 20, 20)
                canvas.pointer(time < 5 ? 300 + time * 60 : 600, time < 5 ? 500 : 380)
            }
        }
        let scenes: [DrawnVideo.Scene] = [.init(until: 10, screen: "before", draw: board("931")), .init(until: 20, screen: "after", draw: board("937"))]
        try await scan(DrawnVideo(fps: 10, scenes: scenes)) { moments, _ in
            #expect(moments.count == 2)
            #expect(moments.first?.text?.contains("931") == true)
            let after = try #require(moments.last)
            #expect(after.text?.contains("937") == true && near(after.spans[0], 10, 20))
        }
    }

    /// A phone's portrait video, smaller than a signature needs, with a frame only when something changes.
    @Test func aSmallTurnedVideoWithFewFramesComesOutUpright() async throws {
        let turned = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 180, ty: 0)
        let video = DrawnVideo(width: 240, height: 180, transform: turned, onlyChanges: true, scenes: [
            .init(until: 5, screen: "one") { canvas, _ in canvas.fill(Canvas.gray(0.9)); canvas.fill(Canvas.gray(0.1), 0, 0, 400, 400) },
            .init(until: 6, screen: "two") { canvas, _ in canvas.fill(Canvas.gray(0.2)); canvas.fill(Canvas.gray(0.8), 600, 300, 400, 400) },
            .init(until: 12, screen: "three") { canvas, _ in canvas.fill(Canvas.gray(0.5)); canvas.fill(Canvas.gray(0.95), 100, 500, 800, 200) },
        ])
        try await scan(video) { moments, url in
            #expect(moments.map { $0.spans.map(\.start) } == [[0], [5], [6]])
            #expect(moments.allSatisfy { $0.width == 180 && $0.height == 240 })
            // Taken again at other sizes and past the end: never larger than the video, always with its real time.
            let frames = try await RecordingPictures.frames(url, at: [5.5, 100], longSide: 120)
            #expect(frames.map(\.at) == [5, 6])
            #expect(frames.map(\.image.width) == [90, 90] && frames.map(\.image.height) == [120, 120])
            let folder = url.deletingLastPathComponent()
            let kept = try await RecordingPictures.capture(url, at: 5.2, reason: .marked, into: folder)
            #expect(kept.at == 5 && kept.reason == .marked && kept.text != nil)
            #expect(CGImageSourceCreateWithURL(folder.appendingPathComponent(kept.file) as CFURL, nil).map(CGImageSourceGetCount) == 1)
        }
    }

    @Test func cancellingStopsTheScanAndPausesAreAskedFor() async throws {
        let folder = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("video.mp4")
        try await DrawnVideo.pickerScript().write(to: url)
        let facts = RecordingMediaFacts(duration: 22, hasAudio: false, hasVideo: true, width: 1280, height: 720)
        await #expect(throws: CancellationError.self) {
            // As the worker does it: the pause is where a cancelled job stops.
            try await RecordingPictures.scan(url, facts: facts, into: folder, pause: { throw CancellationError() }, progress: { _ in }, log: { _ in })
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["video.mp4"])
    }
}

// MARK: - Choosing, on signatures made up tile by tile

/// Page `number`: the same tiles each time it shows. `level` darkens it, as a fade does; an `empty` one has nothing in it.
private func page(_ number: Int, level: Double = 1, empty: Bool = false, _ change: (Int, inout UInt8) -> Void = { _, _ in }) -> ScreenSignature {
    var spread = [UInt8](repeating: empty ? 2 : 8, count: ScreenSignature.tileCount)
    let tiles = (0..<ScreenSignature.tileCount).map { tile -> UInt8 in
        let block = tile / ScreenSignature.columns / 6 * 40 + tile % ScreenSignature.columns / 6
        let drawn = UInt8(Double(40 + block &* (7919 &+ number &* 26) % 200) * level)
        var light = drawn
        change(tile, &light)
        if light != drawn { spread[tile] = 8 }
        return light
    }
    let flat = [UInt8](repeating: 128, count: tiles.count)
    return ScreenSignature(luma: tiles, spread: spread, blue: flat, red: flat, width: 640, height: 360, sharpness: 1)
}

/// Shows `look(t)` `fps` times a second. Nothing on it can be read.
private func choose(_ duration: Double, fps: Double = 5, limit: Int = 100, _ look: (Double) -> ScreenSignature) -> [RecordingFrameSelector.Pick] {
    var selector = RecordingFrameSelector(duration: duration, limit: limit)
    for frame in 0..<Int(duration * fps) { selector.observe(look(Double(frame) / fps), at: Double(frame) / fps) }
    let found = selector.finish(at: duration).map {
        RecordingPictures.Found(pick: $0, file: URL(fileURLWithPath: "/"), at: $0.at, width: 1, height: 1, text: "")
    }
    return RecordingPictures.joined(RecordingPictures.distinct(found)).map(\.pick)
}

/// One after another: each goes through thousands of made-up frames without a break, and together they'd take every
/// thread the other tests share.
@Suite(.serialized) struct ChoosingPictures {
    @Test func fadesFlashesAndBlankFramesAreNotPictures() {
        let picks = choose(20, fps: 15) { time in
            switch time {
            case ..<5: page(1)
            case ..<6.5: page(1, level: max(0, 1 - (time - 5) / 0.75))
            case ..<8: page(2, level: min(1, (time - 6.5) / 1.4))
            case 12..<12.15: page(9)
            default: page(2)
            }
        }
        #expect(picks.count == 2)
        #expect(picks.allSatisfy { $0.at < 5 || $0.at >= 7.8 })
        #expect(picks.last?.spans.count == 1)
    }

    @Test func aDrawingCanChangeWithoutAnyText() {
        let picks = choose(24) { time in
            page(1) { tile, light in
                if (8..<16).contains(time), (30..<50).contains(tile % ScreenSignature.columns),
                   (20..<40).contains(tile / ScreenSignature.columns) { light = 10 }
            }
        }
        #expect(picks.count == 2)
        #expect(picks.first?.spans.count == 2)
        #expect(picks.last.map { near($0.within, 8, 16) } == true)
    }

    @Test func twoFacesTakingTurnsAreTwoPictures() {
        // Each shot is somewhere else, with a head that keeps moving in the middle of it.
        let picks = choose(48) { time in
            let shot = Int(time / 6) % 2
            return page(shot + 1) { tile, light in
                let x = Double(tile % ScreenSignature.columns) - 80 - sin(time * 2) * 6, y = Double(tile / ScreenSignature.columns) - 45 - sin(time * 3) * 3
                if x * x + y * y < 400 { light = UInt8(90 + Int(x + y + 60 + time * 10) % 50) }
            }
        }
        #expect(picks.count == 2)
        #expect(picks.allSatisfy { $0.spans.count == 4 })
    }

    @Test func aLongWalkIsCoveredEvenlyWithoutACutASecond() {
        let picks = choose(60) { time in
            page(0) { tile, light in
                let x = Double(tile % ScreenSignature.columns) + time * 12 + sin(time * 9) * 3
                light = UInt8(40 + (Int(x / 9) &* 7919 &+ tile / ScreenSignature.columns / 9 &* 31) % 200)
            }
        }
        #expect((4...8).contains(picks.count))
        #expect(zip(picks, picks.dropFirst()).allSatisfy { $1.at - $0.at < 25 })
    }

    @Test func aSlideWithSomeoneInItsCornerIsOnePicture() {
        // They drift so slowly that no two frames in a row differ, but a second's worth do.
        let picks = choose(60, fps: 10) { time in
            page((20..<40).contains(time) ? 2 : 1) { tile, light in
                let column = tile % ScreenSignature.columns
                if column >= 120, tile / ScreenSignature.columns >= 65 { light = UInt8(120 + 90 * sin(time * 0.7 + Double(column) / 5)) }
            }
        }
        #expect(picks.count == 2)
        #expect(picks.first?.spans.count == 2 && near(picks[0].spans[0], 0, 20) && near(picks[0].spans[1], 40, 60))
        #expect(picks.last?.spans.count == 1 && near(picks[picks.count - 1].spans[0], 20, 40))
    }

    @Test func whatComesUpBesideAClockRightAfterTheStartIsKept() {
        // The clock has been running for too short a time to be known for one when a box comes up, then another.
        var selector = RecordingFrameSelector(duration: 16, limit: 100)
        for time in stride(from: 0, to: 16, by: 1.0 / 30) {
            var look = page(1, empty: true) { tile, light in
                let column = tile % ScreenSignature.columns, row = tile / ScreenSignature.columns
                if (8..<48).contains(column), (6..<15).contains(row) { light = UInt8(20 + (Int(time * 30) &* 37 &+ column &* 11) % 200) }
                if (1.3..<6.3).contains(time), (13..<75).contains(column), (36..<74).contains(row) { light = 20 }
                if time >= 9, (80..<130).contains(column), (36..<74).contains(row) { light = 90 }
            }
            // A box has edges, so its picture is the sharper one.
            if (1.3..<6.3).contains(time) || time >= 9 { look.sharpness = 2 }
            selector.observe(look, at: time)
        }
        let picks = selector.finish(at: 16)
        #expect(picks.contains { near($0.spans[0], 1.3, 6.3) })
        #expect(picks.contains { near($0.spans[0], 9, 16) })
    }

    @Test func theFinishedScreenIsKeptBeforeTheStepsToIt() {
        // A line more every three seconds, and room for one picture.
        let picks = choose(30, limit: 1) { time in
            page(1, empty: true) { tile, light in
                let row = tile / ScreenSignature.columns, line = row / 10
                if row % 10 < 2, line < 8, Double(line) <= time / 3, tile % ScreenSignature.columns < 80 { light = 255 }
            }
        }
        #expect(picks.count == 1 && picks[0].spans.count == 1 && near(picks[0].spans[0], 21, 30))
    }

    @Test func aBusyStretchOnlyGetsWhatQuietOnesLeave() {
        // Three quiet minutes with three pages, then twenty seconds with a new one every half.
        let picks = choose(200, fps: 2, limit: 12) { $0 < 180 ? page(Int($0 / 60)) : page(Int($0 * 2)) }
        #expect(picks.count == 12)
        #expect(picks.prefix(3).map { $0.spans[0].start } == [0, 60, 120])
    }

    @Test func aPictureFromAfterAGapStartsWhereItIs() {
        // Neither side of the gap is on for long enough to settle.
        var selector = RecordingFrameSelector(duration: 6, limit: 100)
        selector.observe(page(1), at: 0)
        selector.interrupt(at: 0.1)
        selector.observe(page(2), at: 5)
        let picks = selector.finish(at: 5.1)
        #expect(picks.map(\.spans) == [[Span(start: 5, end: 5.1)]])
    }

    @Test func aNewValueAfterAGapIsKeptWhereItKeptMovingBefore() {
        func board(_ value: UInt8) -> ScreenSignature {
            page(1) { tile, light in if tile % ScreenSignature.columns >= 120, tile / ScreenSignature.columns >= 65 { light = value } }
        }
        let ticking = [board(90), board(200)]
        var selector = RecordingFrameSelector(duration: 14, limit: 100)
        for frame in 0..<100 { selector.observe(ticking[frame % 2], at: Double(frame) / 10) }
        selector.interrupt(at: 10)
        selector.observe(board(20), at: 12)
        let picks = selector.finish(at: 14)
        #expect(picks.contains { near($0.within, 0, 10) } && picks.contains { near($0.within, 12, 14) })

        var reversed = RecordingFrameSelector(duration: 13, limit: 100)
        reversed.observe(board(20), at: 0)
        reversed.interrupt(at: 2)
        for frame in 0..<100 { reversed.observe(ticking[frame % 2], at: 3 + Double(frame) / 10) }
        let recovered = reversed.finish(at: 13)
        #expect(recovered.contains { $0.within.start >= 3 })
        #expect(recovered.allSatisfy { $0.like == nil })
    }

    @Test func movingScreensAcrossAGapNeedAnExactMatch() {
        var selector = RecordingFrameSelector(duration: 5, limit: 10)
        for start in [0, 3] {
            if start == 3 { selector.interrupt(at: 2) }
            for frame in 0..<20 {
                let screen = page(1) { tile, light in
                    if tile < 8 { light = start == 0 ? 30 : 200 }
                    if tile % ScreenSignature.columns >= 120, tile / ScreenSignature.columns >= 65 { light = frame % 2 == 0 ? 100 : 180 }
                }
                selector.observe(screen, at: Double(start) + Double(frame) / 10)
            }
        }
        let picks = selector.finish(at: 5)
        #expect(picks.map(\.within.start) == [0, 3])
        let trimmed = RecordingFrameSelector.trim(picks, over: 5, limit: 1)
        #expect(trimmed.first?.spans.count == 1)
    }
}

@Test func movingADashboardCannotHideANewValue() {
    let picks = choose(10) { page($0 < 5 ? 1 : 2) }
    let pictures = picks.enumerated().map { index, pick in
        RecordingPictures.Found(pick: pick, file: URL(fileURLWithPath: "/"), at: pick.at, width: 1, height: 1,
                                text: String(repeating: "Orders ", count: 20) + (index == 0 ? "931" : "937"))
    }
    #expect(RecordingPictures.distinct(pictures).count == 2)
}

@Test func addingAVisitKeepsSpansWithAPositiveGapSeparate() {
    var spans = [Span(start: 0, end: 4)]
    RecordingFrameSelector.add(Span(start: 4.5, end: 6), to: &spans)
    #expect(spans.count == 2)
}

@Test func onlyWordsThatDifferMakeTwinsTwoPictures() {
    #expect(RecordingPictures.difference(RecordingPictures.words("Total 42 at 10:41"), RecordingPictures.words("Total 42 at 10:42")) == 0)
    #expect(RecordingPictures.difference(RecordingPictures.words("Total 42"), RecordingPictures.words("Total 43")) == 2)
    // The same word with a pointer over its end, or read a letter differently.
    #expect(RecordingPictures.difference(RecordingPictures.words("Save changes"), RecordingPictures.words("Sav chonges")) == 0)
    #expect(RecordingPictures.difference(RecordingPictures.words("Status: ready"), RecordingPictures.words("Status: failed")) == 2)
    // Stops counting one past the limit, and counts right up to it.
    let screens = ["ls missing semester 10", "ls mising semester 20 total", "cat hello.txt", ""].map(RecordingPictures.words)
    for a in screens {
        for b in screens {
            let whole = RecordingPictures.difference(a, b)
            for limit in 0...8 { #expect(RecordingPictures.difference(a, b, upTo: limit) == min(whole, limit + 1)) }
        }
    }
    #expect(RecordingPictures.difference(screens[0], screens[1]) == 3)
}
