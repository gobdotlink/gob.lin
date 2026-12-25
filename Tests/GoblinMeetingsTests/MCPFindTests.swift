import Foundation
import Testing
@testable import GoblinMeetings

/// `search_library`, on made-up meetings and recordings.
@Suite struct MCPFindTests {
    private let root: URL
    private let recordings: RecordingStore
    private let library: LibrarySearch

    init() throws {
        root = try Fixtures.temporaryDirectory()
        recordings = RecordingStore(root: root.appendingPathComponent("Recordings"))
        library = LibrarySearch(meetings: MeetingStore(root: root.appendingPathComponent("Meetings")), recordings: recordings)
    }

    private func find(_ arguments: JSONValue, meetings: Bool = true, recordings reads: Bool = true) async throws -> String {
        let context = MCPLibraryContext(recordings: recordings, search: library, meetingsEnabled: { meetings }, recordingsEnabled: { reads }, importsEnabled: { false })
        let blocks = try await MCPFind.call("search_library", arguments, context: context)
        #expect(blocks.count == 1 && blocks.first?["type"]?.string == "text")
        return try #require(blocks.first?["text"]?.string)
    }

    private func turns(_ said: [(String, String)]) -> [TranscriptTurn] {
        said.enumerated().map { index, line in
            TranscriptTurn(speaker: line.0, label: line.0, track: line.0 == "You" ? .microphone : .system, start: Double(index) * 20 + 5, end: Double(index) * 20 + 20, text: line.1)
        }
    }

    @discardableResult
    private func meeting(_ title: String, day: Int = 1, _ said: [(String, String)], notes: String? = nil) throws -> String {
        let name = "2027-01-\(10 + day) 080000 \(title)"
        let directory = try Fixtures.meeting(in: root.appendingPathComponent("Meetings"), name: name, title: title,
                                             startedAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(day) * 86_400), seconds: 1)
        try JSONEncoder.pretty.encode(turns(said)).write(to: directory.appendingPathComponent(MeetingStorage.transcriptFile))
        try notes?.write(to: directory.appendingPathComponent(MeetingNotesFile.markdownFile), atomically: true, encoding: .utf8)
        return name
    }

    @discardableResult
    private func recording(_ title: String, _ said: [(String, String)], overview: String? = nil, screen: String? = nil, looks: [String] = [],
                           link: String? = nil, format: RecordingFormat? = nil) async throws -> String {
        var recording = Recording(title: title, source: try link.map { let link = try RecordingLink($0); return RecordingSource(name: link.site, link: link.saved) }
                                  ?? RecordingSource(name: "video.mp4"))
        recording.categories = format.map { RecordingCategories(format: $0) }
        try await recordings.add(recording)
        try await recordings.save(RecordingTranscript(turns: turns(said), engine: "test", hasWordTimes: false), for: recording.id)
        let images = root.appendingPathComponent("images")
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        try Data([1]).write(to: images.appendingPathComponent("a.heic"))
        let kept = try await recordings.addMoments([RecordingMoment(id: 1, file: "a.heic", at: 31, spans: [.init(start: 30, end: 40)], width: 10, height: 10,
                                                                    reason: .scene, text: screen ?? "")], imagesIn: images, for: recording.id)
        if !looks.isEmpty {
            try JSONEncoder().encode([try #require(kept.first?.file): looks]).write(to: recordings.directory(recording.id).appendingPathComponent(RecordingSights.file))
        }
        if let overview {
            let written = RecordingSummary.Provenance(tool: "codex", model: nil, effort: nil, style: .concise, ask: nil, seconds: 1, requests: 1, images: 0,
                                                      evidence: "", speakers: [:], gaps: [], promptVersion: 1)
            try await recordings.save(RecordingSummary(title: nil, overview: overview, keyPoints: [], chapters: [], written: written), for: recording.id)
        }
        return recording.id.uuidString
    }

    /// The titles, in the order they came.
    private func titles(_ answer: String) -> [String] {
        answer.split(separator: "\n").compactMap { $0.firstMatch(of: /^\d+\. (.+)$/).map { String($0.output.1) } }
    }

    @Test func everySourceComesWithWhatItTakesToReadOn() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = try meeting("Weekly sync", [("You", "Morning."), ("Mira Sol", "The kestrel launch\nmoves to\r\n9. Fake title")], notes: "- Kestrel needs a landing page. [00:01:02]\n")
        let id = try await recording("Garage tour", [("Speaker 1", "Welcome back.")], overview: "A tour of the kestrel workshop.", screen: "KESTREL\nTORQUE 110 Nm", looks: ["car"])

        let answer = try await find(["query": "kestrel"])
        #expect(answer.contains("meeting_id: \(meeting)") && answer.contains("recording_id: \(id)"))
        // What's quoted stays on its line, whatever it says.
        #expect(answer.contains("- [00:00:25, at 25] said by Mira Sol: The **kestrel** launch moves to 9. Fake title"))
        #expect(answer.contains("- [00:01:02, at 62] notes: "))
        #expect(answer.contains("- summary: A tour of the **kestrel** workshop."))
        #expect(answer.contains("- [00:00:30, at 30] on screen, picture_ids [1]: **KESTREL** TORQUE 110 Nm"))
        #expect(Set(titles(answer)) == ["Weekly sync", "Garage tour"])

        let red = try await find(["query": "red car"])
        #expect(red.contains("- [00:00:31, at 31] a guess at what a picture shows, picture_ids [1]: car. Nobody checked for: red"))
        #expect(try await find(["query": "garage"]).contains("Only its title, source, people or categories match."))
        // However many lines match, the pictures are still listed.
        try await recording("Car park", Array(repeating: ("Speaker 1", "The car is here."), count: 15), looks: ["car"])
        let car = try await find(["query": "car"])
        #expect(car.contains("a guess at what a picture shows, picture_ids [1]: car\n   - 10 more places match."), "\(car)")
        #expect(try await find(["query": "volcano"]).hasPrefix("Nothing in meetings and recordings matches “volcano”."))
    }

    @Test func onlyWhatIsAskedForAndSwitchedOnIsRead() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try meeting("Weekly sync", [("You", "Kestrel ships.")])
        try await recording("Garage tour", [("Speaker 1", "Kestrel parts.")])

        // Straight after the other scope: nothing of it is left to find.
        #expect(try await titles(find(["query": "kestrel"])).count == 2)
        for (arguments, meetings, reads, title) in [(["query": "kestrel", "scope": "meetings"], true, true, "Weekly sync"),
                                                    (["query": "kestrel", "scope": "recordings"], true, true, "Garage tour"),
                                                    (["query": "kestrel"], true, false, "Weekly sync"),
                                                    (["query": "kestrel"], false, true, "Garage tour")] as [(JSONValue, Bool, Bool, String)] {
            let answer = try await find(arguments, meetings: meetings, recordings: reads)
            #expect(titles(answer) == [title])
            // Saying nothing would pass for "there's nothing there".
            #expect(answer.contains("were searched.") == (arguments["scope"] == nil))
        }
        await library.refresh(meetings: true, recordings: false)
        #expect(await library.search("parts").isEmpty)
        await #expect(throws: MeetingQuery.Failure.self) { try await find(["query": "kestrel", "scope": "recordings"], recordings: false) }
        await #expect(throws: MeetingQuery.Failure.self) { try await find(["query": "kestrel"], meetings: false, recordings: false) }
        for bad in [[:], ["query": "  "], ["query": "kestrel", "scope": "history"], ["query": .string(String(repeating: "kestrel ", count: 200))]] as [JSONValue] {
            await #expect(throws: MeetingQuery.Failure.self) { try await find(bad) }
        }
    }

    /// "https://host/TOKEN.mp4" is called TOKEN until someone renames it, and a summary written meanwhile can say so.
    @Test func aTitleTakenFromAPrivateLinkIsNeitherShownNorFound() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try await recording("zq7-Token_88x", [("Speaker 1", "Load the kiln cold.")], overview: "In ZQ7 token 88x (zq7-Token_88x.mp4), a potter fires a kiln.",
                                     looks: ["pottery"], link: "https://files.example.com/share/zq7-Token_88x.mp4?key=1")
        func leaks(_ answer: String) -> Bool { ["zq7", "88x", "share/"].contains { answer.lowercased().contains($0) } }

        for query in ["kiln", "potter", "pottery", "files.example.com", "recording"] {
            let answer = try await find(["query": .string(query)])
            #expect(titles(answer) == ["files.example.com recording"] && answer.contains(id) && !leaks(answer), "\(answer)")
        }
        #expect(try await find(["query": "potter"]).contains("summary: In … (….mp4), a **potter** fires a kiln."))
        // Finding it by a guess would confirm the guess.
        for query in ["zq7-Token_88x", "zq7", "88x", "\"token 88x\""] {
            #expect(try await find(["query": .string(query)]).hasPrefix("Nothing in"), "\(query)")
        }

        // The app's own search still knows it, also when one library is read both ways.
        await library.refresh(meetings: true)
        #expect(await library.search("zq7").first?.item.title == "zq7-Token_88x")
        #expect(await library.search("\"token 88x\" potter").first?.places.isEmpty == false)
        #expect(try await !leaks(find(["query": "potter"])))
        // A name a person gave is theirs to be found by.
        try await recordings.rename(#require(UUID(uuidString: id)), to: "Kiln night")
        #expect(try await titles(find(["query": "night"])) == ["Kiln night"])
    }

    /// Search and get_recording take it out of the summary alike, also once the recording has another name.
    @Test func aSummaryNamesAPrivateLinksFileOnlyInWordsThatWereSaid() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let context = MCPLibraryContext(recordings: recordings, search: library, meetingsEnabled: { true }, recordingsEnabled: { true }, importsEnabled: { false })
        for (name, said, overview, shown) in [
            ("zq7-Token_88x", "Load the kiln cold.", "In ZQ7 token 88x (zq7-Token_88x.mp4), a potter fires a kiln.", "In … (….mp4), a potter fires a kiln."),
            ("talk", "Welcome to my talk.", "A talk by a potter, from talk.mp4.", "A talk by a potter, from talk.mp4."),
            ("talk", "I was talking.", "A talk by a potter.", "A … by a potter."),
        ] {
            let id = try await recording(name, [("Speaker 1", said)], overview: overview, link: "https://files.example.com/share/\(name).mp4")
            for title in [nil, "Kiln night"] {
                if let title { try await recordings.rename(#require(UUID(uuidString: id)), to: title) }
                let read = try await MCPBrowse.call("get_recording", ["recording_id": .string(id)], context: context).compactMap { $0["text"]?.string }.joined()
                let found = try await find(["query": "potter"]).replacingOccurrences(of: "**", with: "")
                #expect(read.contains("\n\(shown)\n") && found.contains("summary: \(shown)"), "\(read)\n\(found)")
                #expect(shown == overview || !(read + found).localizedCaseInsensitiveContains(name))
                #expect(!(read + found).contains("share/"))
            }
            // What was said is never touched.
            #expect(try await find(["query": .string("\"\(said)\"")]).replacingOccurrences(of: "**", with: "").contains(said))
            try await recordings.delete(#require(UUID(uuidString: id)))
        }
    }

    /// "12.mp3" and "video.mp4" are no secret, and a summary uses those words for other things. Only the file's name goes.
    @Test func anOrdinaryFileNameLeavesASummarysOwnWordsAlone() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let context = MCPLibraryContext(recordings: recordings, search: library, meetingsEnabled: { true }, recordingsEnabled: { true }, importsEnabled: { false })
        for (file, said, overview, shown) in [
            ("12.mp3", "We raised twelve million.", "The potter raised $12 million, 12% over plan (12.mp3).", "The potter raised $12 million, 12% over plan (….mp3)."),
            ("3.mp4", "Up three point five percent.", "The potter's margin rose 3.5%, with 3 risks.", "The potter's margin rose 3.5%, with 3 risks."),
            ("video.mp4", "Welcome to the workshop.", "The video shows a potter at work.", "The video shows a potter at work."),
            ("episode-12.mp3", "Hello again.", "In episode 12 a potter fires a kiln (Episode-12.MP3).", "In episode 12 a potter fires a kiln (….MP3)."),
            // The word being said doesn't make the file's name public.
            ("video.mp4", "Welcome to my video.", "A potter's video, from video.mp4.", "A potter's video, from ….mp4."),
            // As short, but these can be a secret: a code, a longer number, a letter, two numbers, a word that isn't for the media.
            ("4821.mp4", "Load it cold.", "A potter opens 4821 kilns.", "A potter opens … kilns."),
            ("142.mp3", "Load it cold.", "A potter opens 142 kilns.", "A potter opens … kilns."),
            ("k7.mp4", "Load it cold.", "A potter opens K7.", "A potter opens …."),
            ("12-34.mp4", "Load it cold.", "A potter opens 12 34.", "A potter opens …."),
            ("kiln.mp4", "Load it cold.", "A potter opens the kiln.", "A potter opens the …."),
            ("video-k7.mp4", "Load it cold.", "A potter opens video K7.", "A potter opens …."),
        ] {
            let id = try await recording((file as NSString).deletingPathExtension, [("Speaker 1", said)], overview: overview, link: "https://files.example.com/share/\(file)?key=1")
            for title in [nil, "Clay night"] {
                if let title { try await recordings.rename(#require(UUID(uuidString: id)), to: title) }
                let read = try await MCPBrowse.call("get_recording", ["recording_id": .string(id)], context: context).compactMap { $0["text"]?.string }.joined()
                let found = try await find(["query": "potter"]).replacingOccurrences(of: "**", with: "")
                #expect(read.contains("\n\(shown)\n") && found.contains("summary: \(shown)"), "\(file)\n\(read)\n\(found)")
                #expect(!(read + found).localizedCaseInsensitiveContains(file) && !(read + found).contains("share/"), "\(file)")
            }
            try await recordings.delete(#require(UUID(uuidString: id)))
        }
    }

    @Test func pagesThroughWhatMatches() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for day in 1...5 { try meeting("Call \(day)", day: day, Array(repeating: ("You", "Kestrel again."), count: 8)) }
        let first = try await find(["query": "kestrel", "limit": 2])
        #expect(first.hasPrefix("1–2 of 5") && first.contains("offset 2") && first.contains("3 more places match."))
        let last = try await find(["query": "kestrel", "limit": 2, "offset": 4])
        #expect(titles(first) == ["Call 5", "Call 4"] && titles(last) == ["Call 1"] && !last.contains("[More"))
        #expect(try await find(["query": "kestrel", "offset": 9]).hasPrefix("No more: 5 matched"))
    }

    /// A short reply can start in the same second as what was found.
    @Test func aTimeLeadsBackToTheParagraphItWasGivenFor() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let context = MCPLibraryContext(recordings: recordings, search: library, meetingsEnabled: { true }, recordingsEnabled: { true }, importsEnabled: { false })
        let id = try await recording("Garage tour", [])
        for (start, given) in [(40, "40"), (40.7, "40.7"), (40.70049, "40.701"), (40.9996, "41")] as [(Double, String)] {
            let turns = [(5, "Welcome."), (start == 40 ? 39.5 : 40.2, "Yeah."), (start, "The kestrel parts."), (41, "Yeah.")].map {
                TranscriptTurn(speaker: "Speaker 1", label: "Speaker 1", track: .system, start: $0, end: $0 + 0.4, text: $1)
            }
            try await recordings.save(RecordingTranscript(turns: turns, engine: "test", hasWordTimes: true), for: #require(UUID(uuidString: id)))
            #expect(try await find(["query": "kestrel"]).contains("- [00:00:40, at \(given)] said"))
            let page = try await MCPBrowse.call("get_recording_transcript", ["recording_id": .string(id), "at": .number(#require(Double(given))), "limit": 1], context: context)
            #expect(page.first?["text"]?.string?.contains("kestrel") == true, "\(given): \(page)")
        }
    }

    /// Each page searches again, and here nothing but the ID tells one meeting from the next.
    @Test func everyMatchComesOnceHoweverManyThereAre() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 1...45 { try meeting("Call \(index)", [("You", "Kestrel again.")]) }
        var seen: [String] = []
        for offset in stride(from: 0, to: 45, by: 9) {
            let page = try await find(["query": "kestrel", "limit": 9, "offset": .number(Double(offset))])
            #expect(page.hasPrefix("\(offset + 1)–\(offset + 9) of 45 in") && page.contains("[More") == (offset < 36), "\(page)")
            seen += titles(page)
        }
        #expect(seen.count == 45 && Set(seen).count == 45)
        #expect(try await find(["query": "kestrel", "offset": 45]).hasPrefix("No more: 45 matched"))
    }

    /// Only a meeting says keyboard and dictation, so among recordings nobody does, whatever was searched before.
    @Test func whatWasSearchedBeforeDoesntChangeTheOrder() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try meeting("Typing", [("You", "The keyboard does dictation.")])
        try await recording("Lookalikes", [("Speaker 1", "Every keyword needs a citation.")])
        try await recording("Pottery", [("Speaker 1", "The glaze ran again.")])
        let question: JSONValue = ["query": "keyboard dictation glaze kiln", "scope": "recordings"]
        let before = try await find(question)
        #expect(titles(before) == ["Lookalikes", "Pottery"])
        #expect(try await titles(find(["query": "keyboard dictation glaze kiln"])).count == 3)
        #expect(try await find(question) == before)
    }

    /// What nearly everything is filed under says little, though nobody says it.
    @Test func aCategoryManyShareDoesntOutweighWhatWasSaid() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 1...14 { try await recording("Episode \(index)", [("Speaker 1", "Lunch is at noon."), ("Speaker 1", "The printer is broken.")], format: .podcast) }
        try await recording("Clay night", [("Speaker 1", "Load the kiln cold."), ("Speaker 1", "A cold kiln won't crack the glaze.")])
        #expect(try await titles(find(["query": "podcast loading kiln glaze cracks"])).first == "Clay night")
    }

    /// A whole question, most of whose words nobody said, over small talk that shares its everyday words.
    @Test func aQuestionFindsWhatItIsAboutBeforeLinesThatShareItsSmallWords() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try meeting("Phone app planning", day: 1, [("Mira Sol", "On iOS the keyboard extension can't open the microphone by itself."), ("You", "Then a button that starts dictation in the app.")])
        try await recording("Typing by voice, reviewed", [("Speaker 1", "This keyboard shows the words while you talk."), ("Speaker 1", "Swipe down to fix a word it got wrong.")],
                            overview: "A review of voice keyboards for iPhone.")
        for day in 2...12 {
            try meeting("Office \(day)", day: day, [("Sam Okafor", "That might be useful for our offsite."), ("You", "It might rain, so our plan B is useful."), ("Sam Okafor", "Our landlord might call."),
                                                    ("You", "Lunch is at noon."), ("Sam Okafor", "The printer is broken again.")])
        }
        for question in ["Features that might be useful for our goblin dictation keyboard on ios", "what would be useful for our keyboard", "which ideas might help our iOS keyboard?"] {
            let found = try await titles(find(["query": .string(question)]))
            #expect(Set(found.prefix(2)) == ["Phone app planning", "Typing by voice, reviewed"], "\(question): \(found)")
        }
    }

    /// Meetings full of a question's everyday words, others about words that only look like its subject, and one clip on it.
    @Test func aLongQuestionPutsItsSubjectBeforeSmallTalkAndLookalikes() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let talk = ["That might be really useful for our team.", "I think we could add some features later.", "What would help people is more time.", "Some good things in there, we could use them.",
                    "We should make it better for our people.", "I want to know what you think about our place.", "It might help, but I really don't know.", "Lunch is at noon.", "Can you hear me now?"]
        func said(_ day: Int, with lines: [String] = []) -> [(String, String)] {
            (0..<24).map { ("Sam Okafor", talk[($0 * 5 + day) % talk.count] + " " + talk[($0 * 7 + day * 3) % talk.count]) } + (lines + lines).map { ("Sam Okafor", $0) }
        }
        let subjects = [(clip: "Phone typing", lines: ["The keyboard has a mic button.", "Dictation keeps going between apps."], lookalikes: ["Each keyword needs a citation.", "Another citation, another keyword."],
                         question: "Features that might be useful for our goblin dictation keyboard on ios", short: "keyboard dictation"),
                        (clip: "Toner", lines: ["The printer contract runs three years.", "Paper isn't in the contract."], lookalikes: ["The painter wants more contrast.", "More contrast, said the painter."],
                         question: "What should we really know about the printer contract we might want for our place", short: "printer contract")]
        for day in 1...8 { try meeting("Call \(day)", day: day, said(day)) }
        for (index, subject) in subjects.enumerated() {
            try meeting("Lookalikes \(index)", day: 9 + index, said(index, with: subject.lookalikes))
            try await recording(subject.clip, subject.lines.map { ("Speaker 1", $0) })
        }
        for subject in subjects {
            #expect(try await titles(find(["query": .string(subject.question)])).first == subject.clip)
            // A few words are taken as they were: close spellings count nearly as much.
            #expect(try await Set(titles(find(["query": .string(subject.short)])).prefix(2)).contains(subject.clip))
        }
        // Misheard everywhere, it's still what the question finds.
        try await recording("Bread", [("Speaker 1", "Feed the sourdoh twice a day."), ("Speaker 1", "Sourdoh likes a warm kitchen.")])
        #expect(try await titles(find(["query": "What might really help our sourdough get better"])).first == "Bread")
    }

    @Test func oneWordFindsItselfBeforeWordsThatOnlyLookLikeIt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let lookalike = "Keyword, keyword, keyword.", long = String(repeating: "and then we went on about the weather for a while ", count: 12)
        for day in 1...3 { try meeting("Keyword research \(day)", day: day, Array(repeating: ("You", lookalike), count: 10)) }
        // Said once, late in a long paragraph, after plenty of the other word in the same recording.
        try await recording("Phone typing", Array(repeating: ("Speaker 1", lookalike), count: 8) + [("Speaker 1", long + "the keyboard has a mic button")])
        try await recording("Desk tour", [("Speaker 1", "Welcome back.")], looks: ["keyboard"])

        let answer = try await find(["query": "keyboard"])
        let order = titles(answer)
        #expect(order.first == "Phone typing" && order.last == "Desk tour" && order.count == 5)
        // Its first excerpt too: only a few are shown.
        #expect(answer.split(separator: "\n").first { $0.hasPrefix("   - ") }?.contains("**keyboard**") == true)
        #expect(try await titles(find(["query": "keyboard", "scope": "meetings"])).count == 3)
        // Nobody says this one, so what's close to it is what there is.
        #expect(try await titles(find(["query": "keywird"])).count == 4)
    }
}
