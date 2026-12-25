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

    let moved = folder.appendingPathComponent("renamed.mov")
    try FileManager.default.moveItem(at: original, to: moved)
    #expect(try await store.mediaURL(recording.id).lastPathComponent == "renamed.mov")
    #expect(try await store.recording(recording.id).source.name == "renamed.mov")
    #expect(await store.existing(RecordingSource(name: "renamed.mov", file: try RecordingStore.reference(moved)))?.id == recording.id)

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

@Test func fetchedMediaGoesAfterItsWeekAndWhatWasMadeFromItStays() async throws {
    let folder = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = RecordingStore(root: folder.appendingPathComponent("Recordings"))
    let link = RecordingSource.Link(identity: "youtube:abc", page: URL(string: "https://www.youtube.com/watch?v=abc")!, mediaFile: "media.mp4")
    var recording = Recording(title: "A talk", source: RecordingSource(name: "YouTube", link: link))
    for stage in [RecordingStage.download, .transcript, .pictures] { recording[stage] = RecordingWork(.done) }
    try await store.add(recording)
    let media = store.directory(recording.id).appendingPathComponent("media.mp4")
    try Data("media".utf8).write(to: media)
    try await store.save(transcript([turn("Speaker 1", "hello", at: 1)]), for: recording.id)

    await store.recover(now: recording.addedAt.addingTimeInterval(6 * 86_400))
    #expect(try await store.mediaURL(recording.id) == media)
    await store.recover(now: recording.addedAt.addingTimeInterval(8 * 86_400))
    #expect(!FileManager.default.fileExists(atPath: media.path))
    #expect(await store.transcript(recording.id)?.turns.count == 1)
    #expect(try await store.recording(recording.id).source.link?.page(at: 75.4).absoluteString == "https://www.youtube.com/watch?v=abc&t=75s")

    // Fetched again, its week starts again.
    try await store.update(recording.id) { $0.source.link?.mediaFile = "media.mp4"; $0.source.link?.fetchedAt = $0.addedAt.addingTimeInterval(9 * 86_400) }
    try Data("media".utf8).write(to: media)
    await store.recover(now: recording.addedAt.addingTimeInterval(10 * 86_400))
    #expect(try await store.mediaURL(recording.id) == media)
    await store.recover(now: recording.addedAt.addingTimeInterval(17 * 86_400))
    #expect(!FileManager.default.fileExists(atPath: media.path))

    // A name that leads out of the folder is never followed.
    try await store.update(recording.id) { $0.source.link?.mediaFile = "../../interview.mov" }
    await #expect(throws: RecordingError.mediaMissing("A talk")) { try await store.mediaURL(recording.id) }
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
    written.overview = #"<img src=x> \[a](https://x.example)"#
    try await store.save(written, for: recording.id)
    let text = try await store.markdown(recording.id, transcript: false)
    #expect(text.hasPrefix(#"# !\[x](https://x.example/a.png)"#))
    #expect(text.contains(#"\<img src=x> \\\[a](https://x.example)"#))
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
