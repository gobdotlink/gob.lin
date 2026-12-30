import Foundation
import GoblinCore
import Testing
@testable import GoblinMeetings

// Synthetic meetings and voices only. Two devices' libraries talk through a stand-in for iCloud; the engine that
// carries the records has its own tests in GoblinCore.

private final class Switch: @unchecked Sendable {
    private let lock = NSLock()
    private var on: Bool
    init(_ on: Bool) { self.on = on }
    var isOn: Bool { lock.withLock { on } }
    func set(_ value: Bool) { lock.withLock { on = value } }
}

/// One device: its meetings folder, People beside it, and Sync Meetings over both.
private struct Device {
    let root: URL
    let store: MeetingStore
    let people: PeopleStore
    let sync: MeetingsSync
    let remembersVoices: Switch

    init(_ base: URL, _ name: String, remembersVoices: Bool = false) {
        root = base.appendingPathComponent(name).appendingPathComponent("Meetings")
        people = PeopleStore(meetingsRoot: root)
        let voices = Switch(remembersVoices)
        self.remembersVoices = voices
        var options = Fixtures.options(spans: [DiarizedSpan(speaker: 0, start: 0, end: 7.5), DiarizedSpan(speaker: 1, start: 7.9, end: 15),
                                               DiarizedSpan(speaker: 0, start: 23.9, end: 40)])
        options.voices = MeetingVoiceOptions(enabled: { voices.isOn }, embed: { _ in print(0) }, people: people)
        store = MeetingStore(root: root, options: options)
        sync = MeetingsSync(store: store)
    }

    /// A processed call between two remote voices and the person, under a title iCloud couldn't take as a record name.
    func record(_ name: String = "2027-02-01 090000 Planning – café") async throws -> (id: String, directory: URL) {
        let directory = try Fixtures.meeting(in: root, name: name, title: "Planning – café", seconds: 40, segments: [
            Fixtures.segment(.system, "okay so the plan is to ship the Kestral release on Friday if the tests pass", at: 0.2),
            Fixtures.segment(.system, "I can write the release notes for Kestral and send them round by Thursday", at: 8.0),
            Fixtures.segment(.microphone, "great and I will check the pricing page with Priya before we announce anything", at: 16.0),
            Fixtures.segment(.system, "we still have not agreed whether the free tier keeps the export button so let us leave that for next week", at: 24.0),
        ])
        try JSONEncoder.pretty.encode(MeetingParticipants(all: ["Alex Rivera", "Priya Shah"], me: "Alex Rivera"))
            .write(to: directory.appendingPathComponent(MeetingStorage.participantsFile))
        try MeetingMarks.write([MeetingMark(t: 9, label: "notes")], to: directory)
        try MeetingTypedNotes.write("ask about pricing", to: directory)
        try await store.process(name)
        return (name, directory)
    }

    func writeNotes(_ id: String, summary: String) async throws {
        let answer: [String: Any] = ["title": "Friday release plan", "summary": summary, "decisions": [["text": "Ship on Friday.", "status": "decided", "line": 1]],
                                     "actionItems": [["task": "Write the release notes", "owner": "S2", "due": "by Thursday", "line": 2]],
                                     "sections": [], "marks": [], "fixes": []]
        let data = try JSONSerialization.data(withJSONObject: answer)
        try await store.writeNotes(id, settings: NotesSettings(tool: .codex, model: "a-model", effort: "medium"), vocabulary: [], runner: { _ in data })
    }

    var folders: [String] {
        get async { await store.list().map(\.id) }
    }
}

private func print(_ level: Int) -> [Float] {
    var vector = [Float](repeating: 0, count: VoiceprintModel.dimensions)
    vector[level] = 1
    return vector
}

private func json(_ directory: URL, _ file: String) throws -> Any {
    try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent(file)))
}

/// Says `file` was last written `seconds` ago, as an edit made then would have left it.
private func age(_ directory: URL, _ file: String, by seconds: TimeInterval) throws {
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-seconds)],
                                          ofItemAtPath: directory.appendingPathComponent(file).path)
}

/// iCloud's zone in miniature, answering as iCloud does: a save made against an older copy gets iCloud's copy back,
/// and a save of a record that's gone is told so.
private actor Cloud {
    private(set) var records: [String: SyncedRemoteRecord] = [:]

    func push(_ device: Device) async throws {
        for _ in 0..<5 {
            let pending = try await device.sync.pendingChanges()
            if pending == SyncedLibraryPending() { return }
            for name in pending.deletions { records[name] = nil }
            try await device.sync.markDeleted(named: pending.deletions)
            for name in pending.saves {
                guard let outgoing = try await device.sync.outgoingRecord(named: name) else { continue }
                if let held = records[name], held.serverFields != outgoing.serverFields {
                    try await device.sync.applyRemote(saves: [held], deletions: [])
                } else if records[name] == nil, outgoing.serverFields != nil {
                    try await device.sync.applyRemote(saves: [], deletions: [name])
                } else {
                    let saved = SyncedRemoteRecord(name: name, type: outgoing.type, body: outgoing.body, formatVersion: outgoing.formatVersion,
                                                   serverFields: Data(UUID().uuidString.utf8))
                    records[name] = saved
                    try await device.sync.markSent(named: name, serverFields: saved.serverFields, revision: outgoing.revision)
                }
            }
        }
        Issue.record("a device never ran out of things to send")
    }

    /// A fetch of everything: every record, then what iCloud no longer has.
    func pull(_ device: Device) async throws {
        try await device.sync.applyRemote(saves: Array(records.values), deletions: [])
        try await device.sync.deleteMissing(fetched: Set(records.keys))
    }

    /// Both devices send and fetch until neither has anything left to say.
    func sync(_ a: Device, _ b: Device) async throws {
        for _ in 0..<2 {
            try await push(a)
            try await pull(b)
            try await push(b)
            try await pull(a)
        }
        #expect(try await a.sync.pendingChanges() == SyncedLibraryPending())
        #expect(try await b.sync.pendingChanges() == SyncedLibraryPending())
    }

    func records(of type: String) -> [SyncedRemoteRecord] { records.values.filter { $0.type == type } }
}

@Test func oneResponseConfirmsOnlyTheRevisionsThatReachedTheServer() async throws {
    let base = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: base) }
    let device = Device(base, "mac")
    try await device.store.updateLedger { ledger in
        ledger.meetings["meeting"] = .init(folder: "meeting", revision: 2, sent: 0)
        ledger.people["person"] = .init(revision: 1, name: "Alex", nameAt: 0)
        ledger.declined.revision = 3
    }
    try await device.sync.markSent([("meeting", Data([1]), 1), ("person", Data([2]), 1),
                                    (PeopleSync.declinedName, Data([3]), 3), ("gone", Data([4]), 1)])
    let saved = await Device(base, "mac").store.ledger()
    #expect(saved.meetings.count == 1 && saved.people.count == 1)
    #expect(saved.meetings["meeting"]?.server == Data([1]))
    #expect(saved.meetings["meeting"]?.sent == 0)
    #expect(saved.people["person"]?.server == Data([2]))
    #expect(saved.people["person"]?.sent == 1)
    #expect(saved.declined.server == Data([3]) && saved.declined.sent == 3)
}

@Test func aMeetingArrivesAsAnOrdinaryFolderWithoutItsRecordingAndGoesBackUnchanged() async throws {
    let base = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: base) }
    let mac = Device(base, "mac"), phone = Device(base, "phone"), cloud = Cloud()
    let (id, directory) = try await mac.record()
    try await mac.store.rename(id, title: "Release planning")
    try await mac.store.setStarred(id, true)
    try await mac.store.renameSpeaker(id, from: "Speaker 2", to: "Priya Shah")
    try await mac.store.correctSpelling(id, heard: "Kestral", meant: "Kestrel")
    try await mac.writeNotes(id, summary: "[S1] and [S2] agreed to ship on Friday.")

    try await cloud.push(mac)
    let record = try #require(await cloud.records(of: "Meeting").first)
    // The record is named by an ID iCloud can take, the folder's name travels inside, and no word timing goes.
    #expect(UUID(uuidString: record.name) != nil)
    #expect(record.body.count < 20_000)
    let body = try #require(try JSONSerialization.jsonObject(with: record.body) as? [String: Any])
    #expect(body["folder"] as? String == id)
    #expect(!String(decoding: record.body, as: UTF8.self).contains("\"words\""))

    try await cloud.pull(phone)
    let arrived = try #require(await phone.store.list().first)
    let original = try await mac.store.summary(id)
    #expect(arrived.id == id && arrived.state == .ready && !arrived.hasAudio)
    #expect(MeetingStore.hasMeetings(in: phone.root), "One that only arrived shows the Meetings page too")
    #expect(arrived.recordedElsewhere && !original.recordedElsewhere)
    #expect(arrived.title == "Release planning" && arrived.starred)
    #expect(arrived.startedAt == original.startedAt && arrived.endedAt == original.endedAt && arrived.kind == original.kind)
    #expect(arrived.participants == ["Alex Rivera", "Priya Shah"])
    #expect(Set(arrived.speakers) == Set(original.speakers))
    let theirs = try await phone.store.detail(id), ours = try await mac.store.detail(id)
    #expect(theirs.turns.map(\.speaker) == ours.turns.map(\.speaker))
    #expect(theirs.turns.map(\.text) == ours.turns.map(\.text))
    #expect(theirs.turns.first?.text.contains("Kestrel") == true)
    #expect(theirs.typedNotes == "ask about pricing" && theirs.marks == ours.marks)
    #expect(theirs.microphoneAudio == nil && theirs.systemAudio == nil)
    #expect(try await phone.store.corrections(id) == mac.store.corrections(id))
    #expect(try await phone.store.notes(id)?.summary == "[S1] and [S2] agreed to ship on Friday.")
    #expect(try await !phone.store.notesAreStale(id))
    #expect(try await phone.store.fullMarkdown(id).contains("ship the Kestrel release"))
    // Nothing tries to process a meeting that has no recording.
    #expect(await phone.store.repairUnfinished().isEmpty)
    // Asked to anyway, processing refuses: a run would replace the transcript that arrived with an empty one.
    await #expect(throws: MeetingStoreError.notRecordedHere(id)) { try await phone.store.process(id) }
    #expect(try await phone.store.detail(id).turns.map(\.text) == ours.turns.map(\.text))

    // What arrived is what was sent: the phone has nothing to say, and would send the same record.
    #expect(try await phone.sync.pendingChanges() == SyncedLibraryPending())
    let copy = try #require(try await phone.sync.outgoingRecord(named: record.name))
    #expect(copy.body == record.body && copy.alreadySynced)

    // Notes written on the phone, by a tool this build has never heard of, reach the Mac as they are.
    try await phone.writeNotes(id, summary: "Written on the phone.")
    #expect(try await phone.sync.outgoingRecord(named: record.name)?.alreadySynced == false)
    let phoneFolder = phone.root.appendingPathComponent(id)
    var notes = try #require(try json(phoneFolder, MeetingNotesFile.notesFile) as? [String: Any])
    var written = try #require(notes["written"] as? [String: Any])
    written["tool"] = "aToolFromLater"
    notes["written"] = written
    notes["somethingNew"] = ["kept": true]
    try JSONSerialization.data(withJSONObject: notes).write(to: phoneFolder.appendingPathComponent(MeetingNotesFile.notesFile))
    try await cloud.sync(phone, mac)
    let kept = try #require(try json(directory, MeetingNotesFile.notesFile) as? [String: Any])
    #expect((kept["written"] as? [String: Any])?["tool"] as? String == "aToolFromLater")
    #expect(kept["summary"] as? String == "Written on the phone." && kept["somethingNew"] != nil)
    // The Mac still shows them, and anything that saves them again here keeps the tool's name.
    let shown = try #require(try await mac.store.notes(id))
    #expect(shown.summary == "Written on the phone." && shown.written.tool == nil && shown.written.source == "another tool")
    #expect(String(decoding: try JSONEncoder().encode(shown.written), as: UTF8.self).contains("aToolFromLater"))
    // And they survive the Mac sending the meeting again for a change of its own.
    try await mac.store.setStarred(id, false)
    try await cloud.sync(mac, phone)
    #expect(try #require(try json(phoneFolder, MeetingNotesFile.notesFile) as? [String: Any])["somethingNew"] != nil)
    #expect(try await !phone.store.summary(id).starred)

    // The Mac's own copy keeps its word timings and its recording through all of it.
    #expect(try await mac.store.summary(id).hasAudio)
    let attributed = try JSONDecoder.meeting.decode([TranscriptTurn].self, from: Data(contentsOf: directory.appendingPathComponent(MeetingStorage.attributedFile)))
    #expect(attributed.allSatisfy { !$0.words.isEmpty })
}

@Test func theLaterEditWinsPartByPartAndADeletionWinsOverAnEdit() async throws {
    let base = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: base) }
    let mac = Device(base, "mac"), phone = Device(base, "phone"), cloud = Cloud()
    let (id, macFolder) = try await mac.record()
    try await cloud.sync(mac, phone)
    let phoneFolder = phone.root.appendingPathComponent(id)

    // Both change the title, the Mac last. The phone names a voice. Both write notes, the phone last.
    try await phone.store.rename(id, title: "From the phone")
    try age(phoneFolder, MeetingStorage.metadataFile, by: 100)
    try await mac.store.rename(id, title: "From the Mac")
    try age(macFolder, MeetingStorage.metadataFile, by: 50)
    try await phone.store.renameSpeaker(id, from: "Speaker 1", to: "Sam Okafor")
    try await mac.writeNotes(id, summary: "The Mac's notes.")
    try age(macFolder, MeetingNotesFile.notesFile, by: 30)
    try await phone.writeNotes(id, summary: "The phone's notes.")
    try age(phoneFolder, MeetingNotesFile.notesFile, by: 10)

    try await cloud.sync(mac, phone)
    for device in [mac, phone] {
        let meeting = try await device.store.detail(id)
        #expect(meeting.summary.title == "From the Mac")
        #expect(meeting.turns.first?.speaker == "Sam Okafor")
        #expect(try await device.store.notes(id)?.summary == "The phone's notes.")
    }
    // The notes the phone's replaced on the Mac can still be gone back to.
    #expect(try await mac.store.earlierNotes(id).first?.notes.summary == "The Mac's notes.")

    // The Mac deletes the meeting; the phone, not knowing, stars it afterwards. It goes from both, and from iCloud.
    try await mac.store.delete(id)
    try await phone.store.setStarred(id, true)
    // iCloud's copy reaching the Mac before its deletion has gone out doesn't bring the meeting back.
    try await cloud.pull(mac)
    #expect(await mac.folders.isEmpty)
    try await cloud.sync(mac, phone)
    #expect(await mac.folders.isEmpty)
    #expect(await phone.folders.isEmpty)
    #expect(!MeetingStore.hasMeetings(in: phone.root), "What sync keeps beside the meetings isn't one")
    #expect(await cloud.records.isEmpty)
}

@Test func aMeetingGoesUpOnlyOnceItsTranscriptIsReadyAndAgainAfterEachEdit() async throws {
    let base = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: base) }
    let mac = Device(base, "mac"), cloud = Cloud()
    let waiting = try Fixtures.meeting(in: mac.root, name: "2027-02-02 090000 Not processed")
    let live = try Fixtures.meeting(in: mac.root, name: "2027-02-03 090000 Live", ended: false)
    await mac.store.setRecording(live.lastPathComponent, true)
    #expect(try await mac.sync.pendingChanges() == SyncedLibraryPending())
    // Neither was given a name in iCloud, and deleting one leaves nothing to send.
    #expect(MeetingMetadata.read(waiting).syncID == nil)

    let (id, _) = try await mac.record()
    let name = try #require(try await mac.sync.pendingChanges().saves.first)
    #expect(try await mac.sync.pendingChanges().saves.count == 1)
    try await cloud.push(mac)
    #expect(try await mac.sync.pendingChanges() == SyncedLibraryPending())

    let edits: [() async throws -> Void] = [
        { try await mac.store.rename(id, title: "Renamed") },
        { try await mac.store.setStarred(id, true) },
        { try await mac.store.renameSpeaker(id, from: "Speaker 1", to: "Sam Okafor") },
        { try await mac.store.correctSpelling(id, heard: "Kestral", meant: "Kestrel") },
        { try await mac.writeNotes(id, summary: "First.") },
        { try await mac.writeNotes(id, summary: "Rewritten.") },
        { try await mac.store.deleteNotes(id) },
    ]
    for edit in edits {
        let before = await cloud.records[name]?.body
        try await edit()
        #expect(try await mac.sync.pendingChanges().saves == [name])
        try await cloud.push(mac)
        #expect(await cloud.records[name]?.body != before)
    }

    // One too big for an iCloud record stays here, whatever changes later.
    try await mac.sync.markLocalOnly(named: name)
    try await mac.store.setStarred(id, false)
    #expect(try await mac.sync.pendingChanges() == SyncedLibraryPending())
}

@Test func nothingIsWrittenForSyncUntilItLooksAndAFolderThatGoesMissingIsNoDeletion() async throws {
    let base = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: base) }
    let mac = Device(base, "mac"), cloud = Cloud()
    let (first, directory) = try await mac.record()
    let (second, _) = try await mac.record("2027-02-05 090000 Second")
    try await mac.store.delete(second)
    let ledger = mac.root.appendingPathComponent(MeetingSyncLedger.file)
    #expect(!FileManager.default.fileExists(atPath: ledger.path))
    #expect(MeetingMetadata.read(directory).syncID == nil)
    #expect(await !mac.sync.isEnabled())
    #expect(await mac.sync.status() == .off)

    try await mac.sync.setEnabled(true)
    #expect(await mac.sync.status() == .syncing)
    try await cloud.push(mac)
    // An older gob.lin rewrites meeting.json without the name it doesn't know: the meeting gets the same one back.
    let name = try #require(MeetingMetadata.read(directory).syncID)
    var metadata = MeetingMetadata.read(directory)
    metadata.syncID = nil
    metadata.starred = true
    try metadata.write(directory)
    try await cloud.push(mac)
    #expect(MeetingMetadata.read(directory).syncID == name)
    #expect(await cloud.records.count == 1)

    // The folder is moved away by hand, or its disk isn't there: nothing is deleted anywhere.
    try FileManager.default.moveItem(at: directory, to: base.appendingPathComponent("moved"))
    #expect(try await mac.sync.pendingChanges() == SyncedLibraryPending())
    try FileManager.default.moveItem(at: base.appendingPathComponent("moved"), to: directory)

    // Gone for good, it comes back whole with the next fetch of everything, without its recording.
    try FileManager.default.removeItem(at: directory)
    try await cloud.pull(mac)
    let back = try await mac.store.detail(first)
    #expect(back.turns.count == 4 && back.summary.starred && !back.summary.hasAudio)

    // Sync turned itself off: the switch says why until it's turned on again.
    try await mac.sync.turnedOff(.purged)
    #expect(await !mac.sync.isEnabled())
    #expect(await mac.sync.status() == .purged)
    #expect(await mac.folders == [first])
}

/// The engine fetches a page again when applying it throws, so the error has to reach it, and the second try has to end
/// where an unbroken one would.
@Test func aPageStoppedByABusyMeetingArrivesWholeTheNextTime() async throws {
    let base = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: base) }
    let mac = Device(base, "mac"), phone = Device(base, "phone"), cloud = Cloud()
    let first = try await mac.record("2027-02-01 090000 First").id, busy = try await mac.record("2027-02-02 090000 Busy").id
    let last = try await mac.record("2027-02-03 090000 Last").id
    try await cloud.push(mac)
    try await cloud.pull(phone)
    for id in [first, busy, last] { try await mac.store.rename(id, title: "Renamed") }
    try await cloud.push(mac)
    let page = await cloud.records(of: MeetingSyncRecord.type).sorted { String(decoding: $0.body, as: UTF8.self) < String(decoding: $1.body, as: UTF8.self) }
    let damaged = SyncedRemoteRecord(name: UUID().uuidString, type: MeetingSyncRecord.type, body: Data("{\"folder\":".utf8),
                                     formatVersion: 1, serverFields: Data())

    await phone.store.setRecording(busy, true)
    await #expect(throws: MeetingStoreError.self) { try await phone.sync.applyRemote(saves: [damaged] + page, deletions: []) }
    await phone.store.setRecording(busy, false)
    try await phone.sync.applyRemote(saves: [damaged] + page, deletions: [])

    #expect(await phone.store.list().map(\.title) == ["Renamed", "Renamed", "Renamed"])
    #expect(try await phone.sync.pendingChanges() == SyncedLibraryPending())
}

@Test func aCopiedFolderGetsItsOwnRecordAndDeletingFindsTheRecordByFolder() async throws {
    let base = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: base) }
    let mac = Device(base, "mac"), cloud = Cloud()
    let (id, directory) = try await mac.record()
    try await cloud.push(mac)
    let original = try #require(MeetingMetadata.read(directory).syncID)

    // A copy made in Finder carries the original's name in iCloud, and is looked at first.
    let copy = mac.root.appendingPathComponent(id + " copy")
    try FileManager.default.copyItem(at: directory, to: copy)
    #expect(await mac.folders == [copy.lastPathComponent, id])
    try await cloud.push(mac)
    #expect(MeetingMetadata.read(directory).syncID == original)
    let copied = try #require(MeetingMetadata.read(copy).syncID)
    #expect(copied != original)
    #expect(await cloud.records.count == 2)

    // An older gob.lin dropped the name from meeting.json, and the meeting is deleted: iCloud hears all the same.
    var metadata = MeetingMetadata.read(directory)
    metadata.syncID = nil
    try metadata.write(directory)
    try await mac.store.delete(id)
    try await cloud.push(mac)
    #expect(await Set(cloud.records.keys) == [copied.uuidString])
}

@Test func aRenamedFolderKeepsItsRecordAndACopyOfItGetsItsOwn() async throws {
    let base = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: base) }
    let mac = Device(base, "mac"), cloud = Cloud()
    let (_, directory) = try await mac.record()
    try await cloud.push(mac)
    let original = try #require(MeetingMetadata.read(directory).syncID)

    // Renamed in Finder: still the same meeting in iCloud.
    var name = "Planning renamed"
    try FileManager.default.moveItem(at: directory, to: mac.root.appendingPathComponent(name))
    // Before any scan, deleting it would still reach iCloud, and its confirmation says so.
    #expect(await mac.sync.hasICloudCopy(of: name))
    try await cloud.push(mac)
    #expect(MeetingMetadata.read(mac.root.appendingPathComponent(name)).syncID == original)
    #expect(await Set(cloud.records.keys) == [original.uuidString])

    // A rename that only changes case, on a volume that takes both spellings as one folder.
    let insensitive = FileManager.default.fileExists(atPath: mac.root.appendingPathComponent(name.uppercased()).path)
    if insensitive {
        try FileManager.default.moveItem(at: mac.root.appendingPathComponent(name), to: mac.root.appendingPathComponent(name.uppercased()))
        name = name.uppercased()
        #expect(await mac.folders == [name])
        try await cloud.push(mac)
        #expect(MeetingMetadata.read(mac.root.appendingPathComponent(name)).syncID == original)
        #expect(await Set(cloud.records.keys) == [original.uuidString])
    }

    // A copy of the renamed folder still gets its own; deleting it leaves the original's record alone.
    let copy = name + " copy"
    try FileManager.default.copyItem(at: mac.root.appendingPathComponent(name), to: mac.root.appendingPathComponent(copy))
    try await cloud.push(mac)
    #expect(MeetingMetadata.read(mac.root.appendingPathComponent(name)).syncID == original)
    #expect(await cloud.records.count == 2)
    try await mac.store.delete(copy)
    try await cloud.push(mac)
    #expect(await Set(cloud.records.keys) == [original.uuidString])

    // Deleting the renamed meeting deletes its record.
    try await mac.store.delete(name)
    try await cloud.push(mac)
    #expect(await cloud.records.isEmpty)
}

@Test func losingICloudNeverTakesARecordingAndOnlySigningOutTakesWhatCameFromOtherDevices() async throws {
    let base = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: base) }
    let mac = Device(base, "mac"), phone = Device(base, "phone"), cloud = Cloud()
    let (mine, directory) = try await mac.record()
    let (theirs, _) = try await phone.record("2027-02-06 100000 In the room")
    try await cloud.sync(mac, phone)
    #expect(await Set(mac.folders) == [mine, theirs])
    let audio = directory.appendingPathComponent(MeetingStorage.audioFile(.microphone)).path

    // iCloud's copy was deleted, or its keys were reset: everything stays, and only this Mac's own goes up again.
    try await mac.sync.forgetServerState(keepingOthers: true)
    #expect(await Set(mac.folders) == [mine, theirs])
    let pending = try await mac.sync.pendingChanges()
    #expect(pending.saves.count == 1 && pending.deletions.isEmpty)
    #expect(try await mac.sync.outgoingRecord(named: pending.saves[0])?.serverFields == nil)
    // It merges with the copy iCloud still has rather than making a second meeting.
    try await cloud.sync(mac, phone)
    #expect(await cloud.records.count == 2)

    // Signed out: the phone's meeting belonged to the account that left. The Mac's own stays, recording and all.
    try await mac.sync.signedOut()
    #expect(await mac.folders == [mine])
    #expect(FileManager.default.fileExists(atPath: audio))
    #expect(try await mac.sync.pendingChanges() == SyncedLibraryPending())
    // The same account back: what went returns.
    try await cloud.pull(mac)
    #expect(await Set(mac.folders) == [mine, theirs])

    // A different account: the same, and nothing the old account knew is sent to the new one as a change.
    try await mac.store.delete(theirs)
    try await mac.sync.forgetServerState(keepingOthers: false)
    #expect(await mac.folders == [mine])
    #expect(FileManager.default.fileExists(atPath: audio))
    let next = try await mac.sync.pendingChanges()
    #expect(next.saves.count == 1 && next.deletions.isEmpty)
}

// MARK: People

private func voice(_ label: String, _ level: Int) -> MeetingVoice {
    MeetingVoice(label: label, track: .system, seconds: 20, clipStart: 0, clipEnd: 5, embedding: print(level))
}

private extension Device {
    /// Learns `name` from a call that started `daysAgo` days ago, with this device's person on the mic as `me`.
    func hear(_ name: String, in meeting: String, daysAgo: Double = 1, me: String? = nil, level: Int = 1) throws {
        try people.learn(meetingID: meeting, title: meeting, startedAt: Date(timeIntervalSince1970: 1_800_000_000 - daysAgo * 86_400),
                         inPerson: false, voices: [voice("Speaker 1", level), MeetingVoice(label: "You", track: .microphone, seconds: 20, clipStart: 0, clipEnd: 5, embedding: print(9))],
                         names: ["Speaker 1": name], me: me)
    }

    func person(_ name: String) -> Person? { people.people().first { $0.name == name } }
    var declined: Set<String> { Set((try? people.updateDocument { $0.declined ?? [] }) ?? []) }
}

@Test func peopleFromTwoDevicesBecomeOneLibraryAndWhatWasRemovedStaysRemoved() async throws {
    let base = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: base) }
    let mac = Device(base, "mac", remembersVoices: true), phone = Device(base, "phone", remembersVoices: true), cloud = Cloud()
    // Each learns Mira from a meeting of its own before they've met, and each has its own "me".
    try mac.hear("Mira Patel", in: "m1", me: "Ana Ruiz")
    try phone.hear("Mira Patel", in: "m2")
    #expect(mac.person("Mira Patel")?.id != phone.person("Mira Patel")?.id)

    try await cloud.sync(mac, phone)
    for device in [mac, phone] {
        let known = device.people.people()
        // One Mira with both samples; one "me", under the name someone gave rather than the stand-in.
        #expect(known.map(\.name) == ["Ana Ruiz", "Mira Patel"])
        #expect(known.filter(\.isMe).count == 1 && known.first?.isMe == true)
        #expect(known.map { Set($0.samples.map(\.meetingID)) } == [["m1", "m2"], ["m1", "m2"]])
    }
    #expect(mac.people.people() .map(\.id) == phone.people.people().map(\.id))
    #expect(await cloud.records(of: "Person").count == 2)

    // The Mac removes the phone's sample of Mira while the phone learns another: the removed one stays removed, on
    // both, and neither learns that voice of that meeting again.
    let mira = try #require(mac.person("Mira Patel"))
    try mac.people.removeSample(try #require(mira.samples.first { $0.meetingID == "m2" }).id, from: mira.id)
    try phone.hear("Mira Patel", in: "m3")
    try await cloud.sync(mac, phone)
    for device in [mac, phone] {
        #expect(Set(device.person("Mira Patel")?.samples.map(\.meetingID) ?? []) == ["m1", "m3"])
        #expect(device.declined == [PeopleStore.key("m2", "Speaker 1")])
    }

    // The name follows the last edit.
    try mac.people.rename(mira.id, to: "Mira P.")
    _ = try await mac.sync.pendingChanges()
    try phone.people.rename(mira.id, to: "Mira Patel-Jones")
    try await cloud.sync(mac, phone)
    #expect(mac.person("Mira Patel-Jones") != nil && phone.person("Mira Patel-Jones") != nil)
    #expect(mac.people.people().count == 2 && phone.people.people().count == 2)

    // The Mac forgets her while the phone hears her again: the removal isn't undone by the phone's copy.
    try mac.people.remove(mira.id)
    try phone.hear("Mira Patel-Jones", in: "m4")
    // Nor by iCloud's, reaching the Mac before its removal has gone out.
    try await cloud.pull(mac)
    #expect(mac.people.people().map(\.name) == ["Ana Ruiz"])
    try await cloud.sync(mac, phone)
    for device in [mac, phone] {
        #expect(device.people.people().map(\.name) == ["Ana Ruiz"])
        #expect(device.declined.isSuperset(of: [PeopleStore.key("m1", "Speaker 1"), PeopleStore.key("m3", "Speaker 1")]))
    }
    #expect(await cloud.records(of: "Person").count == 1)
}

@Test func theSampleCapHoldsAfterTwoDevicesSamplesAreCombined() async throws {
    let base = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: base) }
    let mac = Device(base, "mac", remembersVoices: true), phone = Device(base, "phone", remembersVoices: true), cloud = Cloud()
    // Twenty meetings each, the Mac's on odd days and the phone's on even ones.
    for index in 0..<20 {
        try mac.hear("Mira Patel", in: "mac-\(index)", daysAgo: Double(index * 2 + 1))
        try phone.hear("Mira Patel", in: "phone-\(index)", daysAgo: Double(index * 2))
    }
    try await cloud.sync(mac, phone)
    let ours = try #require(mac.person("Mira Patel")), theirs = try #require(phone.person("Mira Patel"))
    #expect(ours.samples.count == PeopleStore.samplesPerPerson)
    #expect(Set(ours.samples.map(\.id)) == Set(theirs.samples.map(\.id)))
    // The newest twenty-four of the forty, twelve from each.
    #expect(Set(ours.samples.map(\.meetingID)) == Set((0..<12).flatMap { ["mac-\($0)", "phone-\($0)"] }))
    #expect(mac.declined == phone.declined && mac.declined.count >= 16)
}

@Test func peopleSyncOnlyWhileVoicesAreRememberedAndForgettingThemDeletesNobodyElsewhere() async throws {
    let base = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: base) }
    let mac = Device(base, "mac", remembersVoices: true), phone = Device(base, "phone"), cloud = Cloud()
    try await mac.sync.setEnabled(true)
    try await phone.sync.setEnabled(true)
    try mac.hear("Mira Patel", in: "m1", me: "Ana Ruiz")
    try await cloud.sync(mac, phone)
    // The phone doesn't remember voices: no voiceprint is kept there.
    #expect(!FileManager.default.fileExists(atPath: phone.people.url.path))
    #expect(await !phone.sync.needsEverything())

    // Turned on, it asks for everything, and gets the Mac's people.
    phone.remembersVoices.set(true)
    #expect(await phone.sync.needsEverything())
    try await cloud.pull(phone)
    #expect(await !phone.sync.needsEverything())
    #expect(phone.people.people().map(\.name) == ["Ana Ruiz", "Mira Patel"])

    // Voices turned on while a fetch of everything is on its way: the people that came before are fetched again.
    let tablet = Device(base, "tablet")
    try await tablet.sync.setEnabled(true)
    try await tablet.sync.applyRemote(saves: Array(await cloud.records.values), deletions: [])
    tablet.remembersVoices.set(true)
    try await tablet.sync.deleteMissing(fetched: Set(await cloud.records.keys))
    #expect(await tablet.sync.needsEverything())
    try await cloud.pull(tablet)
    #expect(await !tablet.sync.needsEverything())
    #expect(tablet.people.people().map(\.name) == ["Ana Ruiz", "Mira Patel"])

    // The Mac forgets every voice. That's this Mac's choice: nobody is deleted from iCloud or from the phone.
    mac.remembersVoices.set(false)
    try await mac.store.forgetVoices()
    try await cloud.sync(mac, phone)
    #expect(await cloud.records(of: "Person").count == 2)
    #expect(phone.people.people().count == 2)
    // Remembered again, the Mac gets them back from iCloud.
    mac.remembersVoices.set(true)
    #expect(await mac.sync.needsEverything())
    try await cloud.sync(mac, phone)
    #expect(mac.people.people().map(\.name) == ["Ana Ruiz", "Mira Patel"])
}

@Test func whatRecordingsTaughtNeverLeavesTheMacItWasHeardOn() async throws {
    let base = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: base) }
    let mac = Device(base, "mac", remembersVoices: true), phone = Device(base, "phone", remembersVoices: true), cloud = Cloud()
    let first = VoiceSample.meetingID(ofRecording: UUID()), second = VoiceSample.meetingID(ofRecording: UUID())
    func record(_ recording: String, _ names: [String: String], level: Int = 1) throws {
        try mac.people.learn(meetingID: recording, title: "Recording", startedAt: Date(timeIntervalSince1970: 1_800_000_000), inPerson: false,
                             voices: names.keys.map { voice($0, level) }, names: names, me: nil)
    }
    /// What iCloud has of People now, as text.
    func sent() async -> String {
        await (cloud.records(of: PeopleSync.personType) + cloud.records(of: PeopleSync.declinedType)).map { String(decoding: $0.body, as: UTF8.self) }.joined()
    }
    // Mira is known from a meeting on each device, and from two recordings on the Mac, one of which was taken out of
    // People. Jonas and the person at the Mac are only in recordings.
    try record(first, ["Speaker 1": "Mira Patel", "Speaker 2": "Jonas", "Speaker 3": "You"])
    try mac.hear("Mira Patel", in: "m1")
    try record(second, ["Speaker 4": "Mira Patel"])
    let taken = try #require(mac.person("Mira Patel")?.samples.first { $0.meetingID == second })
    try mac.people.removeSample(taken.id, from: try #require(mac.person("Mira Patel")).id)
    try phone.hear("Mira Patel", in: "m2")

    try await cloud.sync(mac, phone)
    let text = await sent()
    #expect(text.contains("Mira Patel") && !text.contains("recording:") && !text.contains("Jonas"))
    #expect(phone.people.people().map(\.name) == ["You", "Mira Patel"])
    #expect(Set(phone.person("Mira Patel")?.samples.map(\.meetingID) ?? []) == ["m1", "m2"])
    #expect(phone.declined.isEmpty)
    // On the Mac they're all still there, under whoever Mira is now that the two were made one.
    #expect(Set(mac.person("Mira Patel")?.samples.map(\.meetingID) ?? []) == ["m1", "m2", first])
    #expect(mac.person("Mira Patel")?.id == phone.person("Mira Patel")?.id)
    #expect(mac.person("Jonas")?.samples.map(\.meetingID) == [first])
    #expect(mac.people.people().first(where: \.isMe)?.samples.contains { $0.meetingID == first } == true)
    #expect(mac.declined == [PeopleStore.key(second, "Speaker 4")])

    // Naming another recording is nothing to send. Once a meeting has Jonas too, he goes, without the recordings.
    try record(second, ["Speaker 5": "Jonas"])
    #expect(try await mac.sync.pendingChanges() == SyncedLibraryPending())
    try mac.hear("Jonas", in: "m3", level: 3)
    try await cloud.sync(mac, phone)
    #expect(phone.person("Jonas")?.samples.map(\.meetingID) == ["m3"])
    #expect(await !sent().contains("recording:"))

    // Forgotten on the phone, Mira stays on the Mac only as its recordings know her, and isn't sent again.
    try phone.people.remove(try #require(phone.person("Mira Patel")).id)
    try await cloud.push(phone)
    try await cloud.pull(mac)
    try await cloud.sync(mac, phone)
    #expect(mac.person("Mira Patel")?.samples.map(\.meetingID) == [first])
    #expect(phone.person("Mira Patel") == nil)
    #expect(await !sent().contains("Mira Patel"))
}

@Test func youNamedOnlyInARecordingStayOnTheMacOnceTakenBack() async throws {
    let base = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: base) }
    let mac = Device(base, "mac", remembersVoices: true), phone = Device(base, "phone", remembersVoices: true), cloud = Cloud()
    let recording = VoiceSample.meetingID(ofRecording: UUID())
    for names in [["Speaker 1": "You"], [:]] {
        try mac.people.learn(meetingID: recording, title: "Recording", startedAt: Date(timeIntervalSince1970: 1_800_000_000), inPerson: false,
                             voices: [voice("Speaker 1", 1)], names: names, me: nil)
    }
    let you = mac.people.people()
    #expect(you.map(\.isMe) == [true] && you.first?.samples.isEmpty == true)
    #expect(try await mac.sync.pendingChanges() == SyncedLibraryPending())
    #expect(mac.people.namesFromMeetings().isEmpty)
    // Someone else's arrival leaves them as they are.
    try phone.people.learn(meetingID: "m1", title: "m1", startedAt: Date(timeIntervalSince1970: 1_800_000_000), inPerson: false,
                           voices: [voice("Speaker 1", 2)], names: ["Speaker 1": "Mira Patel"], me: nil)
    try await cloud.sync(mac, phone)
    #expect(phone.people.people().map(\.name) == ["Mira Patel"])
    #expect(Set(mac.people.people().map(\.name)) == ["You", "Mira Patel"])
    #expect(mac.people.people().first(where: \.isMe) == you.first)
}

@Test func whatARecordingTaughtFollowsSomeoneMergedOnAnotherDevice() async throws {
    let base = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: base) }
    let mac = Device(base, "mac", remembersVoices: true), phone = Device(base, "phone", remembersVoices: true), cloud = Cloud()
    let recording = VoiceSample.meetingID(ofRecording: UUID())
    try mac.hear("Mira", in: "m1")
    try mac.hear("Ana", in: "m2", level: 2)
    try mac.people.learn(meetingID: recording, title: "Recording", startedAt: Date(timeIntervalSince1970: 1_800_000_000), inPerson: false,
                         voices: [voice("Speaker 1", 1)], names: ["Speaker 1": "Mira"], me: nil)
    try await cloud.sync(mac, phone)

    try phone.people.merge(try #require(phone.person("Mira")).id, into: try #require(phone.person("Ana")).id)
    try await cloud.push(phone)
    try await cloud.pull(mac)
    #expect(mac.person("Mira") == nil)
    #expect(Set(mac.person("Ana")?.samples.map(\.meetingID) ?? []) == ["m1", "m2", recording])
    try await cloud.sync(mac, phone)
    #expect(Set(phone.person("Ana")?.samples.map(\.meetingID) ?? []) == ["m1", "m2"])
}

@Test func mergingPeopleGivesTheSameAnswerInAnyOrder() {
    func person(_ name: String, id: String, me: Bool = false, nameAt: Double = 0, samples: [String] = [], removed: [String] = []) -> SyncedPerson {
        let samples = samples.map { VoiceSample(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000\($0)")!, meetingID: "m\($0)", meetingTitle: "", label: "Speaker 1",
                                                track: .system, heardAt: Date(timeIntervalSince1970: Double($0)!), seconds: 20, clipStart: 0, clipEnd: 5,
                                                inPerson: false, embedding: [1]) }
        return PeopleSync.synced(Person(id: UUID(uuidString: "\(id)0000000-0000-0000-0000-000000000000")!, name: name, isMe: me, samples: samples,
                                        createdAt: Date(timeIntervalSince1970: 0)),
                                 nameAt: nameAt, removed: Dictionary(uniqueKeysWithValues: removed.map { ("00000000-0000-0000-0000-0000000000\($0)", 5.0) }))
    }
    // Two copies of one person: samples united, less the removed; the later name; either way round.
    let here = person("Mira", id: "A", nameAt: 10, samples: ["11", "12"], removed: ["13"])
    let there = person("Mira Patel", id: "A", nameAt: 20, samples: ["12", "13", "14"])
    let merged = PeopleSync.merge(here, there)
    #expect(merged == PeopleSync.merge(there, here))
    #expect(merged.person.name == "Mira Patel" && merged.person.samples.map(\.meetingID) == ["m14", "m12", "m11"])

    // Two people who are "me", and two of one name, each become one: the smaller ID, whatever order they come in.
    let people = [person("You", id: "D", me: true, samples: ["21"]), person("Ana Ruiz", id: "B", me: true, samples: ["22"]),
                  person("Sam", id: "C", samples: ["23"]), person("sam", id: "A", samples: ["24"]), person("Lee", id: "E")]
    let settled = PeopleSync.settle(people)
    #expect(settled == PeopleSync.settle(people.reversed()) && settled == PeopleSync.settle(settled))
    #expect(settled.map(\.person.id.uuidString.first) == ["A", "B", "E"])
    #expect(settled.filter(\.person.isMe).map(\.person.name) == ["Ana Ruiz"])
    #expect(settled.map { $0.person.samples.count } == [2, 2, 0])
}
