import Foundation
import GoblinCore
import Synchronization
import Testing
@testable import GoblinMeetings

@Suite struct LibraryExportTests {
    private final class Sandbox: Sendable {
        let root: URL
        let meetingsRoot: URL
        let recordingsRoot: URL
        let access: Mutex<LibraryExportAccess>
        let clock: Mutex<Date>

        init(meetings: Bool = true, recordings: Bool = true, now: Date = Date(timeIntervalSince1970: 1_800_000_000)) throws {
            root = try Fixtures.temporaryDirectory()
            meetingsRoot = root.appendingPathComponent("Meetings", isDirectory: true)
            recordingsRoot = root.appendingPathComponent("Recordings", isDirectory: true)
            try FileManager.default.createDirectory(at: meetingsRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: recordingsRoot, withIntermediateDirectories: true)
            access = Mutex(LibraryExportAccess(meetings: meetings, recordings: recordings))
            clock = Mutex(now)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func ledger() -> LibraryExportLedger {
            LibraryExportLedger(dataDirectory: root, meetingsRoot: meetingsRoot, recordingsRoot: recordingsRoot,
                                now: { [self] in clock.withLock { $0 } }) { [self] in
                access.withLock { $0 }
            }
        }

        @discardableResult
        func makeReadyMeeting(name: String = "2027-01-15 080000 Weekly sync", title: String = "Weekly sync",
                              source: String = "Zoom", startedAt: Date = Date(timeIntervalSince1970: 1_800_000_000),
                              turns: [TranscriptTurn], attributed: [TranscriptTurn]? = nil,
                              typedNotes: String? = nil, marks: [MeetingMark] = [],
                              screens: [MeetingScreen] = []) throws -> URL {
            let dir = try Fixtures.meeting(in: meetingsRoot, name: name, title: title, source: source,
                                           startedAt: startedAt, seconds: 60)
            try JSONEncoder.pretty.encode(attributed ?? turns).write(to: dir.appendingPathComponent(MeetingStorage.attributedFile))
            try JSONEncoder.pretty.encode(turns).write(to: dir.appendingPathComponent(MeetingStorage.transcriptFile))
            if let typedNotes { try MeetingTypedNotes.write(typedNotes, to: dir) }
            if !marks.isEmpty { try MeetingMarks.write(marks, to: dir) }
            if !screens.isEmpty {
                try FileManager.default.createDirectory(at: MeetingScreens.folderURL(in: dir), withIntermediateDirectories: true)
                for screen in screens {
                    try Data("fake-heic".utf8).write(to: MeetingScreens.imageURL(screen, in: dir))
                }
                try MeetingScreens.save(screens, to: dir)
            }
            try Fixtures.age(dir)
            return dir
        }

        func makeReadyRecording(id: UUID = UUID(), title: String = "Architecture talk",
                                addedAt: Date = Date(timeIntervalSince1970: 1_800_050_000),
                                source: RecordingSource, transcriptStatus: RecordingWork.Status = .done,
                                picturesStatus: RecordingWork.Status = .done,
                                summaryStatus: RecordingWork.Status = .none,
                                turns: [TranscriptTurn] = [], moments: [(Int, Double, String?)] = [],
                                store: RecordingStore) async throws -> Recording {
            var recording = Recording(id: id, title: title, addedAt: addedAt, source: source)
            recording.media = RecordingMediaFacts(duration: 300, hasAudio: true, hasVideo: true, width: 1280, height: 720)
            recording.download = RecordingWork(.done)
            recording.transcript = RecordingWork(transcriptStatus)
            recording.pictures = RecordingWork(picturesStatus)
            recording.summary = RecordingWork(summaryStatus)
            try await store.add(recording)
            if !turns.isEmpty {
                try await store.save(RecordingTranscript(turns: turns, engine: "test", hasWordTimes: true), for: id)
            }
            if !moments.isEmpty {
                let stage = root.appendingPathComponent("stage-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: stage) }
                var built: [RecordingMoment] = []
                for (mid, at, text) in moments {
                    let name = "\(mid).heic"
                    try Data("fake-frame-\(mid)".utf8).write(to: stage.appendingPathComponent(name))
                    built.append(RecordingMoment(id: mid, file: name, at: at, spans: [.init(start: at, end: at + 10)],
                                                 width: 1280, height: 720, reason: .scene, text: text))
                }
                try await store.addMoments(built, imagesIn: stage, for: id)
            }
            return recording
        }
    }

    private func turn(_ speaker: String, _ text: String, at start: Double, label: String? = nil) -> TranscriptTurn {
        TranscriptTurn(speaker: speaker, label: label ?? speaker, track: .system, start: start, end: start + 5, text: text)
    }

    private func cursor(from page: LibraryExportPage) throws -> LibraryExportCursor {
        let next = try #require(page.checkpoint?.nextCursor)
        return try #require(LibraryExportCursor(parsing: next))
    }

    @Test func initialBackfillExportsReadyItemsOnlyWithExactContractFieldsAndXClips() async throws {
        let sandbox = try Sandbox()
        let ledger = sandbox.ledger()
        let recordingStore = RecordingStore(root: sandbox.recordingsRoot, exportLedger: nil)

        // Dictation History SQLite beside Meetings/Recordings must never be exported.
        try Data("SQLite format 3".utf8).write(to: sandbox.root.appendingPathComponent("history.sqlite"))

        // 1. Ready meeting with screen (OCR only, NEVER imagePath), typed notes, marks.
        let readyMeeting = try sandbox.makeReadyMeeting(
            turns: [turn("Sam Okafor", "Let's ship the release.", at: 4.9)],
            typedNotes: "Follow up with Sam",
            marks: [MeetingMark(t: 12.2, label: "ship date")],
            screens: [MeetingScreen(id: 1, file: "001.heic", spans: [.init(start: 20, end: 30)],
                                    sharer: "Sam Okafor", source: "Zoom", width: 1280, height: 720, text: "Roadmap Q1")]
        )
        // 2. Non-ready meetings: recording, interrupted, processing (pending), failed, corrupt transcript.
        _ = try Fixtures.meeting(in: sandbox.meetingsRoot, name: "2027-01-15 090000 Live", title: "Live", ended: false)
        let interrupted = try Fixtures.meeting(in: sandbox.meetingsRoot, name: "2027-01-15 091000 Crash", title: "Crash", ended: false)
        try Fixtures.age(interrupted)
        let pendingDir = try sandbox.makeReadyMeeting(name: "2027-01-15 092000 Pending", title: "Pending", turns: [turn("You", "Hi", at: 1)])
        var pendingMeta = MeetingMetadata(); pendingMeta.pending = true; try pendingMeta.write(pendingDir)
        let failedDir = try sandbox.makeReadyMeeting(name: "2027-01-15 093000 Failed", title: "Failed", turns: [turn("You", "Hi", at: 1)])
        var failedMeta = MeetingMetadata(); failedMeta.failure = "diarization error"; try failedMeta.write(failedDir)
        let corruptDir = try sandbox.makeReadyMeeting(name: "2027-01-15 094000 Corrupt", title: "Corrupt", turns: [turn("You", "Hi", at: 1)])
        try Data("{broken".utf8).write(to: corruptDir.appendingPathComponent(MeetingStorage.transcriptFile))

        // 3. Ready recordings: X clip /video/2 (with OCR + non-OCR visual frame), X clip 1, YouTube partial, private link.
        let xClip2Link = try RecordingLink(automatic: "https://x.com/demo/status/987654321/video/2")
        var xClip2Saved = xClip2Link.saved; xClip2Saved.channel = "demo"
        let xClip2 = try await sandbox.makeReadyRecording(
            title: "Clip two",
            source: RecordingSource(name: "x.com", link: xClip2Saved),
            turns: [turn("Speaker 1", "Second clip narration.", at: 3.4)],
            moments: [(1, 10.7, "Slide text"), (2, 25.0, nil)],
            store: recordingStore
        )
        let xClip1Link = try RecordingLink(automatic: "https://x.com/demo/status/987654321")
        let xClip1 = try await sandbox.makeReadyRecording(
            title: "Clip one",
            source: RecordingSource(name: "x.com", link: xClip1Link.saved),
            transcriptStatus: .skipped,
            picturesStatus: .done,
            moments: [(1, 2.0, "")],
            store: recordingStore
        )
        let ytLink = try RecordingLink("https://youtu.be/dQw4w9WgXcQ?si=secret-token&t=15")
        let ytPartial = try await sandbox.makeReadyRecording(
            title: "Partial video",
            source: RecordingSource(name: "YouTube", link: ytLink.saved),
            transcriptStatus: .done,
            picturesStatus: .failed,
            summaryStatus: .running,
            turns: [turn("Speaker 1", "Only audio succeeded.", at: 1.0)],
            store: recordingStore
        )
        let privateLink = try RecordingLink("https://private.example.com/share/SECRET-TOKEN/board-secret.mp4?key=TOPSECRET")
        let privateRec = try await sandbox.makeReadyRecording(
            title: "board-secret",
            source: RecordingSource(name: "private.example.com", link: privateLink.saved),
            turns: [turn("Speaker 1", "Quarterly numbers.", at: 5.0)],
            store: recordingStore
        )

        // 4. Non-ready recordings: in-progress download WITH an existing transcript (exercises stage guard, not empty passages),
        //    and failed download.
        let inProgressRec = try await sandbox.makeReadyRecording(
            title: "Downloading",
            source: RecordingSource(name: "YouTube", link: ytLink.saved),
            turns: [turn("Speaker 1", "Retained words during retry.", at: 1.0)],
            store: recordingStore
        )
        try await recordingStore.update(inProgressRec.id) { $0.download = RecordingWork(.waiting) }
        var failedRec = Recording(title: "Failed", source: RecordingSource(name: "YouTube", link: ytLink.saved))
        failedRec.download = RecordingWork(.failed, message: "SECRET failure", failureCode: .privateMedia)
        failedRec.transcript = RecordingWork(.cancelled)
        failedRec.pictures = RecordingWork(.cancelled)
        try await recordingStore.add(failedRec)

        let page = try ledger.export()
        #expect(!page.resyncRequired)
        let checkpoint = try #require(page.checkpoint)
        #expect(!checkpoint.more)
        #expect(checkpoint.sources == LibraryExportAccess(meetings: true, recordings: true))

        let readyMeetingID = LibraryExportLedger.meetingID(forFolderName: readyMeeting.lastPathComponent)
        let exportedIDs = Set(page.records.map(\.id))
        #expect(exportedIDs == [
            readyMeetingID,
            xClip2.id.uuidString,
            xClip1.id.uuidString,
            ytPartial.id.uuidString,
            privateRec.id.uuidString,
        ])

        // Marker matches checkpoint atomically.
        let marker = try #require(ledger.readMarker())
        #expect(checkpoint.nextCursor == LibraryExportCursor(epoch: marker.epoch, seq: marker.seq).stringValue)

        // Verify meeting fields & strict no-imagePath rule for meeting screens.
        guard case .upsert(let meetingUpsert)? = page.records.first(where: { $0.id == readyMeetingID }) else {
            Issue.record("missing ready meeting"); return
        }
        #expect(meetingUpsert.v == 1 && meetingUpsert.op == "upsert" && meetingUpsert.kind == .meeting)
        #expect(meetingUpsert.at == "2027-01-15T08:00:00Z")
        #expect(meetingUpsert.url == nil)
        #expect(meetingUpsert.activity == LibraryExportActivity(seconds: 60, from: "Zoom"))
        #expect(meetingUpsert.passages.allSatisfy { $0.imagePath == nil })
        #expect(meetingUpsert.passages.contains { $0.text.contains("Roadmap Q1") && $0.seconds == 20 })
        #expect(meetingUpsert.passages.contains { $0.text == "Follow up with Sam" })
        #expect(meetingUpsert.passages.contains { $0.text == "Marked moment: ship date" && $0.seconds == 12 })
        #expect(meetingUpsert.passages.contains { $0.text == "Let's ship the release." && $0.speaker == "Sam Okafor" && $0.seconds == 4 })

        // Verify X clip /video/2 preserved and frame imagePaths verified inside trusted storage.
        guard case .upsert(let clip2Upsert)? = page.records.first(where: { $0.id == xClip2.id.uuidString }) else {
            Issue.record("missing clip 2"); return
        }
        #expect(clip2Upsert.url == "https://x.com/demo/status/987654321/video/2")
        #expect(clip2Upsert.author == "demo")
        let imagePassages = clip2Upsert.passages.filter { $0.imagePath != nil }
        try #require(imagePassages.count == 2)
        #expect(imagePassages[0].text == "Slide text" && imagePassages[0].seconds == 10)
        #expect(imagePassages[1].text == "" && imagePassages[1].seconds == 25)
        let trustedPrefix = sandbox.recordingsRoot.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        #expect(imagePassages.allSatisfy { $0.imagePath?.hasPrefix(trustedPrefix) == true })

        // Verify X clip 1 normalized to bare post URL and partial YouTube recording exported even with summary running.
        guard case .upsert(let clip1Upsert)? = page.records.first(where: { $0.id == xClip1.id.uuidString }),
              case .upsert(let ytUpsert)? = page.records.first(where: { $0.id == ytPartial.id.uuidString }),
              case .upsert(let privUpsert)? = page.records.first(where: { $0.id == privateRec.id.uuidString }) else {
            Issue.record("missing recordings"); return
        }
        #expect(clip1Upsert.url == "https://x.com/demo/status/987654321")
        #expect(ytUpsert.url == "https://www.youtube.com/watch?v=dQw4w9WgXcQ")
        #expect(privUpsert.url == nil)
        #expect(privUpsert.title == "private.example.com recording")

        // Verify JSONL contains zero secrets or raw media references.
        let jsonl = try page.jsonLines().joined(separator: "\n")
        #expect(!jsonl.contains("SECRET") && !jsonl.contains("board-secret") && !jsonl.contains(".wav"))

        // Second export with cursor returns zero records and unchanged marker.
        let cursor = try #require(LibraryExportCursor(parsing: checkpoint.nextCursor))
        let second = try ledger.export(since: cursor)
        #expect(second.records.isEmpty && second.checkpoint?.more == false && second.checkpoint?.nextCursor == checkpoint.nextCursor)
        #expect(ledger.readMarker() == marker)
    }

    @Test func lateNotesSummariesEditsAndCascadingSpeakerRewritesAdvanceLedgerAndMarker() async throws {
        let sandbox = try Sandbox()
        let ledger = sandbox.ledger()
        let people = PeopleStore(meetingsRoot: sandbox.meetingsRoot)
        let voices = MeetingVoiceOptions(enabled: { true }, embed: { _ in [] }, people: people)
        var options = MeetingPostProcessOptions()
        options.voices = voices
        let meetingStore = MeetingStore(root: sandbox.meetingsRoot, options: options, exportLedger: ledger)
        let recordingStore = RecordingStore(root: sandbox.recordingsRoot, exportLedger: ledger)

        // Two meetings with matching synthetic voiceprint for Speaker 2.
        let vec = [Float](repeating: 0, count: 191) + [1.0]
        let m1Dir = try sandbox.makeReadyMeeting(name: "2027-01-15 080000 Earlier sync", title: "Earlier sync",
                                                 turns: [turn("Speaker 2", "Let's check Kestral timeline.", at: 3)])
        let m2Dir = try sandbox.makeReadyMeeting(name: "2027-01-16 080000 Later sync", title: "Later sync",
                                                 turns: [turn("Speaker 2", "Hello from later call.", at: 2)])
        let sampleVoice = MeetingVoice(label: "Speaker 2", track: .system, seconds: 20, clipStart: 0, clipEnd: 20, embedding: vec)
        try MeetingVoices(voices: [sampleVoice]).write(m1Dir)
        try MeetingVoices(voices: [sampleVoice]).write(m2Dir)

        let rec = try await sandbox.makeReadyRecording(
            title: "Design review",
            source: RecordingSource(name: "YouTube", link: try RecordingLink("https://www.youtube.com/watch?v=SkVqJ1SGeL0").saved),
            turns: [turn("Speaker 1", "Welcome to the review.", at: 1)],
            store: recordingStore
        )

        let initial = try ledger.export()
        var cursor = try cursor(from: initial)
        let seqAfterInitial = try #require(ledger.readMarker()).seq

        // 1. Late notes on M1 (with generated title, spelling fix, decision, action item).
        let longText = String(repeating: "We discussed Kestral milestones and launch dates in detail. ", count: 8)
        try JSONEncoder.pretty.encode([turn("Speaker 2", longText, at: 5)]).write(to: m1Dir.appendingPathComponent(MeetingStorage.attributedFile))
        try MeetingPostProcessor.render(directory: m1Dir)
        let notesJSON = #"""
        {"title":"Kestrel launch planning","summary":"[S1] reviewed Kestrel dates.","decisions":[{"text":"Ship on Friday","status":"decided","line":1}],"actionItems":[{"task":"Publish notes","owner":"S1","due":"Friday","line":1}],"sections":[{"heading":"Timeline","items":[{"text":"Freeze on Wednesday","line":1}]}],"marks":[],"fixes":[{"heard":"Kestral","meant":"Kestrel"}]}
        """#
        _ = try await meetingStore.writeNotes(m1Dir.lastPathComponent, settings: NotesSettings(tool: .codex),
                                              vocabulary: ["Kestrel"], runner: { _ in Data(notesJSON.utf8) })
        let seqAfterNotes = try #require(ledger.readMarker()).seq
        #expect(seqAfterNotes > seqAfterInitial)
        let m1ID = LibraryExportLedger.meetingID(forFolderName: m1Dir.lastPathComponent)
        let m2ID = LibraryExportLedger.meetingID(forFolderName: m2Dir.lastPathComponent)
        let afterNotes = try ledger.export(since: cursor)
        guard case .upsert(let m1Notes)? = afterNotes.records.first(where: { $0.id == m1ID }) else {
            Issue.record("expected updated M1 after late notes"); return
        }
        #expect(m1Notes.passages.contains { $0.text.contains("Decision: Ship on Friday") })
        #expect(m1Notes.passages.contains { $0.text.contains("Action item (Speaker 2): Publish notes") })
        #expect(m1Notes.passages.contains { $0.text.contains("Kestrel milestones") })
        cursor = try self.cursor(from: afterNotes)

        // 2. Rename Speaker 2 in M2 -> cascades into M1 via recheckVoices!
        try await meetingStore.renameSpeaker(m2Dir.lastPathComponent, from: "Speaker 2", to: "Sam Okafor")
        let recheck = await meetingStore.recheckVoices(after: m2Dir.lastPathComponent)
        #expect(recheck.changed >= 1)
        let afterCascade = try ledger.export(since: cursor)
        let updatedIDs = Set(afterCascade.records.map(\.id))
        #expect(updatedIDs.contains(m1ID) && updatedIDs.contains(m2ID))
        guard case .upsert(let m1Cascaded)? = afterCascade.records.first(where: { $0.id == m1ID }) else {
            Issue.record("expected M1 after cascading speaker rewrite"); return
        }
        #expect(m1Cascaded.passages.contains { $0.speaker == "Sam Okafor" })
        #expect(m1Cascaded.passages.contains { $0.text.contains("Sam Okafor reviewed Kestrel dates.") })
        cursor = try self.cursor(from: afterCascade)

        // 3. Late summary + edit on recording.
        let summary = RecordingSummary(
            title: "Architecture deep dive",
            overview: "Covers the storage layer.",
            keyPoints: [.init(text: "Uses atomic writes.", at: 12)],
            chapters: [.init(title: "Storage", start: 0, end: 60, points: [.init(text: "Locking model.", at: 20)], moments: [])],
            written: .init(tool: "codex", model: nil, effort: nil, style: .concise, ask: nil, seconds: 1, requests: 1, images: 0,
                           evidence: await recordingStore.evidenceRevision(rec.id), speakers: ["S1": "Speaker 1"], gaps: [], promptVersion: 1)
        )
        try await recordingStore.save(summary, for: rec.id)
        try await recordingStore.setTopic("Technology", true, of: rec.id)
        try await recordingStore.nameSpeaker(rec.id, label: "Speaker 1", "Mira Sol")

        let afterSummary = try ledger.export(since: cursor)
        guard case .upsert(let recUpdated)? = afterSummary.records.first(where: { $0.id == rec.id.uuidString }) else {
            Issue.record("expected updated recording after summary and edits"); return
        }
        #expect(recUpdated.passages.contains { $0.text == "Covers the storage layer." })
        #expect(recUpdated.passages.contains { $0.text == "Uses atomic writes." && $0.seconds == 12 })
        #expect(recUpdated.passages.contains { $0.text == "Storage: Locking model." && $0.seconds == 20 })
        #expect(recUpdated.passages.contains { $0.speaker == "Mira Sol" })
        #expect(recUpdated.topics == ["Technology"])
    }

    @Test func cloudKitArrivalsWaveTwoNotesRemoteDeleteAndSyncOnlyOptIn() async throws {
        // Record meetings is OFF; Sync Meetings alone must NOT silently expose meetings until explicit opt-in is on.
        let sandbox = try Sandbox(meetings: false, recordings: false)
        let syncEnv = LibraryExportCLI.resolveEnvironment(
            environment: [LibraryExportCLI.dataDirEnv: sandbox.root.path],
            realDataDirectory: URL(fileURLWithPath: "/nonexistent/real/gob.lin")
        )
        #expect(syncEnv.isIsolated)
        #expect(!syncEnv.meetingsAllowed(enabledKey: "meetings.enabled"))

        let ledger = LibraryExportLedger(dataDirectory: sandbox.root, meetingsRoot: sandbox.meetingsRoot,
                                         recordingsRoot: sandbox.recordingsRoot, access: {
            syncEnv.exportAccess(meetingsEnabledKey: "meetings.enabled")
        })
        let store = MeetingStore(root: sandbox.meetingsRoot, exportLedger: ledger)
        let sync = MeetingsSync(store: store)
        try await sync.setEnabled(true)

        // Sync Meetings ON without opt-in keeps meetings OFF!
        #expect(LibraryExportAccess.meetingsSyncEnabled(in: sandbox.meetingsRoot))
        #expect(!syncEnv.meetingsAllowed(enabledKey: "meetings.enabled"))

        // Turning on explicit sync-only opt-in enables meetings while Record meetings stays OFF.
        let optInPlist = try PropertyListSerialization.data(
            fromPropertyList: [MCPLibraryAccess.syncedMeetingsKey: true], format: .xml, options: 0
        )
        try optInPlist.write(to: sandbox.root.appendingPathComponent(LibraryExportCLI.syntheticPreferencesFile))
        #expect(syncEnv.meetingsAllowed(enabledKey: "meetings.enabled"))

        // Build a synthetic iPhone meeting record in another folder and serialize via MeetingSyncRecord.
        let remoteRoot = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: remoteRoot) }
        let remoteName = "2027-01-18 140000 iPhone walk"
        let remoteID = LibraryExportLedger.meetingID(forFolderName: remoteName)
        let remoteDir = try Fixtures.meeting(in: remoteRoot, name: remoteName, title: "iPhone walk", source: "In person",
                                             startedAt: Date(timeIntervalSince1970: 1_800_200_000), seconds: 120)
        try JSONEncoder.pretty.encode([turn("You", "Voice note from phone.", at: 4)]).write(to: remoteDir.appendingPathComponent(MeetingStorage.attributedFile))
        try MeetingPostProcessor.render(directory: remoteDir)

        let syncID = UUID().uuidString
        let wave1Body = try MeetingSyncRecord.body(folder: remoteName, directory: remoteDir, marks: [
            "info": .init(hash: "1", at: 100), "transcript": .init(hash: "1", at: 100), "notes": .init(hash: "1", at: 100),
        ])
        try await sync.applyRemote(saves: [SyncedRemoteRecord(name: syncID, type: MeetingSyncRecord.type, body: wave1Body, formatVersion: 1, serverFields: Data())], deletions: [])

        let page1 = try ledger.export()
        try #require(page1.records.count == 1)
        guard case .upsert(let w1) = page1.records[0] else { Issue.record("expected upsert"); return }
        #expect(w1.id == remoteID && w1.kind == .meeting)
        #expect(w1.passages.contains { $0.text == "Voice note from phone." })
        let cursor1 = try cursor(from: page1)

        // Wave 2: iPhone finishes AI notes and syncs them minutes later.
        let remoteNotes = MeetingNotes(
            title: "Walk ideas",
            summary: "Brainstormed new export design.",
            decisions: [], actionItems: [], sections: [], marks: [], fixes: [], speakers: ["S1": "You"],
            written: .init(tool: nil, model: "api", effort: nil, template: .auto, style: .concise,
                           createdAt: Date(timeIntervalSince1970: 1_800_200_300), seconds: 2,
                           transcriptHash: MeetingNotesFile.sourceHash(remoteDir), promptVersion: 6)
        )
        try MeetingNotesFile.write(remoteNotes, to: remoteDir)
        let wave2Body = try MeetingSyncRecord.body(folder: remoteName, directory: remoteDir, marks: [
            "info": .init(hash: "1", at: 100), "transcript": .init(hash: "1", at: 100), "notes": .init(hash: "2", at: 200),
        ])
        try await sync.applyRemote(saves: [SyncedRemoteRecord(name: syncID, type: MeetingSyncRecord.type, body: wave2Body, formatVersion: 1, serverFields: Data())], deletions: [])

        let page2 = try ledger.export(since: cursor1)
        try #require(page2.records.count == 1)
        guard case .upsert(let w2) = page2.records[0] else { Issue.record("expected wave 2 upsert"); return }
        #expect(w2.revision != w1.revision)
        #expect(w2.passages.contains { $0.text == "Brainstormed new export design." })
        let cursor2 = try cursor(from: page2)

        // Remote delete via CloudKit emits opaque ID and retains zero deleted titles on disk.
        try await sync.applyRemote(saves: [], deletions: [syncID])
        let page3 = try ledger.export(since: cursor2)
        try #require(page3.records.count == 1)
        guard case .delete(let del) = page3.records[0] else { Issue.record("expected delete"); return }
        #expect(del.id == remoteID && del.kind == .meeting && del.op == "delete")
        let ledgerText = try String(contentsOf: ledger.ledgerURL, encoding: .utf8)
        #expect(!ledgerText.contains("iPhone walk"))
        // Turning Sync Meetings OFF revokes sync-only access even if the opt-in pref stays on.
        try await sync.setEnabled(false)
        #expect(!syncEnv.meetingsAllowed(enabledKey: "meetings.enabled"))
    }

    @Test func mediaExpiryCausesZeroChurnAndDeletesEmitTombstonesWithoutLeakingPrivateFiles() async throws {
        let sandbox = try Sandbox()
        let ledger = sandbox.ledger()
        let meetingStore = MeetingStore(root: sandbox.meetingsRoot, exportLedger: ledger)
        let recordingStore = RecordingStore(root: sandbox.recordingsRoot, exportLedger: ledger)

        let mDir = try sandbox.makeReadyMeeting(turns: [turn("You", "Keep transcript after audio expires.", at: 1)])
        try Data(#"{"secret":"ASK_SENTINEL"}"#.utf8).write(to: mDir.appendingPathComponent("ask.json"))

        let ytLink = try RecordingLink("https://www.youtube.com/watch?v=aBc12345678")
        var savedLink = ytLink.saved
        savedLink.mediaFile = "media.mp4"
        savedLink.fetchedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let rec = try await sandbox.makeReadyRecording(
            title: "Talk with media",
            source: RecordingSource(name: "YouTube", link: savedLink),
            turns: [turn("Speaker 1", "Audio will expire in a week.", at: 2)],
            store: recordingStore
        )
        try Data("fake-mp4".utf8).write(to: recordingStore.directory(rec.id).appendingPathComponent("media.mp4"))
        try Data(#"{"secret":"ASK_SENTINEL"}"#.utf8).write(to: recordingStore.directory(rec.id).appendingPathComponent("ask.json"))
        try Data(#"{"1.heic":["SIGHT_SENTINEL"]}"#.utf8).write(to: recordingStore.directory(rec.id).appendingPathComponent("sights.json"))

        // Add path traversal & symlink-escape moments: must never leak imagePath.
        let outside = sandbox.root.appendingPathComponent("outside-secret.heic")
        try Data("secret-image".utf8).write(to: outside)
        let framesDir = recordingStore.framesDirectory(rec.id)
        try FileManager.default.createDirectory(at: framesDir, withIntermediateDirectories: true)
        let escapeLink = framesDir.appendingPathComponent("escape.heic")
        try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: outside)
        let badMoments = [
            RecordingMoment(id: 1, file: "../../../outside-secret.heic", at: 5, spans: [.init(start: 5, end: 10)], width: 10, height: 10, reason: .scene, text: "Safe OCR"),
            RecordingMoment(id: 2, file: "escape.heic", at: 15, spans: [.init(start: 15, end: 20)], width: 10, height: 10, reason: .scene, text: ""),
        ]
        try JSONEncoder.pretty.encode(badMoments).write(to: recordingStore.directory(rec.id).appendingPathComponent(RecordingStore.momentsFile))

        let initial = try ledger.export()
        let rawInitial = try initial.jsonLines().joined(separator: "\n")
        #expect(!rawInitial.contains("ASK_SENTINEL") && !rawInitial.contains("SIGHT_SENTINEL") && !rawInitial.contains("outside-secret") && !rawInitial.contains("escape.heic") && !rawInitial.contains("media.mp4"))
        let markerBeforeExpiry = try #require(ledger.readMarker())
        let cursor = try cursor(from: initial)

        // 7-day meeting audio expiry & recording fetched media expiry must cause ZERO churn!
        let expiredMeetings = await meetingStore.applyRetention(now: Date(timeIntervalSince1970: 1_802_000_000), keepAudio: false, keep: { .week })
        #expect(expiredMeetings == [mDir.lastPathComponent])
        try await recordingStore.deleteFetchedMedia(rec.id)
        #expect(!FileManager.default.fileExists(atPath: recordingStore.directory(rec.id).appendingPathComponent("media.mp4").path))

        #expect(ledger.readMarker() == markerBeforeExpiry)
        let afterExpiry = try ledger.export(since: cursor)
        #expect(afterExpiry.records.isEmpty)
        #expect(ledger.readMarker() == markerBeforeExpiry)

        // Ordinary deletes emit `op: "delete"` tombstones; deleting an unready item does not churn.
        let unready = Recording(title: "Still waiting", source: RecordingSource(name: "YouTube", link: ytLink.saved))
        try await recordingStore.add(unready)
        try await recordingStore.delete(unready.id)
        #expect(ledger.readMarker() == markerBeforeExpiry)

        let mID = LibraryExportLedger.meetingID(forFolderName: mDir.lastPathComponent)
        try await meetingStore.delete(mDir.lastPathComponent)
        try await recordingStore.delete(rec.id)
        let afterDeletes = try ledger.export(since: cursor)
        try #require(afterDeletes.records.count == 2)
        #expect(afterDeletes.records.allSatisfy { if case .delete = $0 { true } else { false } })
        #expect(Set(afterDeletes.records.map(\.id)) == [mID, rec.id.uuidString])
        // Fresh backfill never emits historical delete tombstones, and ledger never stores deleted meeting titles.
        let freshAfterDelete = try ledger.export(since: nil)
        #expect(freshAfterDelete.records.isEmpty)
        let ledgerContents = try String(contentsOf: ledger.ledgerURL, encoding: .utf8)
        #expect(!ledgerContents.contains("Weekly sync"))

        // Tombstones older than 90 days are pruned cleanly: cursors predating pruned deletions require resync,
        // while a paginated fresh backfill across surviving older live items still succeeds!
        let olderSurvivor = try sandbox.makeReadyMeeting(name: "2027-01-13 080000 Older survivor", title: "Older survivor",
                                                         turns: [turn("You", "Created before doomed.", at: 1)])
        let olderSurvivorID = LibraryExportLedger.meetingID(forFolderName: olderSurvivor.lastPathComponent)
        let newerSurvivor = try sandbox.makeReadyMeeting(name: "2027-01-14 080000 Newer survivor", title: "Newer survivor",
                                                         turns: [turn("You", "Also stays.", at: 1)])
        let newerSurvivorID = LibraryExportLedger.meetingID(forFolderName: newerSurvivor.lastPathComponent)
        let doomed = try sandbox.makeReadyMeeting(name: "2027-01-14 090000 Doomed", title: "Doomed",
                                                  turns: [turn("You", "Will be deleted.", at: 1)])
        let beforeDoomedDelete = try self.cursor(from: try ledger.export(since: nil))
        try await meetingStore.delete(doomed.lastPathComponent)
        let afterDoomedDelete = try self.cursor(from: try ledger.export(since: beforeDoomedDelete))

        // Advance clock past 90 days so the doomed tombstone (seq > olderSurvivor.seq) is pruned.
        sandbox.clock.withLock { $0 = $0.addingTimeInterval(LibraryExportLedger.tombstoneRetentionSeconds + 60) }
        _ = try ledger.reconcile()

        // Cursor from before the pruned deletion MUST trigger resync_required.
        let staleAfterPrune = try ledger.export(since: beforeDoomedDelete)
        #expect(staleAfterPrune.resyncRequired && staleAfterPrune.records.isEmpty && staleAfterPrune.checkpoint == nil)
        // Cursor at/after the pruned deletion continues normally without resync_required or replaying unchanged records.
        let currentAfterPrune = try ledger.export(since: afterDoomedDelete)
        #expect(!currentAfterPrune.resyncRequired && currentAfterPrune.records.isEmpty)
        // Fresh paginated backfill (limit=1) across older surviving items succeeds cleanly without resync_required!
        let bf1 = try ledger.export(since: nil, limit: 1)
        try #require(!bf1.resyncRequired && bf1.records.count == 1 && bf1.checkpoint?.more == true)
        let bf2 = try ledger.export(since: try self.cursor(from: bf1), limit: 1)
        try #require(!bf2.resyncRequired && bf2.records.count == 1 && bf2.checkpoint?.more == false)
        #expect(Set([bf1.records[0].id, bf2.records[0].id]) == [olderSurvivorID, newerSurvivorID])
    }

    @Test func paginationAcrossFilteredRecordsConsentTogglesConcurrentWritesAndCrashRecovery() async throws {
        let sandbox = try Sandbox(meetings: true, recordings: true)
        let ledger = sandbox.ledger()
        let meetingStore = MeetingStore(root: sandbox.meetingsRoot, exportLedger: ledger)
        let recordingStore = RecordingStore(root: sandbox.recordingsRoot, exportLedger: ledger)

        var meetingFolders: [String] = []
        var meetingIDs: [String] = []
        for i in 1...5 {
            let dir = try sandbox.makeReadyMeeting(name: "2027-01-1\(i) 080000 Meeting \(i)", title: "Meeting \(i)",
                                                   turns: [turn("You", "Hello \(i)", at: 1)])
            meetingFolders.append(dir.lastPathComponent)
            meetingIDs.append(LibraryExportLedger.meetingID(forFolderName: dir.lastPathComponent))
        }
        var recordingIDs: [String] = []
        for i in 1...2 {
            let rec = try await sandbox.makeReadyRecording(title: "Rec \(i)", source: RecordingSource(name: "file\(i).mp4"),
                                                           turns: [turn("Speaker 1", "Rec speech \(i)", at: 1)], store: recordingStore)
            recordingIDs.append(rec.id.uuidString)
        }

        // Seed ledger with everything, then turn meetings OFF to verify pagination over filtered records and marker advance.
        let markerBeforeDisable = try ledger.reconcile()
        sandbox.access.withLock { $0 = LibraryExportAccess(meetings: false, recordings: true) }
        let markerAfterDisable = try ledger.reconcile()
        #expect(markerAfterDisable.seq > markerBeforeDisable.seq)

        var seenWhileMeetingsOff: [String] = []
        var cursor: LibraryExportCursor? = nil
        var pages = 0
        repeat {
            pages += 1
            let page = try ledger.export(since: cursor, limit: 2)
            #expect(!page.resyncRequired)
            let cp = try #require(page.checkpoint)
            #expect(cp.sources == LibraryExportAccess(meetings: false, recordings: true))
            seenWhileMeetingsOff += page.records.map(\.id)
            let next = try #require(LibraryExportCursor(parsing: cp.nextCursor))
            if cp.more, let prev = cursor { #expect(next.seq > prev.seq) }
            cursor = next
            if !cp.more { break }
        } while pages < 20
        #expect(pages >= 3)
        #expect(seenWhileMeetingsOff.count == recordingIDs.count)
        #expect(seenWhileMeetingsOff.sorted() == recordingIDs.sorted())

        // While meetings are OFF, delete Meeting 1 and edit Meeting 2 on disk.
        try await meetingStore.delete(meetingFolders[0])
        try await meetingStore.rename(meetingFolders[1], title: "Meeting 2 renamed")

        // Turn meetings BACK ON: all 5 meetings (4 active + 1 missed delete) arrive with no duplicates and without re-exporting recordings!
        sandbox.access.withLock { $0 = LibraryExportAccess(meetings: true, recordings: true) }
        var afterReenable: [LibraryExportRecord] = []
        var reCursor = cursor
        for _ in 0..<10 {
            let page = try ledger.export(since: reCursor, limit: 3)
            afterReenable += page.records
            let cp = try #require(page.checkpoint)
            let next = try #require(LibraryExportCursor(parsing: cp.nextCursor))
            reCursor = next
            if !cp.more { break }
        }
        #expect(afterReenable.allSatisfy { $0.kind == .meeting })
        #expect(afterReenable.count == meetingIDs.count)
        #expect(afterReenable.map(\.id).sorted() == meetingIDs.sorted())
        #expect(afterReenable.contains { if case .delete(let d) = $0 { d.id == meetingIDs[0] } else { false } })
        #expect(afterReenable.contains { if case .upsert(let u) = $0 { u.id == meetingIDs[1] && u.title == "Meeting 2 renamed" } else { false } })

        // Foreign epoch & future seq produce sole resync_required.
        let foreign = try ledger.export(since: LibraryExportCursor(epoch: "foreign-epoch", seq: 0))
        #expect(foreign.resyncRequired && foreign.records.isEmpty && foreign.checkpoint == nil)
        #expect(try foreign.jsonLines() == [#"{"op":"resync_required","v":1}"#])
        let future = try ledger.export(since: LibraryExportCursor(epoch: try #require(reCursor).epoch, seq: 999_999))
        #expect(future.resyncRequired)

        // Concurrent write during pagination never skips items.
        let p1 = try ledger.export(since: nil, limit: 2)
        let p1Cursor = try self.cursor(from: p1)
        let concurrentDir = try sandbox.makeReadyMeeting(name: "2027-01-20 080000 Concurrent", title: "Concurrent",
                                                         turns: [turn("You", "Arrived mid-page", at: 1)])
        let concurrentID = LibraryExportLedger.meetingID(forFolderName: concurrentDir.lastPathComponent)
        ledger.noteMeetingChanged(concurrentDir.lastPathComponent, directory: concurrentDir)
        var rest: [String] = p1.records.map(\.id)
        var cur = p1Cursor
        for _ in 0..<20 {
            let next = try ledger.export(since: cur, limit: 2)
            rest += next.records.map(\.id)
            let cp = try #require(next.checkpoint)
            cur = try #require(LibraryExportCursor(parsing: cp.nextCursor))
            if !cp.more { break }
        }
        let expectedLive = Set(meetingIDs.dropFirst() + recordingIDs + [concurrentID])
        #expect(rest.contains(concurrentID))
        #expect(expectedLive.isSubset(of: Set(rest)))

        // Crash recovery: missing export.rev repaired; offline disk write recovered; corrupt ledger resets epoch safely.
        let savedMarker = try #require(ledger.readMarker())
        try FileManager.default.removeItem(at: ledger.markerURL)
        #expect(ledger.readMarker() == nil)
        _ = try ledger.reconcile()
        #expect(ledger.readMarker() == savedMarker)

        let offlineDir = try sandbox.makeReadyMeeting(name: "2027-01-21 080000 Offline", title: "Offline",
                                                      turns: [turn("You", "Written before crash", at: 1)])
        let offlineID = LibraryExportLedger.meetingID(forFolderName: offlineDir.lastPathComponent)
        let recovered = try ledger.export(since: cur)
        #expect(recovered.records.map(\.id) == [offlineID])

        try Data("{corrupt".utf8).write(to: ledger.ledgerURL)
        let afterCorrupt = try ledger.export(since: cur)
        #expect(afterCorrupt.resyncRequired)
        let freshMarker = try #require(ledger.readMarker())
        #expect(freshMarker.epoch != savedMarker.epoch)
        let fullBackfill = try ledger.export()
        #expect(fullBackfill.records.contains { $0.id == offlineID })
    }

    @Test func temporarilyUnreadyItemsRepublishAfterRecoveryWithSameContent() async throws {
        let sandbox = try Sandbox()
        let ledger = sandbox.ledger()
        let recordingStore = RecordingStore(root: sandbox.recordingsRoot, exportLedger: ledger)

        // 1. Meeting in ledger enters Try Again (`pending = true`) while reader backfills past its seq, then finishes with identical text.
        let mDir = try sandbox.makeReadyMeeting(name: "2027-01-22 080000 Retried meeting", title: "Retried meeting",
                                                turns: [turn("You", "Same exact words.", at: 1)])
        let mID = LibraryExportLedger.meetingID(forFolderName: mDir.lastPathComponent)
        // 2. Recording in ledger enters media refetch (`download = .running`) while reader backfills past its seq, then finishes with identical text.
        let rec = try await sandbox.makeReadyRecording(
            title: "Refetched talk",
            source: RecordingSource(name: "YouTube", link: try RecordingLink("https://www.youtube.com/watch?v=aBc12345678").saved),
            turns: [turn("Speaker 1", "Same recording words.", at: 2)],
            store: recordingStore
        )
        _ = try ledger.reconcile()

        var meta = MeetingMetadata.read(mDir)
        meta.pending = true
        try meta.write(mDir)
        try await recordingStore.update(rec.id) { $0.download = RecordingWork(.running) }

        let duringRetry = try ledger.export(since: nil)
        #expect(duringRetry.records.isEmpty)
        let afterRetryCursor = try cursor(from: duringRetry)

        // Both finish with zero content changes: must re-publish at fresh seqs!
        meta.pending = false
        try meta.write(mDir)
        try await recordingStore.update(rec.id) { $0.download = RecordingWork(.done) }

        let recovered = try ledger.export(since: afterRetryCursor)
        #expect(Set(recovered.records.map(\.id)) == [mID, rec.id.uuidString])
        #expect(recovered.records.allSatisfy { if case .upsert = $0 { true } else { false } })
    }

    @Test func clampsCorruptedNumbersPreservesSameSecondMarksAndEnforcesDirectoryBoundaries() async throws {
        let sandbox = try Sandbox()
        let ledger = sandbox.ledger()
        let recordingStore = RecordingStore(root: sandbox.recordingsRoot, exportLedger: nil)

        // Corrupted huge/negative timestamps & duration + two distinct marks in the same second (only one noted).
        let mDir = try sandbox.makeReadyMeeting(
            name: "2027-01-23 080000 Edge numbers",
            title: "Edge numbers",
            turns: [turn("You", "Huge time.", at: 1e300), turn("You", "Negative time.", at: -42)],
            marks: [MeetingMark(t: 10.1, label: "first mark"), MeetingMark(t: 10.8, label: "second mark")]
        )
        let notes = MeetingNotes(
            title: "Edge numbers", summary: "Summary.", decisions: [], actionItems: [], sections: [],
            marks: [.init(t: 10.1, label: "first mark", note: "Noted first mark")],
            fixes: [], speakers: ["S1": "You"],
            written: .init(tool: nil, model: "api", effort: nil, template: .auto, style: .concise,
                           createdAt: Date(), seconds: 1, transcriptHash: MeetingNotesFile.sourceHash(mDir), promptVersion: 6)
        )
        try MeetingNotesFile.write(notes, to: mDir)

        // Recording with huge duration + sibling-directory symlink replacing `frames/`.
        let rec = try await sandbox.makeReadyRecording(
            title: "Sibling frames",
            source: RecordingSource(name: "demo.mp4"),
            turns: [turn("Speaker 1", "Speech.", at: 1e300)],
            store: recordingStore
        )
        try await recordingStore.update(rec.id) {
            $0.media = RecordingMediaFacts(duration: 1e300, hasAudio: true, hasVideo: true, width: 100, height: 100)
        }
        let recDir = recordingStore.directory(rec.id)
        let sibling = recDir.appendingPathComponent("sibling-secret", isDirectory: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: sibling.appendingPathComponent("sneaky.heic"))
        try FileManager.default.createSymbolicLink(at: recDir.appendingPathComponent("frames"), withDestinationURL: sibling)
        try JSONEncoder.pretty.encode([
            RecordingMoment(id: 1, file: "sneaky.heic", at: 5, spans: [.init(start: 5, end: 10)], width: 10, height: 10, reason: .scene, text: "OCR kept")
        ]).write(to: recDir.appendingPathComponent(RecordingStore.momentsFile))

        // Symlinked UUID folder pointing outside Recordings must be ignored entirely.
        let externalRoot = try Fixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: externalRoot) }
        let externalStore = RecordingStore(root: externalRoot)
        let externalRec = try await sandbox.makeReadyRecording(
            title: "External secret",
            source: RecordingSource(name: "secret.mp4"),
            turns: [turn("Speaker 1", "EXTERNAL_SECRET", at: 1)],
            store: externalStore
        )
        try FileManager.default.createSymbolicLink(
            at: sandbox.recordingsRoot.appendingPathComponent(externalRec.id.uuidString),
            withDestinationURL: externalStore.directory(externalRec.id)
        )

        let page = try ledger.export()
        let raw = try page.jsonLines().joined(separator: "\n")
        #expect(!raw.contains("EXTERNAL_SECRET") && !raw.contains("sibling-secret") && !raw.contains("sneaky.heic"))

        let mID = LibraryExportLedger.meetingID(forFolderName: mDir.lastPathComponent)
        guard case .upsert(let mUpsert)? = page.records.first(where: { $0.id == mID }) else {
            Issue.record("missing edge meeting"); return
        }
        #expect(mUpsert.passages.contains { $0.text == "Marked moment: second mark" && $0.seconds == 10 })
        #expect(mUpsert.passages.contains { $0.text == "Huge time." && $0.seconds == Int(Int32.max) })
        #expect(mUpsert.passages.contains { $0.text == "Negative time." && $0.seconds == 0 })

        guard case .upsert(let rUpsert)? = page.records.first(where: { $0.id == rec.id.uuidString }) else {
            Issue.record("missing sibling-frames recording"); return
        }
        #expect(rUpsert.activity?.seconds == Int(Int32.max))
        #expect(rUpsert.passages.allSatisfy { $0.imagePath == nil })
        #expect(rUpsert.passages.contains { $0.text == "OCR kept" })

        // Access revocation mid-export aborts without returning revoked content.
        let calls = Mutex(0)
        let revokingLedger = LibraryExportLedger(dataDirectory: sandbox.root, meetingsRoot: sandbox.meetingsRoot,
                                                 recordingsRoot: sandbox.recordingsRoot, access: {
            let count = calls.withLock { $0 += 1; return $0 }
            return LibraryExportAccess(meetings: count == 1, recordings: false)
        })
        #expect(throws: LibraryExportLedger.ExportError.accessRevoked) { _ = try revokingLedger.export() }
    }

    @Test func environmentIsolationPreventsConsentBypassOnRealStorage() throws {
        let real = try Fixtures.temporaryDirectory()
        let aliasParent = try Fixtures.temporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: real)
            try? FileManager.default.removeItem(at: aliasParent)
        }
        let plist = try PropertyListSerialization.data(fromPropertyList: ["meetings.enabled": true, "mcpRecordingsEnabled": true],
                                                       format: .xml, options: 0)
        try plist.write(to: real.appendingPathComponent(LibraryExportCLI.syntheticPreferencesFile))
        let symlink = aliasParent.appendingPathComponent("sneaky")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: real)
        let wrapper = aliasParent.appendingPathComponent("wrapper", isDirectory: true)
        try FileManager.default.createDirectory(at: wrapper, withIntermediateDirectories: true)
        try plist.write(to: wrapper.appendingPathComponent(LibraryExportCLI.syntheticPreferencesFile))
        try FileManager.default.createSymbolicLink(at: wrapper.appendingPathComponent("Meetings"),
                                                   withDestinationURL: real.appendingPathComponent("Meetings"))

        // Pointing directly, via symlink, or via symlinked Meetings/Recordings child at realDataDirectory refuses synthetic preferences!
        for path in [real.path, symlink.path, real.appendingPathComponent("Meetings").path, wrapper.path] {
            let env = LibraryExportCLI.resolveEnvironment(
                environment: [LibraryExportCLI.dataDirEnv: path],
                realDataDirectory: real,
                defaults: { _ in false }
            )
            #expect(!env.isIsolated, "\(path)")
            #expect(!env.bool(forKey: "meetings.enabled"))
            #expect(!env.bool(forKey: MCPLibraryAccess.recordingsKey))
        }

        // Mid-session swap of an isolated fixture child onto real storage fails closed!
        let dynamicDir = aliasParent.appendingPathComponent("dynamic", isDirectory: true)
        try FileManager.default.createDirectory(at: dynamicDir, withIntermediateDirectories: true)
        try plist.write(to: dynamicDir.appendingPathComponent(LibraryExportCLI.syntheticPreferencesFile))
        let dynamicEnv = LibraryExportCLI.resolveEnvironment(
            environment: [LibraryExportCLI.dataDirEnv: dynamicDir.path],
            realDataDirectory: real,
            defaults: { _ in false }
        )
        #expect(dynamicEnv.isIsolated && dynamicEnv.bool(forKey: MCPLibraryAccess.recordingsKey))
        try FileManager.default.createSymbolicLink(at: dynamicDir.appendingPathComponent("Recordings"),
                                                   withDestinationURL: real.appendingPathComponent("Recordings"))
        #expect(!dynamicEnv.bool(forKey: MCPLibraryAccess.recordingsKey))

        // Strict argument parsing rejects malformed cursors and bad limits.
        #expect(throws: LibraryExportCLI.ParseError.self) { try LibraryExportCLI.parse(["--since", "no-colon"]) }
        #expect(throws: LibraryExportCLI.ParseError.self) { try LibraryExportCLI.parse(["--since", "epoch:-1"]) }
        #expect(throws: LibraryExportCLI.ParseError.self) { try LibraryExportCLI.parse(["--since", ":0"]) }
        #expect(throws: LibraryExportCLI.ParseError.self) { try LibraryExportCLI.parse(["--limit", "0"]) }
        #expect(throws: LibraryExportCLI.ParseError.self) { try LibraryExportCLI.parse(["--limit", "1001"]) }
        #expect(throws: LibraryExportCLI.ParseError.self) { try LibraryExportCLI.parse(["--unknown"]) }
        let parsed = try LibraryExportCLI.parse(["--since", "abc-123:42", "--limit", "50"])
        #expect(parsed == LibraryExportCLI.Options(since: LibraryExportCursor(epoch: "abc-123", seq: 42), limit: 50))
    }
}
