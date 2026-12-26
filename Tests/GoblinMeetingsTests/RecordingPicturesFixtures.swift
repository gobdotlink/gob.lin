import AVFoundation
import CoreText
import Foundation

/// A video drawn at test time from a script: which picture is on when, and what it says.
struct DrawnVideo {
    /// One stretch of the script. `screen` names what's on, the same for each visit to it.
    struct Scene {
        var until: Double
        var screen: String
        /// Words a kept picture of it has to show; empty when nothing on it matters but the look.
        var says: String = ""
        /// Missing it is a failure. Spinners, fades and flashes aren't worth a picture.
        var matters = true
        var draw: (Canvas, Double) -> Void
    }

    var width = 1280
    var height = 720
    var fps = 30.0
    var bitrate = 1_500_000
    var transform = CGAffineTransform.identity
    /// Writes a frame only when the scene changes, as some screen recorders do.
    var onlyChanges = false
    var scenes: [Scene]

    var duration: Double { scenes.last?.until ?? 0 }

    /// The scenes with where each starts.
    var timeline: [(start: Double, scene: Scene)] {
        scenes.indices.map { ($0 == 0 ? 0 : scenes[$0 - 1].until, scenes[$0]) }
    }

    func write(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate, AVVideoMaxKeyFrameIntervalKey: 120],
        ])
        input.transform = transform
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height, kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        for (start, scene) in timeline {
            let first = Int((start * fps).rounded(.up)), end = Int((scene.until * fps).rounded(.up))
            for frame in first..<(onlyChanges ? min(first + 1, end) : end) {
                while !input.isReadyForMoreMediaData {
                    guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                    try await Task.sleep(for: .milliseconds(2))
                }
                var made: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &made)
                let buffer = made!, time = Double(frame) / fps
                autoreleasepool {
                    CVPixelBufferLockBaseAddress(buffer, [])
                    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
                    let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
                    scene.draw(Canvas(context: context, width: Double(width), height: Double(height)), time - start)
                }
                guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps))) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: duration, preferredTimescale: 600))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }
}

/// Draws on a frame, measured from its top left on a 1280-wide page whatever size it is.
struct Canvas {
    let context: CGContext
    let width: Double
    let height: Double
    var scale: Double { width / 1280 }

    static func gray(_ white: Double) -> CGColor { CGColor(gray: white, alpha: 1) }

    func fill(_ color: CGColor, _ x: Double = 0, _ y: Double = 0, _ w: Double = 10_000, _ h: Double = 10_000) {
        context.setFillColor(color)
        context.fill(CGRect(x: x * scale, y: height - (y + h) * scale, width: w * scale, height: h * scale))
    }

    func oval(_ color: CGColor, _ x: Double, _ y: Double, _ w: Double, _ h: Double) {
        context.setFillColor(color)
        context.fillEllipse(in: CGRect(x: x * scale, y: height - (y + h) * scale, width: w * scale, height: h * scale))
    }

    func text(_ string: String, _ x: Double, _ y: Double, _ size: Double = 28, _ color: CGColor = gray(0.1)) {
        for (index, row) in string.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: String(row), attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, size * scale, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            ]))
            context.textPosition = CGPoint(x: x * scale, y: height - (y + size * (1 + Double(index) * 1.4)) * scale)
            CTLineDraw(line, context)
        }
    }

    /// The arrow, 12×19 points on a screen this wide.
    func pointer(_ x: Double, _ y: Double) {
        context.setFillColor(Self.gray(0))
        context.setStrokeColor(Self.gray(1))
        context.setLineWidth(1.5 * scale)
        let points = [(0.0, 0.0), (0, 17), (4, 13), (7, 19), (9, 18), (6, 12), (12, 12)]
        context.addLines(between: points.map { CGPoint(x: (x + $0.0) * scale, y: height - (y + $0.1) * scale) })
        context.closePath()
        context.drawPath(using: .fillStroke)
    }

    // MARK: Things to show

    enum Picker { case empty, listed, loading, unavailable, opened }

    /// A window that picks a folder to import, as the silent example has it.
    func picker(_ state: Picker, _ time: Double = 0) {
        fill(CGColor(red: 0.36, green: 0.45, blue: 0.6, alpha: 1))
        fill(Self.gray(0.97), 240, 90, 800, 540)
        fill(Self.gray(0.88), 240, 90, 800, 44)
        text("Import photos", 560, 98, 22)
        text("Choose a folder to import from", 290, 160)
        fill(CGColor(red: 0.2, green: 0.45, blue: 0.95, alpha: 1), 860, 560, 140, 44)
        text("Import", 890, 566, 24, Self.gray(1))
        switch state {
        case .empty: text("No folder selected", 290, 220, 22, Self.gray(0.5))
        case .listed: text("Holiday 2025\nIMG_0412.jpg\nIMG_0413.jpg\nIMG_0414.jpg\nIMG_0415.jpg", 290, 220, 22)
        case .loading:
            text("Holiday 2025", 290, 220, 22)
            for spoke in 0..<8 {
                let angle = Double(spoke) / 8 * 2 * .pi, bright = Double((spoke + Int(time * 10)) % 8) / 8
                oval(Self.gray(bright), 632 + cos(angle) * 24, 372 + sin(angle) * 24, 12, 12)
            }
        case .unavailable:
            text("Holiday 2025", 290, 220, 22)
            fill(Self.gray(1), 400, 280, 480, 160)
            fill(CGColor(red: 0.85, green: 0.2, blue: 0.15, alpha: 1), 400, 280, 480, 8)
            text("Folder unavailable", 440, 310, 32)
            text("The disk was disconnected.", 440, 370, 22)
        case .opened: text("Pictures 2024\nImported 128 photos", 290, 220, 22)
        }
    }

    func slide(_ title: String, _ points: [String]) {
        fill(Self.gray(0.98))
        fill(CGColor(red: 0.1, green: 0.2, blue: 0.4, alpha: 1), 0, 0, 1280, 14)
        text(title, 80, 70, 48)
        text(points.map { "•  " + $0 }.joined(separator: "\n"), 100, 200, 32)
        text("Quarterly review", 80, 670, 16, Self.gray(0.6))
    }

    /// Someone talking to a camera that doesn't move, in the part of the frame given.
    func person(_ who: Int, _ time: Double, _ x: Double = 0, _ y: Double = 0, _ size: Double = 1) {
        func rgb(_ red: Double, _ green: Double, _ blue: Double) -> CGColor { CGColor(red: red, green: green, blue: blue, alpha: 1) }
        context.saveGState()
        context.clip(to: CGRect(x: x * scale, y: height - (y + 720 * size) * scale, width: 1280 * size * scale, height: 720 * size * scale))
        fill(who == 0 ? rgb(0.35, 0.3, 0.25) : rgb(0.2, 0.32, 0.36), x, y, 1280 * size, 720 * size)
        for shelf in 0..<5 {
            let left = x + Double(shelf * 260 + who * 90) * size, height = (200 + Double(shelf % 3) * 60) * size
            fill(who == 0 ? rgb(0.55, 0.42, 0.3) : rgb(0.5, 0.55, 0.58), left, y + 60 * size, 120 * size, height)
        }
        // Heads drift, nod and talk, never quite the same way twice.
        let sway = (sin(time * 0.9) * 22 + sin(time * 2.3 + 1) * 9), nod = sin(time * 1.7) * 10
        let left = x + (who == 0 ? 470 : 560) * size, top = y + 170 * size
        oval(who == 0 ? rgb(0.15, 0.25, 0.5) : rgb(0.5, 0.15, 0.2), left + (sway * 0.5 - 110) * size, top + 330 * size, 500 * size, 500 * size)
        oval(who == 0 ? rgb(0.87, 0.7, 0.6) : rgb(0.55, 0.38, 0.3), left + sway * size, top + nod * size, 280 * size, 350 * size)
        let open = sin(time * 0.8) > 0.97 ? 4.0 : 18.0
        for eye in [70.0, 170.0] { oval(Self.gray(0.1), left + (sway * 1.3 + eye) * size, top + (nod + 130) * size, 30 * size, open * size) }
        oval(rgb(0.5, 0.15, 0.15), left + (sway * 1.2 + 100) * size, top + (nod + 240) * size, 80 * size, (12 + abs(sin(time * 9)) * 26) * size)
        context.restoreGState()
    }

    /// Walking through somewhere with a phone: everything slides, sways and shakes, and new things keep coming.
    func walk(_ time: Double) {
        let shake = sin(time * 11) * 6 + sin(time * 17.3) * 4, left = time * 90 + shake, up = sin(time * 6) * 12 + shake
        fill(CGColor(red: 0.55, green: 0.65, blue: 0.75, alpha: 1))
        fill(CGColor(red: 0.3, green: 0.32, blue: 0.3, alpha: 1), 0, 500 + up, 1280, 400)
        for house in Int(left / 220) - 1...Int(left / 220) + 7 {
            let seed = Double((house * 7919) % 97) / 97, tone = Double((house * 104_729) % 89) / 89
            let x = Double(house * 220) - left, tall = 180 + seed * 260
            fill(CGColor(red: 0.3 + tone * 0.5, green: 0.25 + seed * 0.5, blue: 0.3 + (1 - tone) * 0.4, alpha: 1), x, 500 - tall + up, 190, tall)
            for window in 0..<6 { fill(Self.gray(0.2 + seed * 0.7), x + 20 + Double(window % 3) * 55, 520 - tall + up + Double(window / 3) * 70, 34, 44) }
        }
    }
}

extension DrawnVideo {
    /// The silent example: a warning nobody reads out, between two visits to the same window.
    static func pickerScript(warning: ClosedRange<Double> = 9...11) -> DrawnVideo {
        DrawnVideo(scenes: [
            Scene(until: 4, screen: "form", says: "No folder selected") { canvas, _ in canvas.picker(.empty) },
            Scene(until: 8, screen: "listed", says: "IMG_0412.jpg") { canvas, _ in canvas.picker(.listed) },
            Scene(until: warning.lowerBound, screen: "spinner", matters: false) { canvas, time in canvas.picker(.loading, time) },
            Scene(until: warning.upperBound, screen: "warning", says: "Folder unavailable") { canvas, _ in canvas.picker(.unavailable) },
            Scene(until: 16, screen: "form", says: "No folder selected") { canvas, _ in canvas.picker(.empty) },
            Scene(until: 22, screen: "opened", says: "Imported 128 photos") { canvas, _ in canvas.picker(.opened) },
        ])
    }
}
