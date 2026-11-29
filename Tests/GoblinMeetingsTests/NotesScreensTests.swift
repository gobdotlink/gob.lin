import Foundation
import ImageIO
import Testing
@testable import GoblinMeetings

// Shared screens going to the notes model: the prompt block, the schema, the images and the answer's checks.

private func screen(_ id: Int, at start: Double = 0, text: String? = nil, marked: Bool? = nil) -> MeetingScreen {
    MeetingScreen(id: id, file: MeetingScreen.fileName(for: id), spans: [.init(start: start, end: start + 20)], sharer: "Sam",
                  source: "Zoom", width: 2560, height: 1440, marked: marked, text: text)
}

private let turns = [TranscriptTurn(speaker: "Speaker 1", track: .system, start: 0, end: 5, text: "here is the pricing page <b>"),
                     TranscriptTurn(speaker: "You", track: .microphone, start: 6, end: 9, text: "looks good")]

private func input(_ screens: [MeetingScreen]) -> MeetingNotesPrompt.Input {
    MeetingNotesPrompt.input(turns: turns, recordedTitle: "Call", titleIsGeneric: true, session: nil, participants: MeetingParticipants(),
                             marks: [], vocabulary: [], screens: screens)
}

@Test func withoutScreensThePromptAndSchemaAreUnchanged() throws {
    let plain = input([])
    #expect(!plain.text.contains("shared_screens") && plain.images.isEmpty)
    let rules = MeetingNotesPrompt.instructions(template: .auto, style: .concise, transcriptCharacters: 500)
    #expect(rules == MeetingNotesPrompt.instructions(template: .auto, style: .concise, transcriptCharacters: 500, screens: false))
    #expect(!rules.contains("shared_screens"))
    #expect(MeetingNotesPrompt.schemaData == MeetingNotesPrompt.schemaData(screens: false))
    #expect(!String(decoding: MeetingNotesPrompt.schemaData, as: UTF8.self).contains("screens"))

    let schema = MeetingNotesPrompt.schema(screens: true)
    let properties = try #require(schema["properties"] as? [String: Any])
    #expect((schema["required"] as? [String])?.contains("screens") == true)
    let section = try #require(((properties["sections"] as? [String: Any])?["items"] as? [String: Any])?["required"] as? [String])
    #expect(section == ["heading", "items", "screens"])
    #expect(MeetingNotesPrompt.instructions(template: .auto, style: .concise, transcriptCharacters: 500, screens: true).contains("<shared_screens>"))
}

@Test func screensAreListedAfterTheTranscriptWithTheirTextBudgeted() {
    let long = String(repeating: "row of a long spreadsheet ", count: 400)
    let withScreens = input([screen(1, at: 65, text: "Pricing <script>\n\n  Pro $20"), screen(2, at: 3700, text: long)])
    let plain = input([])
    // The transcript, its lines and the spelling scans are as without screens.
    #expect(withScreens.text.hasPrefix(plain.text))
    #expect(withScreens.transcript == plain.transcript && withScreens.lineTimes == plain.lineTimes)
    let block = String(withScreens.text.dropFirst(plain.text.count))
    #expect(block.hasPrefix("\n<shared_screens>\n[F1] · shown 01:05–01:25 · shared by Sam · in Zoom · image attached\nText: Pricing ‹script›\nPro $20"))
    #expect(block.contains("[F2] · shown 1:01:40–1:02:00"))
    #expect(block.hasSuffix("…\n</shared_screens>"))
    #expect(block.count < MeetingNotesPrompt.screenTextLimit + 400)

    // Many screens full of text share one budget.
    let many = input((1...40).map { screen($0, text: long) })
    #expect(many.text.count - plain.text.count < MeetingNotesPrompt.screenTextTotal + 40 * 100)
}

@Test func imagesAreCappedToASpreadThatKeepsMarkedScreens() {
    let screens = (1...100).map { screen($0, at: Double($0) * 30, marked: $0 == 50 || $0 == 77 ? true : nil) }
    let chosen = MeetingNotesPrompt.imagesToSend(screens)
    #expect(chosen.count == MeetingNotesPrompt.maximumImages)
    #expect(chosen.map(\.id) == chosen.map(\.id).sorted())
    #expect(chosen.contains { $0.id == 50 } && chosen.contains { $0.id == 77 })
    #expect(chosen.first!.id <= 3 && chosen.last!.id >= 97)
    // No stretch of the meeting is left out: the gap between images stays near the even spacing.
    let gaps = zip(chosen.dropFirst(), chosen).map { $0.id - $1.id }
    #expect(gaps.max()! <= 4)
    #expect(MeetingNotesPrompt.imagesToSend(Array(screens.prefix(40))).count == 40)

    let listed = input(screens)
    #expect(listed.images.count == 40)
    #expect(listed.text.contains("[F2] · shown") && listed.text.components(separatedBy: "· no image").count == 61)
}

@Test func theAnswerKeepsOnlyScreensThatWereSent() throws {
    let sent = input([screen(1), screen(2)])
    let answer: [String: Any] = [
        "title": "Pricing review", "summary": "They looked at pricing.", "decisions": [], "actionItems": [], "marks": [], "fixes": [],
        "sections": [["heading": "Pricing", "items": [["text": "Pro is $20.", "line": 1]], "screens": [2, 7, 2, 1]],
                     ["heading": "Other", "items": [["text": "Looks good.", "line": 2]], "screens": [9]]],
        "screens": [["id": 1, "caption": " The pricing page with three plans. "], ["id": 7, "caption": "Not sent."],
                    ["id": 2, "caption": "  "], ["id": 1, "caption": "Again."]],
    ]
    let provenance = MeetingNotes.Provenance(tool: .codex, model: nil, effort: nil, template: .auto, style: .concise, createdAt: Date(),
                                             seconds: 1, transcriptHash: "", promptVersion: MeetingNotesPrompt.version)
    let notes = try MeetingNotesPrompt.notes(from: JSONSerialization.data(withJSONObject: answer), input: sent, known: [], provenance: provenance)
    #expect(notes.sections.map(\.screens) == [[2, 1], nil])
    #expect(notes.screens == [MeetingNotes.ScreenNote(id: 1, caption: "The pricing page with three plans.")])

    // Notes written without screens stay without them, whatever the answer says.
    let plain = try MeetingNotesPrompt.notes(from: JSONSerialization.data(withJSONObject: answer), input: input([]), known: [],
                                             provenance: provenance)
    #expect(plain.screens == nil && plain.sections.allSatisfy { $0.screens == nil })
}

@Test func screensAreSentAsSmallerJPEGsAndAnUnreadableOneIsLeftOut() throws {
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let heic = directory.appendingPathComponent("001.heic")
    let context = try #require(CGContext(data: nil, width: 3200, height: 1800, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 3200, height: 1800))
    let destination = try #require(CGImageDestinationCreateWithURL(heic as CFURL, "public.heic" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    #expect(CGImageDestinationFinalize(destination))

    let scratch = directory.appendingPathComponent("scratch", isDirectory: true)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    let images = NotesTools.images([.init(label: "[F1]", url: directory.appendingPathComponent("missing.heic")), .init(label: "[F2]", url: heic)],
                                   into: scratch)
    #expect(images.map(\.label) == ["[F2]"])
    let url = try #require(images.first?.url)
    #expect(url.deletingLastPathComponent().standardizedFileURL == scratch.standardizedFileURL && url.pathExtension == "jpg")
    let properties = try #require(CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithURL(url as CFURL, nil)!, 0, nil) as? [CFString: Any])
    #expect(properties[kCGImagePropertyPixelWidth] as? Int == 1600 && properties[kCGImagePropertyPixelHeight] as? Int == 900)
}

@Test func claudeCodeTakesScreensAsOneStreamMessage() throws {
    var request = NotesModelRequest(instructions: "rules", input: "meeting", model: "fable", effort: "low")
    let plain = ClaudeCodeCLI.arguments(request)
    #expect(plain.contains("json") && !plain.contains("--verbose") && !plain.contains("stream-json"))
    request.images = [.init(label: "[F1]", url: URL(fileURLWithPath: "/tmp/one.jpg"))]
    let streamed = ClaudeCodeCLI.arguments(request)
    // Every isolation flag stays; only the formats change.
    #expect(streamed.filter { !["--verbose", "--input-format", "stream-json", "--output-format", "json"].contains($0) }
            == plain.filter { !["--output-format", "json"].contains($0) })
    #expect(streamed.contains("--verbose") && streamed.filter { $0 == "stream-json" }.count == 2)

    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let jpeg = directory.appendingPathComponent("screen-1.jpg")
    try Data([0xFF, 0xD8, 0xFF]).write(to: jpeg)
    let line = ClaudeCodeCLI.message("meeting", images: [.init(label: "[F1]", url: jpeg), .init(label: "[F2]", url: directory.appendingPathComponent("gone.jpg"))])
    #expect(line.last == 0x0A)
    let object = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
    let content = try #require((object["message"] as? [String: Any])?["content"] as? [[String: Any]])
    #expect(content.map { $0["type"] as? String } == ["text", "text", "image"])
    #expect(content[1]["text"] as? String == "[F1]")
    #expect((content[2]["source"] as? [String: String])?["data"] == Data([0xFF, 0xD8, 0xFF]).base64EncodedString())

    let stream = """
    {"type":"system","subtype":"init"}
    {"type":"assistant","message":{}}
    {"type":"result","subtype":"success","is_error":false,"structured_output":{"title":"A"}}
    {"type":"system","subtype":"session_state_changed"}

    """
    let data = try ClaudeCodeCLI.answer(ToolProcess.Result(status: 0, stdout: Data(stream.utf8), stderr: Data()), streamed: true)
    #expect(try JSONSerialization.jsonObject(with: data) as? [String: String] == ["title": "A"])

    // Only an init line, then an exit: the error output says why, not the init line.
    let initOnly = #"{"type":"system","subtype":"init","session_id":"x"}"# + "\n"
    #expect(throws: MeetingNotesError.failed(.claudeCode, "Invalid API key · Please run /login")) {
        try ClaudeCodeCLI.answer(ToolProcess.Result(status: 1, stdout: Data(initOnly.utf8), stderr: Data("Invalid API key · Please run /login\n".utf8)),
                                 streamed: true)
    }
    #expect(throws: MeetingNotesError.failed(.claudeCode, "it stopped without answering (exit 1).")) {
        try ClaudeCodeCLI.answer(ToolProcess.Result(status: 1, stdout: Data(initOnly.utf8), stderr: Data()), streamed: true)
    }
}
