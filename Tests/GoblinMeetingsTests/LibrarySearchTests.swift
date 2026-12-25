import Foundation
import Testing
@testable import GoblinMeetings

@Suite struct LibrarySearchTests {
    private let root: URL
    private let library: LibrarySearch
    private let recordings: RecordingStore

    init() throws {
        root = try Fixtures.temporaryDirectory()
        recordings = RecordingStore(root: root.appendingPathComponent("Recordings"))
        library = LibrarySearch(meetings: MeetingStore(root: root.appendingPathComponent("Meetings")), recordings: recordings)
    }

    private func turn(_ speaker: String, _ text: String, _ start: Double) -> TranscriptTurn {
        TranscriptTurn(speaker: speaker, label: speaker, track: speaker == "You" ? .microphone : .system, start: start, end: start + 5, text: text)
    }

    @discardableResult
    private func meeting(_ title: String, day: Int, _ turns: [TranscriptTurn], notes: String? = nil) throws -> LibraryItemID {
        let name = "2027-01-\(10 + day) 080000 \(title)"
        let directory = try Fixtures.meeting(in: root.appendingPathComponent("Meetings"), name: name, title: title,
                                             startedAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(day) * 86_400), seconds: 1)
        try JSONEncoder.pretty.encode(turns).write(to: directory.appendingPathComponent(MeetingStorage.transcriptFile))
        try notes?.write(to: directory.appendingPathComponent(MeetingNotesFile.markdownFile), atomically: true, encoding: .utf8)
        try Fixtures.age(directory)
        return .meeting(name)
    }

    /// A video with one voice, a summary, and a picture nobody read out.
    private func video() async throws -> LibraryItemID {
        let recording = Recording(title: "Garage tour", source: RecordingSource(name: "tour.mp4"))
        try await recordings.add(recording)
        try await recordings.save(RecordingTranscript(turns: [turn("Speaker 1", "Welcome back, this is where I keep the tools.", 4)], engine: "test", hasWordTimes: false), for: recording.id)
        let images = root.appendingPathComponent("images")
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        try Data([1]).write(to: images.appendingPathComponent("a.heic"))
        try await recordings.addMoments([RecordingMoment(id: 1, file: "a.heic", at: 31, spans: [.init(start: 30, end: 40)], width: 10, height: 10, reason: .scene,
                                                         text: "TORQUE\nSETTINGS 110 Nm")], imagesIn: images, for: recording.id)
        let provenance = RecordingSummary.Provenance(tool: "codex", model: nil, effort: nil, style: .concise, ask: nil, seconds: 1, requests: 1, images: 0,
                                                     evidence: "", speakers: ["S1": "Speaker 1"], gaps: [], promptVersion: 1)
        try await recordings.save(RecordingSummary(title: nil, overview: "A walk through a home workshop.", keyPoints: [.init(text: "[S1] stores wrenches by size", at: 12)],
                                                   chapters: [], written: provenance), for: recording.id)
        try await recordings.nameSpeaker(recording.id, label: "Speaker 1", "Dana Reyes")
        return .recording(recording.id)
    }

    private func texts(_ result: LibraryResult?) -> [String] { result?.places.map { $0.excerpt.map(\.text).joined() } ?? [] }

    @Test func whatIsntAVoiceIsFoundWithoutASpeaker() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        guard case .recording(let id) = try await video() else { return }
        let turns = [("Speaker 1", "Thanks for watching."), ("Speaker 2", "Ooh, la la evermore.")].enumerated().map { index, said in
            TranscriptTurn(speaker: said.0, label: said.0, track: .system, start: Double(index) * 5, end: Double(index) * 5 + 4, text: said.1)
        }
        try await recordings.save(RecordingTranscript(turns: turns, engine: "scripted", hasWordTimes: true), for: id)
        await library.refresh(meetings: true)
        #expect(await library.search("evermore").first?.places.first?.speaker == "Speaker 2")
        // Read again for the mark alone.
        try await recordings.markNotVoices(id, ["Speaker 2"], true)
        await library.refresh(meetings: true)
        let place = try #require(await library.search("evermore").first?.places.first)
        #expect(place.speaker == nil && place.at == 5)
        #expect(await library.search("watching").first?.places.first?.speaker == "Speaker 1")
        // Joined to another voice first, it doesn't lend the recording that voice's name.
        try await recordings.nameSpeaker(id, label: "Speaker 2", "Speaker 3")
        await library.refresh(meetings: true)
        #expect(await library.search("evermore").first?.item.people == [])
    }

    @Test func findsEverySourceInBothKindsWithItsMoment() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let weekly = try meeting("Weekly sync", day: 1, [turn("Mira Sol", "The pricing page isn't ready.", 62)], notes: "## Decisions\n- **Launch** Kestrel on Thursday. [00:01:02]\n")
        let garage = try await video()
        await library.refresh(meetings: true)

        let said = try #require(await library.search("pricing").first)
        #expect(said.id == weekly && said.places.first?.source == .transcript && said.places.first?.at == 62 && said.places.first?.speaker == "Mira Sol")
        #expect(said.places.first?.excerpt.filter(\.isMatch).map(\.text) == ["pricing"])
        let noted = try #require(await library.search("kestrel").first)
        #expect(noted.places.first?.source == .notes && noted.places.first?.at == 62)
        #expect(texts(noted) == ["Launch Kestrel on Thursday. [00:01:02]"])
        // Only on screen: the picture and when it first showed.
        let shown = try #require(await library.search("torque").first)
        #expect(shown.id == garage && shown.places.first?.source == .screen && shown.places.first?.picture == 1 && shown.places.first?.at == 30)
        // In the summary, with the voice's name in place of its token.
        let summed = try #require(await library.search("wrenches").first)
        #expect(summed.places.first?.source == .summary && summed.places.first?.at == 12)
        #expect(texts(summed) == ["Dana Reyes stores wrenches by size"])
        // A person and a title are found without any line saying them.
        #expect(await library.search("dana").first?.matched == ["Dana Reyes"])
        #expect(await library.search("garage").map(\.id) == [garage])
    }

    @Test func aPersonNarrowsWhatWasSaidWithoutListingEveryLine() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try meeting("Budget", day: 1, [turn("Sam Okafor", "The pricing is fine.", 5)])
        let mira = try meeting("Weekly sync", day: 2, [turn("Mira Sol", "Hello there.", 1), turn("You", "Pricing first.", 8), turn("Mira Sol", "The pricing is fine.", 15)])
        await library.refresh(meetings: true)
        let found = await library.search("mira pricing")
        #expect(found.first?.id == mira)
        #expect(found.first?.places.map(\.at) == [15, 8])
        // What's in quotes needn't share a word with the name.
        #expect(await library.search("\"pricing is\" mira").first?.places.map(\.at) == [15])
        // Her name alone finds the meeting, not each thing she said.
        #expect(await library.search("mira").first?.places.isEmpty == true)
    }

    @Test func matchesWhileTypingForgivesSpellingAndKeepsQuotesExact() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try meeting("Launch", day: 1, [turn("You", "Kestrel ships in the spring.", 3), turn("You", "The spring ships are late.", 9)])
        await library.refresh(meetings: true)
        #expect(await library.search("kest").first?.places.map(\.at) == [3])
        #expect(await library.search("kest ").isEmpty)
        #expect(await library.search("kestral").first?.places.map(\.at) == [3])
        #expect(await library.search("\"spring ships\"").first?.places.map(\.at) == [9])
        #expect(await library.search("\"late kestrel\"").isEmpty)
        #expect(await library.search("  ").isEmpty)
    }

    @Test func followsChangesDeletionsAndAHiddenMeetingsPage() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let turns = [turn("You", "Nothing about birds.", 3)]
        let id = try meeting("Launch", day: 1, turns)
        await library.refresh(meetings: true)
        #expect(await library.search("kestrel").isEmpty)
        guard case .meeting(let name) = id else { return }
        let directory = root.appendingPathComponent("Meetings").appendingPathComponent(name)
        try JSONEncoder.pretty.encode(turns + [turn("You", "Kestrel.", 9)]).write(to: directory.appendingPathComponent(MeetingStorage.transcriptFile))
        await library.refresh(meetings: true)
        #expect(await library.search("kestrel").map(\.id) == [id])
        await library.refresh(meetings: false)
        #expect(await library.search("kestrel").isEmpty)
        await library.refresh(meetings: true)
        try FileManager.default.removeItem(at: directory)
        await library.refresh(meetings: true)
        #expect(await library.isEmpty)
    }

    @Test func whatPicturesLookLikeComesLastAndSaysWhatWasNotChecked() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        guard case .recording(let id) = try await video() else { return }
        let picture = try #require(await recordings.moments(id).first?.file)
        func look(_ things: [String]) throws {
            try JSONEncoder().encode([picture: things]).write(to: recordings.directory(id).appendingPathComponent(RecordingSights.file))
        }
        let said = try meeting("Weekly sync", day: 1, [turn("You", "The car park is closed.", 3), turn("You", "It wants a card.", 9)])
        await library.refresh(meetings: true)
        #expect(await library.search("car").map(\.id) == [said])
        #expect(await library.search("car").first?.places.map(\.at) == [3])

        // Pictures are looked at some time after the rest was read, and nothing else changes when they have been.
        try look(["car", "red wine", "baby seat"])
        await library.refresh(meetings: true)
        let cars = await library.search("car")
        #expect(cars.map(\.id) == [said, .recording(id)])
        let place = try #require(cars.last?.places.first)
        #expect(place.source == .sight && place.picture == 1 && place.at == 31 && place.excerpt.map(\.text) == ["car"] && place.unchecked.isEmpty)
        // The colour is nobody's claim, not even with red wine on the same picture, and quotes ask for the whole of it.
        let red = await library.search("red car").last
        #expect(red?.id == .recording(id) && red?.places.map(\.unchecked) == [["red"]] && texts(red) == ["car"])
        #expect(await library.search("\"red car\"").isEmpty)
        #expect(await library.search("red wine").last?.places.first?.unchecked == [])
        // No near-misses, no starts of words, no "baby" for a baby seat, and nothing for one word of many.
        for words in ["ca", "carr", "baby", "win", "who parked the car outside my office"] {
            #expect(!(await library.search(words).contains { $0.places.contains { $0.source == .sight } }), "\(words)")
        }
        // A guess never goes to a model.
        #expect(await library.shortlist(["wine", "seat"], limit: 40, characters: 400).isEmpty)

        try look(["sailboat"])
        await library.refresh(meetings: true)
        #expect(await library.search("sailboat").map(\.id) == [.recording(id)])
        #expect(await library.search("car").map(\.id) == [said])
    }

    @Test func aWordInAVoicesLabelIsAWordOfItsOwn() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let budget = try meeting("Monday", day: 1, [turn("Speaker 1", "The budget is fine.", 3), turn("Speaker 2", "Good.", 9)])
        try meeting("Tuesday", day: 2, [turn("You", "Put me on speakerphone.", 3)])
        await library.refresh(meetings: true)
        #expect(await library.search("budget speaker").map(\.id) == [budget])
    }

    @Test func categoriesFindARecordingAndFollowEdits() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        guard case .recording(let id) = try await video() else { return }
        try meeting("Weekly sync", day: 1, [turn("You", "Nothing to do with it.", 3)])
        try await recordings.setFormat(.review, of: id)
        for topic in ["Cars", "Gaming"] { try await recordings.setTopic(topic, true, of: id) }
        await library.refresh(meetings: true)
        let cars = await library.search("cars")
        #expect(cars.map(\.id) == [.recording(id)] && cars.first?.matched == ["Cars"] && cars.first?.places.isEmpty == true)
        #expect(await library.search("gaming review").first?.matched == ["Review", "Gaming"])
        // Hidden in the list, whatever its words are.
        var filter = RecordingCategoryFilter()
        filter.hide(.topic("Gaming"), true)
        #expect(try await !filter.matches(recordings.recording(id)))

        // Nothing it's read from changes with its categories, and it's found by the ones it has now.
        try await recordings.setTopic("Gaming", false, of: id)
        await library.refresh(meetings: true)
        #expect(await library.search("gaming").isEmpty)
        #expect(await library.search("cars").map(\.id) == [.recording(id)])
        #expect(try await filter.matches(recordings.recording(id)))
    }

    // MARK: By meaning

    private let settings = NotesSettings(tool: .codex, model: "test")

    /// Answers the two requests in turn, and keeps what was sent.
    private actor Model {
        var sent: [String] = []
        let answers: [String]
        init(_ answers: [String]) { self.answers = answers }
        func answer(_ request: NotesModelRequest) async throws -> Data {
            guard await request.proceed() else { throw CancellationError() }
            sent.append(request.instructions + request.input)
            return Data(answers[sent.count - 1].utf8)
        }
    }

    @Test func meaningFindsALineThatSharesNoWordAndSendsOnlyTheQuestionAndClosestExcerpts() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try meeting("Tuesday call", day: 1, [turn("Mira Sol", "Friday is my last day, I accepted an offer somewhere else.", 40)])
        try meeting("Secret merger", day: 2, [turn("Sam Okafor", "Lawyers are drafting papers.", 5)])
        await library.refresh(meetings: true)
        #expect(await library.search("who is quitting").isEmpty)

        let model = Model([#"{"wordings":["my last day","accepted an offer"]}"#, #"{"matches":[1,1,0,99]}"#])
        let found = try await LibraryMeaning.find("who is quitting", in: library, settings: settings, runner: { try await model.answer($0) })
        #expect(found.map(\.id) == [id] && found.first?.places.map(\.at) == [40])
        let sent = await model.sent
        #expect(sent.count == 2)
        #expect(sent[0].contains("who is quitting") && !sent[0].contains("Tuesday") && !sent[0].contains("Mira") && !sent[0].contains("last day"))
        #expect(sent[1].contains("accepted an offer") && !sent.joined().contains("merger") && !sent.joined().contains("Lawyers"))
    }

    @Test func meaningNeverSendsWhatWasDeletedMeanwhile() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let meetings = root.appendingPathComponent("Meetings"), library = library, settings = settings
        for (day, title) in ["Alpha", "Beta"].enumerated() { try meeting(title, day: day, [turn("You", "The \(title) offer is ready.", 3)]) }
        await library.refresh(meetings: true)
        @Sendable func delete(_ title: String) throws {
            for folder in try FileManager.default.contentsOfDirectory(at: meetings, includingPropertiesForKeys: nil) where folder.lastPathComponent.hasSuffix(title) {
                try FileManager.default.removeItem(at: folder)
            }
        }
        // One goes while the question is out, so only the other is picked from.
        let model = Model([#"{"wordings":["offer"]}"#, #"{"matches":[1]}"#])
        let found = try await LibraryMeaning.find("bid", in: library, settings: settings, runner: { request in
            let answer = try await model.answer(request)
            try delete("Alpha")
            return answer
        }, reread: { await library.refresh(meetings: true) })
        let sent = await model.sent
        #expect(found.map(\.item.title) == ["Beta"] && sent.count == 2 && !sent[1].contains("Alpha"))

        // One goes while the tool starts with it in hand.
        let late = Model([#"{"wordings":["offer"]}"#, #"{"matches":[]}"#])
        await #expect(throws: CancellationError.self) {
            try await LibraryMeaning.find("bid", in: library, settings: settings, runner: { request in
                if request.input.contains("Beta") { try delete("Beta") }
                return try await late.answer(request)
            }, reread: { await library.refresh(meetings: true) })
        }
        #expect(await late.sent.count == 1)
    }

    @Test func meaningNeverSendsAScreenDeletedMeanwhile() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let library = library, settings = settings
        guard case .meeting(let name) = try meeting("Alpha", day: 1, [turn("You", "The offer is ready.", 3)]) else { return }
        let directory = root.appendingPathComponent("Meetings").appendingPathComponent(name)
        try MeetingScreens.save([MeetingScreen(id: 1, file: "001.heic", spans: [.init(start: 3, end: 9)], sharer: nil, source: "Zoom", width: 10, height: 10,
                                               text: "Offer: ninety")], to: directory)
        await library.refresh(meetings: true)
        #expect(await library.search("offer").first?.places.count == 2)

        // The meeting stays, so only the screen's own place tells. It goes while the tool starts with its text in hand.
        let model = Model([#"{"wordings":["offer"]}"#, #"{"matches":[]}"#])
        await #expect(throws: CancellationError.self) {
            try await LibraryMeaning.find("bid", in: library, settings: settings, runner: { request in
                if request.input.contains("ninety") { try MeetingScreens.save([], to: directory) }
                return try await model.answer(request)
            }, reread: { await library.refresh(meetings: true) })
        }
        #expect(await model.sent.count == 1)
    }

    @Test func whatWasFoundLosesOnlyThePlacesThatAreGone() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try meeting("Alpha", day: 1, [turn("You", "The torque is fine.", 3)])
        guard case .recording(let id) = try await video() else { return }
        await library.refresh(meetings: true)
        let found = await library.search("torque")
        #expect(await library.remaining(found) == found && found.count == 2)
        try JSONEncoder().encode([RecordingMoment]()).write(to: recordings.directory(id).appendingPathComponent(RecordingStore.momentsFile))
        await library.refresh(meetings: true)
        #expect(await library.remaining(found).map(\.item.title) == ["Alpha"])
    }

    @Test func meaningStopsWhenNothingIsCloseOrItIsNoLongerWanted() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try meeting("Tuesday call", day: 1, (0..<120).map { turn("You", "Offer number \($0) " + String(repeating: "and so on ", count: 80), Double($0)) })
        await library.refresh(meetings: true)
        let nothing = Model([#"{"wordings":["volcano"]}"#])
        #expect(try await LibraryMeaning.find("lava?", in: library, settings: settings, runner: { try await nothing.answer($0) }).isEmpty)
        #expect(await nothing.sent.count == 1)

        let refused = Model([])
        await #expect(throws: CancellationError.self) {
            try await LibraryMeaning.find("offer", in: library, settings: settings, runner: { try await refused.answer($0) }, proceed: { false })
        }
        #expect(await refused.sent.isEmpty)

        let unreadable = Model(["{}"])
        await #expect(throws: MeetingNotesError.unreadableAnswer) {
            try await LibraryMeaning.find("offer", in: library, settings: settings, runner: { try await unreadable.answer($0) })
        }
        // However much matches, what goes out stays bounded.
        let closest = await library.shortlist(["offer"], limit: LibraryMeaning.excerptLimit, characters: LibraryMeaning.excerptCharacters)
        #expect(closest.count == LibrarySearch.placeLimit && closest.allSatisfy { $0.text.count <= LibraryMeaning.excerptCharacters + 2 })
    }
}
