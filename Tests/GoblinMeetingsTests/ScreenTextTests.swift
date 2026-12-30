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

/// Counts reads as they start and end, and how many ran at once at most.
private final class Reads: @unchecked Sendable {
    private let lock = NSLock()
    private var running = 0, most = 0, order: [Int] = []
    var mostAtOnce: Int { lock.withLock { most } }
    var started: [Int] { lock.withLock { order } }
    func start(_ id: Int) { lock.withLock { running += 1; most = max(most, running); order.append(id) } }
    func end() { lock.withLock { running -= 1 } }
}

private struct Unreadable: Error {}

/// Returns once `count` reads are waiting for their turn.
private func waiting(_ count: Int, for turns: RecordingLanes) async throws {
    while turns.waiting(.pictures) < count { try await Task.sleep(for: .milliseconds(1)) }
}

@Test(.timeLimit(.minutes(1))) func screensAreReadOneAtATimeAndAFailedReadHandsItsTurnOn() async throws {
    let turns = RecordingLanes(), reads = Reads()
    let failed = await withTaskGroup(of: Bool.self) { group in
        for id in 0..<30 {
            group.addTask {
                do {
                    try await ScreenText.inTurn(turns, ahead: id % 5 == 0) {
                        reads.start(id)
                        defer { reads.end() }
                        try await Task.sleep(for: .milliseconds(1))
                        if id % 3 == 0 { throw Unreadable() }
                    }
                    return false
                } catch { return true }
            }
        }
        return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
    }
    #expect(reads.mostAtOnce == 1)
    #expect(reads.started.sorted() == Array(0..<30))
    #expect(failed == 10)
    #expect(turns.enter(.pictures))
}

@Test(.timeLimit(.minutes(1))) func aReadStoppedWhileWaitingNeverStartsAndOneUnderWayEndsBeforeTheNext() async throws {
    let turns = RecordingLanes(), reads = Reads()
    let (open, gate) = AsyncStream.makeStream(of: Void.self)
    let first = Task {
        try await ScreenText.inTurn(turns) {
            reads.start(1)
            defer { reads.end() }
            for await _ in open {}
            return Task.isCancelled
        }
    }
    while reads.started.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
    let stopped = Task { try await ScreenText.inTurn(turns) { reads.start(2); reads.end() } }
    try await waiting(1, for: turns)
    let next = Task { try await ScreenText.inTurn(turns) { reads.start(3); reads.end() } }
    try await waiting(2, for: turns)
    // The one waiting stops at once.
    stopped.cancel()
    await #expect(throws: CancellationError.self) { try await stopped.value }
    // The one being read keeps its turn until it's done, and doesn't hear of it.
    first.cancel()
    try await Task.sleep(for: .milliseconds(20))
    #expect(reads.started == [1])
    gate.finish()
    #expect(try await first.value == false)
    try await next.value
    #expect(reads.started == [1, 3])
    #expect(reads.mostAtOnce == 1)
}

@Test(.timeLimit(.minutes(1))) func aCallsScreensGoAheadOfTheImportsWaiting() async throws {
    let turns = RecordingLanes(), reads = Reads()
    #expect(turns.enter(.pictures))
    var imports: [Task<Void, any Error>] = []
    for id in 1...3 {
        imports.append(Task { try await ScreenText.inTurn(turns) { reads.start(id); reads.end() } })
        try await waiting(id, for: turns)
    }
    let call = Task { try await ScreenText.inTurn(turns, ahead: true) { reads.start(0); reads.end() } }
    try await waiting(4, for: turns)
    turns.leave(.pictures)
    try await call.value
    for work in imports { try await work.value }
    #expect(reads.started == [0, 1, 2, 3])
}

/// Screens 1 to `count`, each showing a word of its own. The first one's image is missing, so it can't be read.
private func shareSeveral(_ count: Int, in directory: URL) throws {
    for id in 1...count { try shareScreen("SCREEN \(100 + id)", in: directory, id: id, at: Double(id) * 30) }
    try FileManager.default.removeItem(at: MeetingScreens.imageURL(MeetingScreens.load(from: directory)[0], in: directory))
}

@Test func screensEachGetTheirOwnTextAndOneDeletedMeanwhileStaysDeleted() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try Fixtures.meeting(in: root, name: "2027-01-15 080000 Weekly sync")
    try shareSeveral(5, in: directory)
    let logged = Lines()
    await ScreenText.fill(directory, log: { line in
        logged.append(line)
        guard line.contains("couldn't read") else { return }
        try? MeetingScreens.save(MeetingScreens.load(from: directory).filter { $0.id != 3 }, to: directory)
    })
    #expect(MeetingScreens.load(from: directory).map { $0.text?.uppercased() } == [nil, "SCREEN 102", "SCREEN 104", "SCREEN 105"])
    #expect(logged.all.count { $0.hasPrefix("screen 1: couldn't read its text") } == 1)
}

@Test func stoppingPartwayLeavesTheRestForTheNextRun() async throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = try Fixtures.meeting(in: root, name: "2027-01-15 080000 Weekly sync")
    try shareSeveral(4, in: directory)
    let logged = Lines()
    await Task {
        await ScreenText.fill(directory, log: { line in
            logged.append(line)
            withUnsafeCurrentTask { $0?.cancel() }
        })
    }.value
    #expect(MeetingScreens.load(from: directory).contains { $0.id > 1 && $0.text == nil })
    #expect(logged.all.count { $0.contains("couldn't read") } == 1)
    await ScreenText.fill(directory)
    #expect(MeetingScreens.load(from: directory).dropFirst().map { $0.text?.uppercased() } == ["SCREEN 102", "SCREEN 103", "SCREEN 104"])
}

#if os(macOS)
/// Helpers that are a shell script instead of the app: each answers a picture's path with the path itself, unless `script`
/// does something else with it first. `$path` is the line as it came. Every start and every picture is noted in `noted`.
private struct FakeHelpers {
    let folder: URL
    let helpers: ScreenTextHelpers
    var noted: [String] { ((try? String(contentsOf: folder.appendingPathComponent("noted"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
    var running: Int { noted.filter { $0.hasPrefix("start ") }.count { kill(pid_t($0.dropFirst(6))!, 0) == 0 } }

    init(count: Int = 3, patience: TimeInterval = 20, rest: Duration = .seconds(20), ready: String = "echo '{}'", _ script: String = "") throws {
        folder = try Fixtures.temporaryDirectory()
        let source = """
        cd '\(folder.path)'; echo "start $$" >> noted; \(ready)
        while read -r path; do echo "read $path" >> noted; \(script)
        echo "{\\"text\\":$path}"; done
        """
        helpers = ScreenTextHelpers(URL(fileURLWithPath: "/bin/bash"), ["-c", source], count: count, patience: patience, rest: rest)
    }

    func read(_ name: String, ahead: Bool = false) async throws -> String? { try await helpers.read(URL(fileURLWithPath: "/" + name), ahead: ahead) }
    func remove() { try? FileManager.default.removeItem(at: folder) }
}

@Test(.timeLimit(.minutes(1))) func aFewHelpersShareThePicturesAndAreGoneSoonAfter() async throws {
    let fake = try FakeHelpers(rest: .milliseconds(200), "sleep 0.01")
    defer { fake.remove() }
    try await withThrowingTaskGroup(of: Void.self) { group in
        for id in 0..<40 {
            group.addTask {
                let text = try await fake.read("Weekly \"sync\" \(id)")
                #expect(text == "/Weekly \"sync\" \(id)")
            }
        }
        try await group.waitForAll()
    }
    #expect((1...3).contains(fake.noted.count { $0.hasPrefix("start ") }))
    while fake.running > 0 { try await Task.sleep(for: .milliseconds(20)) }
    // And back when there's more.
    #expect(try await fake.read("later") == "/later")
}

@Test(.timeLimit(.minutes(1))) func aPictureWhoseHelperCrashesIsTriedOnceMoreAndCostsNoOther() async throws {
    // "once" ends its helper the first time, "always" every time. "stuck" never gets an answer.
    let fake = try FakeHelpers(patience: 1, """
    case $path in *once*) [ -e crashed ] || { touch crashed; kill -KILL $$; };; *always*) kill -KILL $$;; *stuck*) exec sleep 60;; esac
    """)
    defer { fake.remove() }
    async let others = (0..<10).asyncMap { try await fake.read("other \($0)") }
    #expect(try await fake.read("once") == "/once")
    await #expect(throws: ScreenTextHelpers.Unreadable.self) { try await fake.read("always") }
    await #expect(throws: ScreenTextHelpers.Unreadable.self) { try await fake.read("stuck") }
    #expect(try await others == (0..<10).map { "/other \($0)" })
    #expect(fake.noted.count { $0.contains("always") } == 2)
    #expect(fake.noted.count { $0.contains("stuck") } == 2)
}

@Test(.timeLimit(.minutes(1))) func aPictureAHelperSaysItCantReadIsNotTriedAgain() async throws {
    let fake = try FakeHelpers("echo '{\"failure\":\"no such file\"}'; continue")
    defer { fake.remove() }
    let error = await #expect(throws: ScreenTextHelpers.Unreadable.self) { try await fake.read("gone") }
    #expect(error?.localizedDescription == "no such file")
    #expect(fake.noted.count { $0.hasPrefix("read ") } == 1)
}

@Test(.timeLimit(.minutes(1))) func withoutHelpersThatStartTheTextIsReadHere() async throws {
    let missing = ScreenTextHelpers(URL(fileURLWithPath: "/nowhere/gob.lin"), [])
    #expect(try await missing.read(URL(fileURLWithPath: "/a"), ahead: false) == nil)
    let broken = try FakeHelpers(ready: "exit 1")
    defer { broken.remove() }
    #expect(try await broken.read("a") == nil)
}

@Test(.timeLimit(.minutes(1))) func stoppingEndsTheHelperAndHandsItsPlaceOn() async throws {
    let fake = try FakeHelpers(count: 1, "case $path in *long*) exec sleep 60;; esac")
    defer { fake.remove() }
    let long = Task { try await fake.read("long") }
    while !fake.noted.contains(where: { $0.contains("long") }) { try await Task.sleep(for: .milliseconds(5)) }
    let next = Task { try await fake.read("next") }
    long.cancel()
    await #expect(throws: CancellationError.self) { try await long.value }
    #expect(try await next.value == "/next")
    while fake.running > 1 { try await Task.sleep(for: .milliseconds(20)) }
}

extension Sequence where Element: Sendable {
    fileprivate func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var all: [T] = []
        for element in self { all.append(try await transform(element)) }
        return all
    }
}
#endif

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
