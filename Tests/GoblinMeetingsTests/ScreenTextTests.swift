import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import GoblinMeetings

/// A shared screen with `text` drawn large on white, saved as screens/001.heic with its entry in screens.json.
@discardableResult
private func shareScreen(_ text: String, in directory: URL, id: Int = 1, at start: Double = 3, sharer: String? = "Sam Okafor",
                         recognised: String? = nil) throws -> MeetingScreen {
    let width = 1280, height = 720
    let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 72, nil)
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1),
    ]))
    context.textPosition = CGPoint(x: 80, y: 340)
    CTLineDraw(line, context)
    let image = try #require(context.makeImage())

    let screen = MeetingScreen(id: id, file: MeetingScreen.fileName(for: id), spans: [.init(start: start, end: start + 20)],
                               sharer: sharer, source: "Zoom", width: width, height: height, text: recognised)
    try FileManager.default.createDirectory(at: MeetingScreens.folderURL(in: directory), withIntermediateDirectories: true)
    let destination = try #require(CGImageDestinationCreateWithURL(MeetingScreens.imageURL(screen, in: directory) as CFURL,
                                                                   UTType.heic.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    try MeetingScreens.save(MeetingScreens.load(from: directory) + [screen], to: directory)
    return screen
}

@Test func processingReadsEachScreensTextOnceBeforeNotes() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try Fixtures.meeting(in: root, name: "2027-01-15 080000 Weekly sync",
                                         segments: [Fixtures.segment(.system, "here is the plan", at: 1)])
    try shareScreen("QUARTERLY ROADMAP", in: directory)
    let store = MeetingStore(root: root, options: Fixtures.options(spans: []))
    let id = directory.lastPathComponent

    try await store.process(id)
    let text = try #require(MeetingScreens.load(from: directory).first?.text)
    #expect(text.uppercased().contains("QUARTERLY ROADMAP"))

    // Already read: a second run leaves it as it is, even with the image gone.
    var screens = MeetingScreens.load(from: directory)
    screens[0].text = "kept as it was"
    try MeetingScreens.save(screens, to: directory)
    try FileManager.default.removeItem(at: MeetingScreens.folderURL(in: directory))
    try await store.process(id)
    #expect(MeetingScreens.load(from: directory).first?.text == "kept as it was")
}

@Test func aScreenThatCantBeReadIsSkippedNotFatal() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try Fixtures.meeting(in: root, name: "2027-01-15 080000 Weekly sync")
    // An index entry whose image is missing.
    try MeetingScreens.save([MeetingScreen(id: 1, file: "001.heic", spans: [.init(start: 0, end: 1)], sharer: nil, source: nil,
                                           width: 10, height: 10)], to: directory)
    let logged = Lines()
    await ScreenText.fill(directory, log: { logged.append($0) })
    #expect(MeetingScreens.load(from: directory).first?.text == nil)
    #expect(logged.all.contains { $0.contains("screen 1") })
}

@Test func searchFindsAWordThatWasOnlyOnScreen() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try Fixtures.meeting(in: root, name: "2027-01-15 080000 Weekly sync")
    try JSONEncoder.pretty.encode([TranscriptTurn(speaker: "Sam Okafor", label: "Sam Okafor", track: .system, start: 1, end: 4,
                                                  text: "Let me share my screen.")])
        .write(to: directory.appendingPathComponent(MeetingStorage.transcriptFile))
    try shareScreen("", in: directory, at: 75, recognised: "Pricing tiers\nZanzibar plan: $49 a month")
    try Fixtures.age(directory)
    let query = MeetingQuery(root: root)

    let found = try await query.search(.init(query: "zanzibar"))
    #expect(found.contains("from the shared screen:"))
    #expect(found.contains("[00:01:15]"))

    let notes = try await query.notes(directory.lastPathComponent)
    #expect(notes.contains("## Screens shared during the meeting"))
    #expect(notes.contains("[00:01:15] Screen 1, shared by Sam Okafor"))
    #expect(notes.contains("Zanzibar plan: $49 a month"))
    #expect(!notes.contains(".heic"))
}

@Test func deletingAScreenCanBeUndone() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try Fixtures.meeting(in: root, name: "2027-01-15 080000 Weekly sync")
    let first = try shareScreen("ONE", in: directory, id: 1)
    try shareScreen("TWO", in: directory, id: 2, at: 40)
    try Fixtures.age(directory)
    let store = MeetingStore(root: root)
    let id = directory.lastPathComponent
    #expect(try await store.summary(id).screens == 2)
    let image = try Data(contentsOf: MeetingScreens.imageURL(first, in: directory))

    let (removed, data) = try await store.deleteScreen(id, screen: 1)
    #expect(removed == first && data == image)
    #expect(MeetingScreens.load(from: directory).map(\.id) == [2])
    #expect(!FileManager.default.fileExists(atPath: MeetingScreens.imageURL(first, in: directory).path))
    #expect(try await store.summary(id).screens == 1)
    await #expect(throws: MeetingStoreError.screenNotFound(1)) { try await store.deleteScreen(id, screen: 1) }

    try await store.restoreScreen(id, screen: removed, image: data)
    #expect(MeetingScreens.load(from: directory).map(\.id) == [1, 2])
    #expect(try Data(contentsOf: MeetingScreens.imageURL(first, in: directory)) == image)
}

@Test func screensStayWithTheMeetingWhenItsAudioGoes() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try Fixtures.meeting(in: root, name: "2027-01-15 080000 Weekly sync")
    let screen = try shareScreen("KEEP ME", in: directory, recognised: "Keep me")
    try Fixtures.age(directory)
    let store = MeetingStore(root: root)
    let id = directory.lastPathComponent
    #expect(try await store.list().first?.screens == 1)

    try await store.deleteAudio(id)
    #expect(try await store.summary(id).hasAudio == false)
    #expect(MeetingScreens.load(from: directory) == [screen])
    #expect(FileManager.default.fileExists(atPath: MeetingScreens.imageURL(screen, in: directory).path))

    let markdown = try await store.fullMarkdown(id)
    #expect(markdown.contains("## Shared screens\n\n- [00:00:03] Sam Okafor: Keep me"))

    let fixture = root.appendingPathComponent("fixture")
    let written = try await store.exportFixture(id, to: fixture)
    #expect(written.contains(MeetingScreens.indexFile) && written.contains(MeetingScreens.folder))
    #expect(FileManager.default.fileExists(atPath: MeetingScreens.imageURL(screen, in: fixture).path))

    try await store.delete(id)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    var all: [String] { lock.withLock { lines } }
    func append(_ line: String) { lock.withLock { lines.append(line) } }
}
