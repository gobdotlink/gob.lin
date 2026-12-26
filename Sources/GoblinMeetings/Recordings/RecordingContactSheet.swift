import CoreGraphics
import CoreText
import Foundation
import ImageIO

/// Many pictures on one, in time order, so a model can look over a stretch of video at once. Each picture's ID and time
/// are drawn above it, never on it.
enum RecordingContactSheet {
    struct Grid: Sendable, Equatable {
        var columns: Int
        var rows: Int
        var count: Int { columns * rows }

        /// Each picture gets about 520 pixels across, enough to follow an interface.
        static let landscape = Grid(columns: 3, rows: 3)
        /// Upright pictures side by side, about 390 across; in threes they'd come out half that.
        static let portrait = Grid(columns: 4, rows: 2)

        static func fitting(_ pictures: [RecordingMoment]) -> Grid {
            pictures.filter { $0.height > $0.width }.count * 2 > pictures.count ? portrait : landscape
        }
    }

    /// Models are sent pictures this large at most (`NotesTools.images`), so a sheet drawn larger would only shrink.
    static let side: CGFloat = 1600
    private static let gutter: CGFloat = 10
    private static let labelHeight: CGFloat = 34

    /// Draws up to `grid.count` pictures, left to right and then down. One whose image can't be read keeps its place and
    /// says so.
    static func draw(_ pictures: [RecordingMoment], grid: Grid, imagesIn folder: URL) -> CGImage? {
        let shapes = pictures.map { CGFloat(max(1, $0.width)) / CGFloat(max(1, $0.height)) }.sorted()
        guard !shapes.isEmpty, pictures.count <= grid.count else { return nil }
        let rows = CGFloat((pictures.count + grid.columns - 1) / grid.columns)
        let tileWidth = (side - gutter * CGFloat(grid.columns + 1)) / CGFloat(grid.columns)
        // Every tile has the shape most pictures have; one of another shape is fitted inside, never cropped or stretched.
        let tallest = (side - gutter) / CGFloat(grid.rows) - gutter - labelHeight
        let tileHeight = min(tileWidth / shapes[shapes.count / 2], tallest)
        let height = (gutter + rows * (labelHeight + tileHeight + gutter)).rounded(.up)
        guard let context = CGContext(data: nil, width: Int(side), height: Int(height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(gray: 0.1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: height))
        context.interpolationQuality = .high
        for (index, picture) in pictures.enumerated() {
            let x = gutter + CGFloat(index % grid.columns) * (tileWidth + gutter)
            let top = height - gutter - CGFloat(index / grid.columns) * (labelHeight + tileHeight + gutter)
            write("F\(picture.id)   \(MeetingNotesPrompt.clock(picture.at))", at: CGPoint(x: x + 4, y: top - labelHeight + 9), in: context)
            let tile = CGRect(x: x, y: top - labelHeight - tileHeight, width: tileWidth, height: tileHeight)
            guard let image = thumbnail(folder.appendingPathComponent(picture.file), longSide: max(tileWidth, tileHeight)) else {
                write("no image", at: CGPoint(x: tile.midX - 50, y: tile.midY), in: context)
                continue
            }
            let scale = min(tile.width / CGFloat(image.width), tile.height / CGFloat(image.height))
            let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
            context.draw(image, in: CGRect(x: tile.midX - size.width / 2, y: tile.maxY - size.height, width: size.width, height: size.height))
        }
        return context.makeImage()
    }

    /// The sheet as a file. PNG: the runner makes the JPEG that's sent, and small text wouldn't survive two.
    static func write(_ sheet: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, sheet, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }

    private static func thumbnail(_ url: URL, longSide: CGFloat) -> CGImage? {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: Int(longSide.rounded(.up))] as CFDictionary
        return CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options) }
    }

    private static func write(_ text: String, at point: CGPoint, in context: CGContext) {
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, 24, nil) ?? CTFontCreateWithName("Helvetica-Bold" as CFString, 24, nil)
        let attributes = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(gray: 1, alpha: 1)] as CFDictionary
        guard let string = CFAttributedStringCreate(nil, text as CFString, attributes) else { return }
        context.textPosition = point
        CTLineDraw(CTLineCreateWithAttributedString(string), context)
    }
}
