import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import GoblinMeetings

/// A made-up library: one recording with everything, whose record holds things that must never be sent.
private struct Library {
    let root: URL
    let store: RecordingStore
    let context: MCPLibraryContext
    let id = UUID()

    init() async throws {
        root = try Fixtures.temporaryDirectory()
        store = RecordingStore(root: root.appendingPathComponent("Recordings"))
        context = MCPLibraryContext(recordings: store, search: LibrarySearch(meetings: MeetingStore(root: root.appendingPathComponent("Meetings")), recordings: store),
                                    meetingsEnabled: { false }, recordingsEnabled: { true }, importsEnabled: { false })
        var recording = Recording(id: id, title: "Kiln basics", addedAt: Date(timeIntervalSince1970: 1_800_000_000), source: .init(
            name: "example.com", link: .init(identity: "x#digest", page: URL(string: "https://example.com/share/SECRET/SECRET.mp4?token=SECRET#SECRET")!, channel: "Clay Café")))
        recording.media = .init(duration: 600, hasAudio: true, hasVideo: true, width: 1600, height: 900)
        recording.categories = .init(format: .tutorial, topics: ["Art & Design"])
        recording.chapters = [.init(title: "Loading", start: 60)]
        recording.transcript = .init(.done)
        recording.pictures = .init(.failed, message: "SECRET reason")
        try await store.add(recording)
        try await store.save(RecordingTranscript(turns: (0..<30).map { index in
            let voice = "Speaker \(index % 2 + 1)"
            return TranscriptTurn(speaker: voice, label: voice, track: .system, start: Double(index) * 20, end: Double(index) * 20 + 18, text: "Paragraph number \(index)")
        }, engine: "test", hasWordTimes: true), for: id)
        try await store.nameSpeaker(id, label: "Speaker 1", "Joanne Field")

        // Noise is the hardest thing to make a small JPEG of.
        let images = root.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        let context = CGContext(data: nil, width: 1600, height: 900, bitsPerComponent: 8, bytesPerRow: 1600 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        arc4random_buf(context.data!, 1600 * 900 * 4)
        try RecordingContactSheet.write(context.makeImage()!, to: images.appendingPathComponent("1.png"))
        for index in 2...7 { try FileManager.default.copyItem(at: images.appendingPathComponent("1.png"), to: images.appendingPathComponent("\(index).png")) }
        try await store.addMoments((1...7).map { index in
            let at = Double(index) * 50
            return RecordingMoment(id: index, file: "\(index).png", at: at + 5, spans: [.init(start: at, end: at + 40)] + (index == 2 ? [.init(start: 500, end: 520)] : []),
                                   width: 1600, height: 900, reason: .scene, text: index == 2 ? "Cone 6\n1222 °C" : "")
        }, imagesIn: images, for: id)
        try await store.save(RecordingSummary(title: nil, overview: "[S1] fires a kiln.", keyPoints: [.init(text: "Load it cold.", at: 60)],
                                              chapters: [.init(title: "Firing", start: 100, end: 300, points: [], moments: [2])], written: .init(
            tool: "test", model: nil, effort: nil, style: .concise, ask: "SECRET ask", seconds: 1, requests: 1, images: 0, evidence: await store.evidenceRevision(id),
            speakers: ["S1": "Speaker 1"], gaps: [], promptVersion: 1)), for: id)
    }

    func call(_ tool: String, _ arguments: [String: JSONValue] = [:]) async throws -> [JSONValue] { try await MCPBrowse.call(tool, .object(arguments), context: context) }
    /// About the full recording, unless told otherwise.
    func read(_ tool: String, _ arguments: [String: JSONValue] = [:]) async throws -> [JSONValue] {
        try await call(tool, arguments.merging(["recording_id": .string(id.uuidString)]) { given, _ in given })
    }
    func text(_ blocks: [JSONValue]) -> String { blocks.compactMap { $0["text"]?.string }.joined(separator: "\n") }
}

@Suite struct MCPBrowseTests {
    @Test func listsByCategoryChannelDateAndPerson() async throws {
        let library = try await Library()
        defer { try? FileManager.default.removeItem(at: library.root) }
        try await library.store.add(Recording(title: "Voice memo", addedAt: Date(timeIntervalSince1970: 1_700_000_000), source: .init(
            name: "memo.m4a", file: .init(bookmark: Data(), path: "/Users/someone/SECRET/memo.m4a", bytes: 1, modified: .distantPast))))
        func titles(_ arguments: [String: JSONValue]) async throws -> [String] {
            library.text(try await library.call("list_recordings", arguments)).split(separator: "\n").filter { $0.hasPrefix("# ") }.map { String($0.dropFirst(2)) }
        }
        #expect(try await titles([:]) == ["Kiln basics", "Voice memo"])
        for arguments: [String: JSONValue] in [["category": "tutorial"], ["category": "art & design"], ["channel": "cafe"], ["since": "2026-01-01"], ["person": "joanne"]] {
            #expect(try await titles(arguments) == ["Kiln basics"], "\(arguments)")
        }
        #expect(try await titles(["until": "2026-01-01"]) == ["Voice memo"])
        #expect(try await titles(["person": "Ann"]) == [])
        #expect(library.text(try await library.call("list_recordings", ["category": "Podcast"])).contains("Art & Design, Tutorial"))
        // Pages.
        #expect(library.text(try await library.call("list_recordings", ["limit": 1])).contains("offset 1"))
        #expect(try await titles(["limit": 1, "offset": 1]) == ["Voice memo"])
        #expect(!library.text(try await library.call("list_recordings")).contains("SECRET"))
    }

    /// It can still have another voice's label, from when the two were joined.
    @Test func whatIsntAVoiceIsNobodyInARecording() async throws {
        let library = try await Library()
        defer { try? FileManager.default.removeItem(at: library.root) }
        func people() async throws -> [String] {
            let answers = [try await library.call("list_recordings"), try await library.read("get_recording")].map(library.text)
            return answers.compactMap { $0.split(separator: "\n").first { $0.hasPrefix("People named in it: ") }.map { String($0.dropFirst(20)) } }
        }
        func found(_ person: String) async throws -> Bool {
            library.text(try await library.call("list_recordings", ["person": .string(person)])).contains("# Kiln basics")
        }
        try await library.store.markNotVoices(library.id, ["Speaker 2"], true)
        try await library.store.nameSpeaker(library.id, label: "Speaker 2", "Speaker 3")
        #expect(try await people() == ["Joanne Field", "Joanne Field"])
        #expect(try await !found("Speaker 3"))
        #expect(try await found("Joanne"))
        // A name given since says it's someone after all.
        try await library.store.nameSpeaker(library.id, label: "Speaker 2", "Mira Sol")
        #expect(try await people() == ["Joanne Field, Mira Sol", "Joanne Field, Mira Sol"])
        #expect(try await found("Mira"))
    }

    @Test func aRecordingComesWithItsSummaryAndPicturesButNoSecrets() async throws {
        let library = try await Library()
        defer { try? FileManager.default.removeItem(at: library.root) }
        let text = library.text(try await library.read("get_recording"))
        for part in ["Kiln basics", library.id.uuidString, "Link: example.com (only the site", "Joanne Field fires a kiln.", "Load it cold. [00:01:00]",
                     "## Firing [00:01:40–00:05:00]", "[00:01:00] Loading", "2 [00:01:45]", "pictures failed"] {
            #expect(text.contains(part), "\(part)")
        }
        #expect(!text.contains("SECRET") && !text.contains("changed after") && !text.contains(library.root.path))

        for wrong: JSONValue in ["", "../Meetings", .string(UUID().uuidString), .null] {
            await #expect(throws: MeetingQuery.Failure.self) { try await library.call("get_recording", ["recording_id": wrong]) }
        }
    }

    @Test func onlyLinksToKnownPublicPagesAreGivenInFull() throws {
        func recording(_ address: String, title: String = "A talk") throws -> Recording {
            Recording(title: title, source: .init(name: "the site", link: .init(identity: "", page: try #require(URL(string: address)))))
        }
        for (address, given) in [
            ("https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=SECRET", "https://www.youtube.com/watch?v=dQw4w9WgXcQ"),
            ("https://youtu.be/dQw4w9WgXcQ?si=SECRET", "https://www.youtube.com/watch?v=dQw4w9WgXcQ"),
            ("https://x.com/some_one/status/1234567890/video/1?t=SECRET", "https://x.com/some_one/status/1234567890"),
            ("https://www.twitter.com/some_one/status/1234567890", "https://x.com/some_one/status/1234567890"),
            ("https://mobile.twitter.com/i/web/status/12/SECRET", "https://x.com/i/web/status/12"),
        ] { #expect(MCPBrowse.page(try recording(address)) == given, "\(address)") }
        for address in ["https://example.com/share/SECRET/talk.mp4", "https://example.com/SECRET", "https://x.com/i/spaces/SECRET", "https://x.com/a/status/12SECRET",
                        "https://x.com/SECRET/a/status/12", "https://x.com.example.com/a/status/12", "https://notx.com/a/status/12", "https://a:SECRET@x.com/a/status/12"] {
            #expect(MCPBrowse.page(try recording(address)) == nil, "\(address)")
        }

        // Named after its file, the title would give the address away too, until someone names it.
        var named = try recording("https://example.com/SECRET.mp4", title: "SECRET")
        #expect(MCPBrowse.title(named) == "the site recording")
        named.titled = true
        #expect(MCPBrowse.title(named) == "SECRET")
        #expect(MCPBrowse.title(try recording("https://example.com/SECRET.mp4")) == "A talk")
    }

    @Test func readsATranscriptInPagesAndFromATime() async throws {
        let library = try await Library()
        defer { try? FileManager.default.removeItem(at: library.root) }
        let first = library.text(try await library.read("get_recording_transcript", ["limit": 2]))
        #expect(first.contains("[00:00:00] Joanne Field: Paragraph number 0\n[00:00:20] Speaker 2: Paragraph number 1\n"))
        #expect(first.contains("offset 2"))
        let last = library.text(try await library.read("get_recording_transcript", ["offset": 28]))
        #expect(last.contains("paragraphs 29–30 of 30") && last.contains("number 28\n") && last.hasSuffix("number 29") && !last.contains("more."))
        // In the middle of a paragraph starts with it. A client that sends every default along still gets there.
        #expect(library.text(try await library.read("get_recording_transcript", ["at": .number(105.5), "offset": 0, "limit": 1])).contains("Paragraph number 5"))
        for wrong: [String: JSONValue] in [["at": 5, "offset": 2], ["at": 5_000], ["at": "inf"], ["at": -1], ["at": true]] {
            await #expect(throws: MeetingQuery.Failure.self, "\(wrong)") { try await library.read("get_recording_transcript", wrong) }
        }
    }

    /// Times are given out as whole seconds, rounded down, and lead back to what they were given for.
    @Test func aTimeThatWasRoundedDownStillFindsItsParagraph() async throws {
        let library = try await Library()
        defer { try? FileManager.default.removeItem(at: library.root) }
        try await library.store.save(RecordingTranscript(turns: [5, 25.8, 40.2, 40.7, 60].map {
            TranscriptTurn(speaker: "Speaker 1", label: "Speaker 1", track: .system, start: $0, end: $0 + 0.4, text: "Said at \($0)")
        }, engine: "test", hasWordTimes: true), for: library.id)
        for (at, start) in [(0, 5), (24, 5), (25, 25.8), (25.5, 5), (26, 25.8), (40, 40.2), (40.7, 40.7), (41, 40.7), (60, 60), (99, 60)] as [(Double, Double)] {
            let page = library.text(try await library.read("get_recording_transcript", ["at": .number(at), "limit": 1]))
            #expect(page.contains("Said at \(start)"), "\(at): \(page)")
        }
    }

    @Test func picturesComeAsSmallJPEGsWithTheirTimesAndText() async throws {
        let library = try await Library()
        defer { try? FileManager.default.removeItem(at: library.root) }
        func ids(_ blocks: [JSONValue]) -> [Int] {
            blocks.compactMap { $0["text"]?.string }.compactMap { $0.firstMatch(of: /^picture_id (\d+)/).flatMap { Int($0.1) } }
        }
        let one = try await library.read("get_key_pictures", ["picture_ids": [2, 99]])
        #expect(ids(one) == [2])
        #expect(library.text(one).contains("at 00:01:45, on screen 00:01:40–00:02:20, 00:08:20–00:08:40\nText on it:\nCone 6\n1222 °C"))
        #expect(library.text(one).contains("no picture 99"))
        #expect(one.last?["type"] == "image" && one.last?["mimeType"] == "image/jpeg")

        // Six pictures of noise still fit in one answer, and each opens as a JPEG.
        let six = try await library.read("get_key_pictures", ["picture_ids": [1, 2, 3, 4, 5, 6]])
        let images = six.compactMap { $0["data"]?.string }
        #expect(images.count == 6 && images.map(\.count).reduce(0, +) <= MCPBrowse.mostImageCharacters)
        for image in images {
            let data = try #require(Data(base64Encoded: image)), source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            #expect(CGImageSourceGetType(source) as String? == "public.jpeg")
            let picture = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect((320...1280).contains(picture.width) && picture.width > picture.height)
        }

        // By time: what was on then, also on its second showing, before the nearest others.
        #expect(ids(try await library.read("get_key_pictures", ["at": 510, "limit": 2])) == [2, 7])
        #expect(ids(try await library.read("get_key_pictures", ["at": 192, "limit": 1])) == [3])
        #expect(ids(try await library.read("get_key_pictures", ["offset": 3])) == [4, 5, 6])
        for wrong: [String: JSONValue] in [["picture_ids": [99]], ["picture_ids": []], ["picture_ids": [.number(1.5)]], ["picture_ids": [1, 2, 3, 4, 5, 6, 7]],
                                           ["picture_ids": [1], "at": 5], ["offset": 7]] {
            await #expect(throws: MeetingQuery.Failure.self, "\(wrong)") { try await library.read("get_key_pictures", wrong) }
        }
    }

    @Test func aTimeGivesThePictureThatCameUpThenAndSaysWhenNoneWasOn() async throws {
        let library = try await Library()
        defer { try? FileManager.default.removeItem(at: library.root) }
        // 6 was kept by hand, so it's a moment and not a stretch.
        let spans = [(1, 100.0, 200.0), (2, 200, 260), (3, 400, 482.4), (4, 482.4, 500), (5, 560, 580), (6, 450, 450)]
        try JSONEncoder().encode(spans.map { id, start, end in
            RecordingMoment(id: id, file: "none.heic", at: id == 4 ? 499 : start, spans: [.init(start: start, end: end)], width: 10, height: 10, reason: .scene)
        }).write(to: library.store.directory(library.id).appendingPathComponent(RecordingStore.momentsFile))
        func ask(_ at: Double) async throws -> (first: String, nearest: Bool) {
            let text = library.text(try await library.read("get_key_pictures", ["at": .number(at), "limit": 1]))
            return (String(try #require(text.firstMatch(of: /picture_id (\d+)/)).1), text.contains("None of the key pictures was on screen at"))
        }
        // One ends as the next begins, also within the second a rounded time stands for. A fraction is taken as it is.
        for (at, first) in [(199, "1"), (200, "2"), (481, "3"), (482, "4"), (482.3, "3"), (482.4, "4"), (450, "6"), (451, "3")] {
            #expect(try await ask(at) == (first, false), "\(at)")
        }
        for (at, first) in [(50.0, "1"), (260, "2"), (500, "4"), (550, "5"), (590, "5")] { #expect(try await ask(at) == (first, true), "\(at)") }
        #expect(!library.text(try await library.read("get_key_pictures", ["picture_ids": [5]])).contains("nearest"))
    }

    @Test func aPictureOutsideTheRecordingIsNeverOpened() async throws {
        let library = try await Library()
        defer { try? FileManager.default.removeItem(at: library.root) }
        let file = library.store.directory(library.id).appendingPathComponent(RecordingStore.momentsFile)
        let outside = RecordingMoment(id: 1, file: "../../../images/../outside.png", at: 0, spans: [.init(start: 0, end: 1)], width: 10, height: 10, reason: .scene)
        try FileManager.default.copyItem(at: library.store.imageURL(try #require(await library.store.moments(library.id).first), of: library.id),
                                         to: library.root.appendingPathComponent("outside.png"))
        try JSONEncoder().encode([outside]).write(to: file)
        #expect(FileManager.default.fileExists(atPath: library.store.imageURL(outside, of: library.id).path))
        let blocks = try await library.read("get_key_pictures")
        #expect(library.text(blocks).contains("can't be opened") && !blocks.contains { $0["type"] == "image" })
    }
}
