import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import GoblinMeetings

@Suite struct RecordingSightsTests {
    private let sky = CGColor(red: 0.62, green: 0.77, blue: 0.9, alpha: 1), red = CGColor(red: 0.75, green: 0.1, blue: 0.1, alpha: 1)

    /// A recording that keeps these pictures: something big on a street each, drawn when the test runs.
    private func recording(_ things: [(String, CGColor)], in store: RecordingStore) async throws -> UUID {
        let recording = Recording(title: "Street", source: RecordingSource(name: "street.mov"))
        try await store.add(recording)
        try await keep(things, for: recording.id, in: store)
        return recording.id
    }

    @discardableResult
    private func keep(_ things: [(String, CGColor)], for id: UUID, in store: RecordingStore) async throws -> [RecordingMoment] {
        let folder = store.directory(id).appendingPathComponent("drawn")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let moments = try things.enumerated().map { index, thing in
            let context = try #require(CGContext(data: nil, width: 1280, height: 720, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let canvas = Canvas(context: context, width: 1280, height: 720), file = "\(index).heic", at = Double(index)
            canvas.fill(thing.1)
            canvas.fill(Canvas.gray(0.36), 0, 470)
            canvas.text(thing.0, 360, 30, 560)
            let destination = try #require(CGImageDestinationCreateWithURL(folder.appendingPathComponent(file) as CFURL, "public.heic" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
            #expect(CGImageDestinationFinalize(destination))
            return RecordingMoment(id: index + 1, file: file, at: at, spans: [.init(start: at, end: at + 1)], width: 1280, height: 720, reason: .scene, text: "")
        }
        return try await store.addMoments(moments, imagesIn: folder, for: id)
    }

    private func words(_ id: UUID, in store: RecordingStore) async -> [Int: [String]] { RecordingSights.load(await store.moments(id), in: store.directory(id)) }

    @Test func whatsShownIsFoundAndNeverGivenAColour() async throws {
        let folder = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = RecordingStore(root: folder)
        // The last two are where a colour read off the whole picture makes a red car out of nothing.
        let id = try await recording([("🌻", sky), ("🚙", red), ("🔴", sky)], in: store), evidence = await store.evidenceRevision(id)
        #expect(await RecordingSights.fill(id, in: store))
        let words = await words(id, in: store)
        #expect(words[1]?.contains("sunflower") == true)
        #expect(words[2]?.contains("car") == true)
        #expect(words[3]?.contains("car") == false)
        #expect(!words.values.joined().contains { ["red", "blue", "yellow"].contains($0) })
        // A summary written before is still up to date.
        #expect(await store.evidenceRevision(id) == evidence)
    }

    @Test func aPictureIsLookedAtOnceAndForgottenWithItsImage() async throws {
        let folder = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = RecordingStore(root: folder)
        let id = try await recording([("🌻", sky), ("🌻", sky)], in: store), moments = await store.moments(id)
        let saved = store.directory(id).appendingPathComponent(RecordingSights.file)
        try JSONEncoder().encode([moments[0].file: ["seen before"], "gone.heic": ["car"]]).write(to: saved)
        // One that doesn't open never will, so it isn't tried at every launch.
        try Data("broken".utf8).write(to: store.imageURL(moments[1], of: id))
        try await keep([("🌻", sky)], for: id, in: store)

        #expect(await RecordingSights.fill(id, in: store))
        let words = await words(id, in: store)
        #expect(words[1] == ["seen before"] && words[2] == [] && words[3]?.contains("sunflower") == true)
        #expect(try JSONDecoder().decode([String: [String]].self, from: Data(contentsOf: saved)).count == 3)
        #expect(await RecordingSights.fill(id, in: store) == false)
    }

    @Test func aStopKeepsWhatWasSeenAndADeletedRecordingStaysDeleted() async throws {
        let folder = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = RecordingStore(root: folder)
        let stopped = try await recording([("🌻", sky), ("🌻", sky)], in: store), deleted = try await recording([("🌻", sky), ("🌻", sky)], in: store)
        let first = Turns()
        await RecordingSights.fill(stopped, in: store, pause: { if await first.next() == 2 { throw CancellationError() } })
        #expect(await words(stopped, in: store).keys.sorted() == [1])
        await RecordingSights.fill(stopped, in: store)
        #expect(await words(stopped, in: store).keys.sorted() == [1, 2])

        // Deleted between two pictures, with one already seen.
        let second = Turns()
        await RecordingSights.fill(deleted, in: store, pause: { if await second.next() == 2 { try await store.delete(deleted) } })
        #expect(!FileManager.default.fileExists(atPath: store.directory(deleted).path))
    }

    private actor Turns {
        private var count = 0
        func next() -> Int { count += 1; return count }
    }
}
