import Foundation
import Testing
@testable import GoblinMeetings

private func turn(_ label: String, _ text: String, at start: Double) -> TranscriptTurn {
    TranscriptTurn(speaker: label, label: label, track: .system, start: start, end: start + 1, text: text)
}

private func transcript(_ turns: [TranscriptTurn]) -> RecordingTranscript { RecordingTranscript(turns: turns, engine: "scripted", hasWordTimes: true) }

/// A person's file outside the store, and a recording made from it.
private func imported(_ store: RecordingStore, in folder: URL, name: String = "interview.mov") async throws -> (Recording, URL) {
    let original = folder.appendingPathComponent(name)
    try Data("the person's own bytes".utf8).write(to: original)
    let recording = Recording(title: "interview", source: RecordingSource(name: name, file: try RecordingStore.reference(original)))
    try await store.add(recording)
    return (recording, original)
}

/// Pictures as a scan leaves them: numbered from 1, one file each in a folder of their own.
private func scanned(_ times: [Double], in folder: URL, reason: RecordingMoment.Reason = .scene) throws -> ([RecordingMoment], URL) {
    let images = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
    return (try times.enumerated().map { index, time in
        let file = RecordingMoment.fileName(for: index + 1)
        try Data("picture at \(time)".utf8).write(to: images.appendingPathComponent(file))
        return RecordingMoment(id: index + 1, file: file, at: time, spans: [.init(start: time, end: time + 1)], width: 640, height: 360, reason: reason)
    }, images)
}

private func summary(citing moments: [Int]) -> RecordingSummary {
    RecordingSummary(title: nil, overview: "What happened.", keyPoints: [], chapters: [.init(title: "One", start: 0, end: 5, points: [], moments: moments)],
                     written: .init(tool: "codex", model: nil, effort: nil, style: .concise, ask: nil, seconds: 1, requests: 1, images: 1, evidence: "",
                                    speakers: [:], gaps: [], promptVersion: 1))
}

@Test func deletingARecordingLeavesThePersonsFileAlone() async throws {
    let folder = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RecordingStore(root: folder.appendingPathComponent("Recordings"))
    let (recording, original) = try await imported(store, in: folder)
    let before = try Data(contentsOf: original)
    try await store.save(transcript([turn("Speaker 1", "hello", at: 8)]), for: recording.id)
    try await store.update(recording.id) { $0.transcript = RecordingWork(.done); $0.pictures = RecordingWork(.done) }
    #expect(await !store.expireFetchedMedia(excluding: [], now: .distantFuture))

    #expect(try await store.mediaURL(recording.id).lastPathComponent == "interview.mov")
    try await store.deleteFetchedMedia(recording.id)
    try await store.delete(recording.id)

    #expect(try Data(contentsOf: original) == before)
    #expect(await store.list().isEmpty)
    // Late work can't bring it back.
    await #expect(throws: RecordingError.notFound) { try await store.save(transcript([]), for: recording.id) }
    await #expect(throws: RecordingError.notFound) { try await store.update(recording.id) { $0.title = "back" } }
    #expect(await store.list().isEmpty)
}

@Test func recordingsAddedTogetherStayInOrder() async throws {
    let folder = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RecordingStore(root: folder.appendingPathComponent("Recordings"))
    for step in 0..<6 {
        try await store.add(Recording(title: "\(step)", addedAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(step) / 10), source: RecordingSource(name: "\(step)")))
    }
    #expect(await store.list().map(\.title) == ["5", "4", "3", "2", "1", "0"])
}

@Test func aMovedFileIsFollowedAndAReplacedOneIsRefused() async throws {
    let folder = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RecordingStore(root: folder.appendingPathComponent("Recordings"))
    let (recording, original) = try await imported(store, in: folder)

    let other = folder.appendingPathComponent("other.mov")
    try Data(repeating: 1, count: Data(contentsOf: original).count).write(to: other)
    await #expect(throws: RecordingError.differentFile("other.mov")) { try await store.reconnect(recording.id, to: other, duration: 1) }

    let moved = folder.appendingPathComponent("renamed.mov")
    try FileManager.default.moveItem(at: original, to: moved)
    #expect(await store.existing(RecordingSource(name: "renamed.mov", file: try RecordingStore.reference(moved)))?.id == recording.id)
    #expect(try await store.recording(recording.id).source.name == "renamed.mov")
    #expect(try await store.mediaURL(recording.id).lastPathComponent == "renamed.mov")

    try Data("someone else's longer recording under the same name".utf8).write(to: moved)
    await #expect(throws: RecordingError.mediaChanged("renamed.mov")) { try await store.mediaURL(recording.id) }
    await #expect(throws: RecordingError.differentFile("renamed.mov")) { try await store.reconnect(recording.id, to: moved, duration: 1) }

    try FileManager.default.removeItem(at: moved)
    await #expect(throws: RecordingError.mediaMissing("renamed.mov")) { try await store.mediaURL(recording.id) }
}

@Test func aNewScanKeepsPicturesPeopleAndSummariesUse() async throws {
    let folder = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RecordingStore(root: folder.appendingPathComponent("Recordings"))
    let (recording, _) = try await imported(store, in: folder)

    let first = try scanned([1, 2, 3], in: folder)
    try await store.replaceMoments(first.0, imagesIn: first.1, for: recording.id)
    let own = try scanned([2.5], in: folder, reason: .marked)
    let marked = try await store.addMoments(own.0, imagesIn: own.1, for: recording.id)
    #expect(marked.map(\.id) == [4])
    try await store.save(summary(citing: [2]), for: recording.id)

    let second = try scanned([1.5, 9], in: folder)
    try await store.replaceMoments(second.0, imagesIn: second.1, for: recording.id)

    let moments = await store.moments(recording.id)
    #expect(moments.map(\.id) == [5, 2, 4, 6])  // in time order, new ones never taking an old ID
    let kept = try FileManager.default.contentsOfDirectory(atPath: store.framesDirectory(recording.id).path).sorted()
    #expect(kept == moments.map(\.file).sorted())
    #expect(try String(contentsOf: store.imageURL(moments[1], of: recording.id), encoding: .utf8) == "picture at 2.0")
}

@Test func picturesThatCantBeSavedDontStayBehind() async throws {
    let folder = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RecordingStore(root: folder.appendingPathComponent("Recordings"))
    let (recording, _) = try await imported(store, in: folder)
    let first = try scanned([1], in: folder)
    let kept = try await store.addMoments(first.0, imagesIn: first.1, for: recording.id).map(\.file)
    func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: store.framesDirectory(recording.id).path) }

    // The second image can't be moved.
    let broken = try scanned([2, 3], in: folder)
    try FileManager.default.removeItem(at: broken.1.appendingPathComponent(broken.0[1].file))
    await #expect(throws: (any Error).self) { try await store.replaceMoments(broken.0, imagesIn: broken.1, for: recording.id) }
    #expect(try files() == kept)
    #expect(await store.moments(recording.id).map(\.file) == kept)

    // Another process read the list before this picture was in it, gives out the same ID and fails.
    let list = store.directory(recording.id).appendingPathComponent(RecordingStore.momentsFile)
    let before = try Data(contentsOf: list), own = try scanned([5], in: folder), late = try scanned([6, 7], in: folder)
    let saved = try await store.addMoments(own.0, imagesIn: own.1, for: recording.id), after = try Data(contentsOf: list)
    try before.write(to: list)
    try FileManager.default.removeItem(at: late.1.appendingPathComponent(late.0[1].file))
    await #expect(throws: (any Error).self) { try await store.addMoments(late.0, imagesIn: late.1, for: recording.id) }
    #expect(try String(contentsOf: store.imageURL(saved[0], of: recording.id), encoding: .utf8) == "picture at 5.0")
    try after.write(to: list)

    // The list of pictures can't be saved: a folder is in its place.
    try await store.replaceMoments([], imagesIn: folder, for: recording.id)
    try FileManager.default.removeItem(at: list)
    try FileManager.default.createDirectory(at: list, withIntermediateDirectories: false)
    let found = try scanned([4], in: folder)
    await #expect(throws: (any Error).self) { try await store.addMoments(found.0, imagesIn: found.1, for: recording.id) }
    #expect(try files().isEmpty)
}

@Test func namesStayWithTheirVoicesOnly() async throws {
    let folder = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RecordingStore(root: folder.appendingPathComponent("Recordings"))
    let (recording, _) = try await imported(store, in: folder)
    try await store.save(transcript([turn("Speaker 1", "hello", at: 1), turn("Speaker 2", "hi", at: 3)]), for: recording.id)
    let revision = await store.evidenceRevision(recording.id)
    try await store.nameSpeaker(recording.id, label: "Speaker 2", "Mira")
    #expect(await store.transcript(recording.id)?.turns.map(\.speaker) == ["Speaker 1", "Mira"])
    #expect(await store.evidenceRevision(recording.id) == revision)

    // Told apart differently: "Speaker 2" may be someone else now.
    try await store.save(transcript([turn("Speaker 1", "hello", at: 1)]), for: recording.id)
    #expect(await store.speakerNames(recording.id).isEmpty)
    #expect(await store.evidenceRevision(recording.id) != revision)
}

@Test func workCutShortWaitsAgainAndSummariesDont() async throws {
    let folder = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RecordingStore(root: folder.appendingPathComponent("Recordings"))
    let (recording, _) = try await imported(store, in: folder)
    try await store.update(recording.id) { $0.transcript = RecordingWork(.running); $0.summary = RecordingWork(.running) }
    try FileManager.default.createDirectory(at: store.scratch(recording.id), withIntermediateDirectories: true)

    await store.recover()

    let after = try await store.recording(recording.id)
    #expect(after.transcript.status == .waiting)
    #expect(after.summary.status == .failed)
    #expect(!FileManager.default.fileExists(atPath: store.scratch(recording.id).path))
}

@Test func fetchedMediaExpiresAfter48HoursAndWhatWasMadeFromItStays() async throws {
    let folder = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RecordingStore(root: folder.appendingPathComponent("Recordings"))
    let link = RecordingSource.Link(identity: "youtube:abc", page: URL(string: "https://www.youtube.com/watch?v=abc")!, mediaFile: "media.mp4")
    var recording = Recording(title: "A talk", addedAt: Date(timeIntervalSince1970: 1_800_000_000), source: RecordingSource(name: "YouTube", link: link))
    for stage in [RecordingStage.download, .transcript, .pictures] { recording[stage] = RecordingWork(.done) }
    try await store.add(recording)
    let media = store.directory(recording.id).appendingPathComponent("media.mp4")
    try Data("media".utf8).write(to: media)
    try await store.save(transcript([turn("Speaker 1", "hello", at: 1)]), for: recording.id)

    let (pictures, images) = try scanned([1], in: folder)
    try await store.replaceMoments(pictures, imagesIn: images, for: recording.id)
    let saved = try #require(await store.moments(recording.id).first)
    try await store.save(summary(citing: [saved.id]), for: recording.id)
    let notes = try #require(await store.summary(recording.id))
    let expiry = recording.addedAt.addingTimeInterval(48 * 3600)
    await store.recover(now: expiry.addingTimeInterval(-1))
    #expect(try await store.mediaURL(recording.id) == media)
    #expect(await !store.expireFetchedMedia(excluding: [recording.id], now: expiry))
    try await store.update(recording.id) { $0.transcript = RecordingWork(.waiting) }
    await store.recover(now: expiry)
    #expect(try await store.mediaURL(recording.id) == media)
    try await store.update(recording.id) { $0.transcript = RecordingWork(.done) }
    for stage in RecordingStage.allCases {
        try await store.update(recording.id) { $0[stage] = RecordingWork(.running) }
        #expect(await !store.expireFetchedMedia(excluding: [], now: expiry))
        try await store.update(recording.id) { $0[stage] = RecordingWork(.done) }
    }
    #expect(await store.expireFetchedMedia(excluding: [], now: expiry))
    #expect(await !store.expireFetchedMedia(excluding: [], now: expiry))
    #expect(await store.moments(recording.id) == [saved])
    #expect(try String(contentsOf: store.imageURL(saved, of: recording.id), encoding: .utf8) == "picture at 1.0")
    #expect(await store.summary(recording.id) == notes)
    #expect(!FileManager.default.fileExists(atPath: media.path))
    #expect(try await store.recording(recording.id).source.link?.mediaFile == nil)
    #expect(await store.transcript(recording.id)?.turns.count == 1)
    #expect(try await store.recording(recording.id).source.link?.page(at: 75.4).absoluteString == "https://www.youtube.com/watch?v=abc&t=75s")

    // Fetching again restarts the clock.
    try await store.update(recording.id) { $0.source.link?.mediaFile = "media.mp4"; $0.source.link?.fetchedAt = $0.addedAt.addingTimeInterval(9 * 86_400) }
    try Data("media".utf8).write(to: media)
    await store.recover(now: recording.addedAt.addingTimeInterval(10 * 86_400))
    #expect(try await store.mediaURL(recording.id) == media)

    // Media that can't be deleted keeps its reference, so it goes another time.
    try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: media.path)
    await #expect(throws: (any Error).self) { try await store.deleteFetchedMedia(recording.id) }
    #expect(try await store.mediaURL(recording.id) == media)
    try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: media.path)
    try await store.update(recording.id) { $0.summary = RecordingWork(.running) }
    await store.recover(now: recording.addedAt.addingTimeInterval(11 * 86_400))
    #expect(!FileManager.default.fileExists(atPath: media.path))
    #expect(try await store.recording(recording.id).summary.status == .failed)

    // A bad media reference can't delete saved pictures or a file outside the recording.
    try await store.update(recording.id) { $0.source.link?.mediaFile = "frames" }
    await store.recover(now: .distantFuture)
    #expect(FileManager.default.fileExists(atPath: store.imageURL(saved, of: recording.id).path))
    try Data("the person's own bytes".utf8).write(to: folder.appendingPathComponent("interview.mov"))
    try await store.update(recording.id) { $0.source.link?.mediaFile = "../../interview.mov" }
    await #expect(throws: RecordingError.mediaMissing("A talk")) { try await store.mediaURL(recording.id) }
    await store.recover(now: .distantFuture)
    #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("interview.mov").path))
}

@Test func mediaFetchedAgainHasToMatchWhatWasMadeFromIt() async throws {
    let folder = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RecordingStore(root: folder.appendingPathComponent("Recordings"))
    let processor = RecordingProcessor(store: store, engine: ScriptedEngine(), diarizer: nil)
    let link = RecordingSource.Link(identity: "https://x.example/talk.wav", page: URL(string: "https://x.example/talk.wav")!)
    let id = UUID()
    try await store.add(Recording(id: id, title: "A talk", source: RecordingSource(name: "x.example", link: link)))
    func fetched(seconds: Double) throws -> RecordingDownloader.Fetched {
        let file = folder.appendingPathComponent("fetched.wav")
        try Fixtures.writeWAV(Fixtures.silence(seconds: seconds), to: file)
        return .init(file: file)
    }

    // The file and the end of the stage are saved together.
    try await store.update(id) { $0.download = RecordingWork(.running) }
    try await processor.keep(fetched(seconds: 6), for: id)
    #expect(try await store.recording(id).download.status == .done)
    try await store.save(transcript([turn("Speaker 1", "hello", at: 5)]), for: id)
    try await store.deleteFetchedMedia(id)

    // A shorter edit under the same address changes nothing.
    let before = try await store.recording(id)
    await #expect(throws: RecordingError.self) { try await processor.keep(fetched(seconds: 2), for: id) }
    #expect(try await store.recording(id) == before)
    try await processor.keep(fetched(seconds: 6.5), for: id)
    #expect(try await store.mediaURL(id).lastPathComponent == "media.wav")
}

@Test func aSignedVideoIsHeldToItsLimitByWhatTheFileReallyIs() async throws {
    let folder = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RecordingStore(root: folder.appendingPathComponent("Recordings"))
    let processor = RecordingProcessor(store: store, engine: ScriptedEngine(), diarizer: nil)
    // Sites give whole seconds, so one listed at 1,800 can run a little over. Upright video counts by its width.
    for (seconds, width, height, limit, fits) in [(1800.4, 1280, 720, 720, true), (1801.5, 1280, 720, 720, false), (1801.5, 854, 480, 480, true),
                                                  (2, 720, 1280, 720, true), (2, 1280, 720, 480, false)] as [(Double, Int, Int, Int, Bool)] {
        let file = folder.appendingPathComponent("fetched.mp4")
        try? FileManager.default.removeItem(at: file)
        try await DrawnVideo(width: width, height: height, onlyChanges: true, scenes: [.init(until: seconds, screen: "blank") { _, _ in }]).write(to: file)
        #expect(abs(try await RecordingMedia.inspect(file).duration - seconds) < 0.05)
        let link = RecordingSource.Link(identity: UUID().uuidString, page: URL(string: "https://x.example/talk")!), id = UUID()
        try await store.add(Recording(id: id, title: "A talk", source: RecordingSource(name: "x.example", link: link)))
        let fetched = RecordingDownloader.Fetched(file: file, maximumShortSide: limit)
        if fits { try await processor.keep(fetched, for: id) } else { await #expect(throws: RecordingError.self) { try await processor.keep(fetched, for: id) } }
        #expect(try await store.recording(id).source.link?.mediaFile == (fits ? "media.mp4" : nil), "\(seconds) s, \(width)×\(height), \(limit)")
    }
}

@Test func anEarlierSummaryCanComeBack() async throws {
    let folder = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RecordingStore(root: folder.appendingPathComponent("Recordings"))
    let (recording, _) = try await imported(store, in: folder)
    var first = summary(citing: []), second = summary(citing: [])
    first.overview = "First."
    second.overview = "Second."
    try await store.save(first, for: recording.id)
    try await store.save(second, for: recording.id)
    let earlier = try #require(await store.earlierSummaries(recording.id).first)
    #expect(earlier.summary.overview == "First.")
    try await store.restoreSummary(earlier.id, for: recording.id)
    #expect(await store.summary(recording.id)?.overview == "First.")
    #expect(await store.earlierSummaries(recording.id).map(\.summary.overview) == ["Second."])

    // An old one gone back to is kept when the next is written, however many there are.
    for number in 0..<12 {
        var later = summary(citing: [])
        later.overview = "Later \(number)."
        later.written.createdAt = first.written.createdAt.addingTimeInterval(Double(number + 1))
        try await store.save(later, for: recording.id)
    }
    let oldest = try #require(await store.earlierSummaries(recording.id).last)
    try await store.restoreSummary(oldest.id, for: recording.id)
    try await store.save(second, for: recording.id)
    let kept = await store.earlierSummaries(recording.id)
    #expect(kept.contains { $0.summary.overview == oldest.summary.overview } && kept.count <= RecordingStore.earlierLimit)
}

@Test func whatADeletedRecordingsWorkStillWroteGoesAtTheNextLaunch() async throws {
    let folder = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RecordingStore(root: folder.appendingPathComponent("Recordings"))
    let (recording, _) = try await imported(store, in: folder)
    let left = UUID()
    try FileManager.default.createDirectory(at: store.scratch(left), withIntermediateDirectories: true)
    await store.recover()
    #expect(!FileManager.default.fileExists(atPath: store.directory(left).path))
    #expect(await store.list().map(\.id) == [recording.id])
}

@Test func exportedWordsCantBecomeLinksOrHTML() async throws {
    let folder = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RecordingStore(root: folder.appendingPathComponent("Recordings"))
    let (recording, _) = try await imported(store, in: folder)
    try await store.rename(recording.id, to: "![x](https://x.example/a.png)")
    var written = summary(citing: [])
    written.overview = #"<img src=x> \[a](https://x.example) or `www.x.example/?a=b."#
    try await store.save(written, for: recording.id)
    let text = try await store.markdown(recording.id, transcript: false)
    // A bare address would be a link in many apps, so it's code, and no backtick of the recording's can end that early.
    #expect(text.hasPrefix(#"# !\[x](`https://x.example/a.png`)"#))
    #expect(text.contains(#"\<img src=x> \\\[a](`https://x.example`) or \``www.x.example/?a=b`."#))
}

@Test func aSilentVideosExportSaysWhatWasOnScreen() async throws {
    let folder = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RecordingStore(root: folder.appendingPathComponent("Recordings"))
    let (recording, _) = try await imported(store, in: folder)
    var (moments, images) = try scanned([4, 9], in: folder)
    moments[0].text = "Folder\nunavailable"
    try await store.replaceMoments(moments, imagesIn: images, for: recording.id)
    let markdown = try await store.markdown(recording.id)
    #expect(markdown.contains("## On screen\n\n- [00:00:04] Folder unavailable\n") && !markdown.contains("## Transcript"))
    let plain = RecordingPlainText.export(recording, summary: nil, transcript: nil, moments: await store.moments(recording.id), names: [:])
    #expect(plain.hasSuffix("ON SCREEN\n\n[0:04] Folder unavailable\n"))
}

@Test func hoardEvidenceStampIgnoresNamesAndTracksSavedEvidence() async throws {
    let folder = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RecordingStore(root: folder.appendingPathComponent("Recordings"))
    let (recording, _) = try await imported(store, in: folder)
    #expect(await store.hoardHasWords(recording.id) == false)
    try await store.save(transcript([turn("Speaker 1", "  \n", at: 0)]), for: recording.id)
    #expect(await store.hoardHasWords(recording.id) == false)
    let empty = await store.hoardEvidenceStamp(recording.id)
    try await store.rename(recording.id, to: "A different title")
    #expect(await store.hoardEvidenceStamp(recording.id) == empty)
    try await store.save(transcript([turn("Speaker 1", "Words kept", at: 0)]), for: recording.id)
    #expect(await store.hoardHasWords(recording.id))
    let spoken = await store.hoardEvidenceStamp(recording.id)
    #expect(spoken != empty)
    let (moments, images) = try scanned([1], in: folder, reason: .marked)
    try await store.addMoments(moments, imagesIn: images, for: recording.id)
    #expect(await store.hoardEvidenceStamp(recording.id) != spoken)
}
