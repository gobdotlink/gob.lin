import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import GoblinMeetings

@Suite struct RecordingSightsTests {
    /// Something big on a street, drawn when the test runs and saved as a kept picture.
    private func street(_ thing: String, wall: CGColor, _ id: Int, in folder: URL) throws -> RecordingMoment {
        let context = try #require(CGContext(data: nil, width: 1280, height: 720, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let canvas = Canvas(context: context, width: 1280, height: 720)
        canvas.fill(wall)
        canvas.fill(Canvas.gray(0.36), 0, 470)
        canvas.text(thing, 360, 30, 560)
        let moment = RecordingMoment(id: id, file: "\(UUID().uuidString).heic", at: Double(id), spans: [.init(start: Double(id), end: Double(id) + 1)],
                                     width: 1280, height: 720, reason: .scene, text: "")
        let frames = folder.appendingPathComponent(RecordingStore.framesFolder)
        try FileManager.default.createDirectory(at: frames, withIntermediateDirectories: true)
        let destination = try #require(CGImageDestinationCreateWithURL(frames.appendingPathComponent(moment.file) as CFURL, "public.heic" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return moment
    }

    private let sky = CGColor(red: 0.62, green: 0.77, blue: 0.9, alpha: 1), red = CGColor(red: 0.75, green: 0.1, blue: 0.1, alpha: 1)

    @Test func whatsShownIsFoundAndNeverGivenAColour() async throws {
        let folder = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        // The last two are where a colour read off the whole picture makes a red car out of nothing.
        let moments = try [street("🌻", wall: sky, 1, in: folder), street("🚙", wall: red, 2, in: folder), street("🔴", wall: sky, 3, in: folder)]
        try await RecordingSights.fill(moments, in: folder)
        let words = RecordingSights.load(moments, in: folder)
        #expect(words[1]?.contains("sunflower") == true)
        #expect(words[2]?.contains("car") == true)
        #expect(words[3]?.contains("car") == false)
        #expect(!words.values.joined().contains { ["red", "blue", "yellow"].contains($0) })
    }

    @Test func onlyNewPicturesAreLookedAtAndGoneOnesForgotten() async throws {
        let folder = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = try street("🌻", wall: sky, 1, in: folder), gone = try street("🌻", wall: sky, 2, in: folder)
        var broken = try street("🌻", wall: sky, 3, in: folder)
        broken.file = "missing.heic"
        let saved = folder.appendingPathComponent(RecordingSights.file)
        try JSONEncoder().encode([kept.file: ["seen before"], gone.file: ["sunflower"]]).write(to: saved)
        #expect(RecordingSights.load([kept, broken], in: folder) == [1: ["seen before"]])

        // One that can't be read stays unknown, so it's tried again, and doesn't cost the others.
        let new = try street("🌻", wall: sky, 4, in: folder)
        try await RecordingSights.fill([kept, broken, new], in: folder)
        #expect(RecordingSights.load([kept, broken, new], in: folder).keys.sorted() == [1, 4])
        #expect(RecordingSights.load([kept], in: folder) == [1: ["seen before"]])
        #expect(try JSONDecoder().decode([String: [String]].self, from: Data(contentsOf: saved))[gone.file] == nil)
    }

    @Test func stoppingSavesNothing() async throws {
        let folder = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let moment = try street("🌻", wall: sky, 1, in: folder)
        await #expect(throws: CancellationError.self) { try await RecordingSights.fill([moment], in: folder, pause: { throw CancellationError() }) }
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(RecordingSights.file).path))
    }
}
