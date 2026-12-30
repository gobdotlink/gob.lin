import Foundation
import GoblinCore

/// A meeting as iCloud holds it: one record, named by the meeting's `syncID`, whose body is this JSON.
///
///     { "folder":     the meeting's ID, the same on every device
///       "recorded":   what the recording fixed: title, kind, source, dates, participants, marks, typed notes
///       "info":       { "at": …, "value": { "title", "starred" } }
///       "transcript": { "at": …, "value": { "turns", "speakers", "corrections" } }
///       "notes":      { "at": …, "value": { "notes", "stale" } } }
///
/// `info`, `transcript` and `notes` are the parts a person changes afterwards. Each carries when it was last edited,
/// and the later edit wins, part by part. The parts are the folder's own files as JSON, passed through untouched, so
/// a key or a value this build doesn't know (a notes tool added later) survives the trip in both directions.
// ponytail: a key added beside the parts later is dropped when an older build sends the meeting again; raise
// `MeetingsSync.formatVersion` for one that has to survive.
enum MeetingSyncRecord {
    static let type = "Meeting"
    /// In the order they're written: the notes' freshness is judged against the transcript.
    static let parts = ["info", "transcript", "notes"]
    typealias JSON = [String: Any]

    // MARK: Reading a folder

    /// The three parts as the folder has them now.
    static func parts(in directory: URL) -> [String: JSON] {
        let metadata = MeetingMetadata.read(directory)
        var info: JSON = ["starred": metadata.starred]
        info["title"] = metadata.title
        let transcript: JSON = ["turns": turns(directory),
                                "speakers": json(directory, MeetingStorage.speakersFile) as? JSON ?? [:],
                                "corrections": json(directory, MeetingCorrections.file) as? [Any] ?? []]
        var notes: JSON = [:]
        if var written = json(directory, MeetingNotesFile.notesFile) as? JSON {
            // The notes remember the transcript they were written from by a hash of its file, which differs on a
            // device that holds it without word timings. So what travels is whether they're out of date.
            var provenance = written["written"] as? JSON ?? [:]
            notes["stale"] = provenance["transcriptHash"] as? String != MeetingNotesFile.sourceHash(directory)
            provenance["transcriptHash"] = nil
            written["written"] = provenance
            notes["notes"] = written
        }
        return ["info": info, "transcript": transcript, "notes": notes]
    }

    /// The transcript as processing left it, before names and corrections, without each word's timing: those are most
    /// of its size, and only playing the recording uses them.
    static func turns(_ directory: URL) -> [JSON] {
        (json(directory, MeetingStorage.attributedFile) as? [Any] ?? []).compactMap { $0 as? JSON }.map { turn in
            var turn = turn
            turn["words"] = nil
            return turn
        }
    }

    static func hash(_ value: Any) -> String {
        MeetingNotesFile.hash((try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data())
    }

    /// Sizes and dates of the files the parts come from.
    static func stamp(_ directory: URL) -> String {
        sources.values.joined().sorted().map { file in
            let values = try? directory.appendingPathComponent(file).resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return "\(values?.fileSize ?? -1)@\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        }.joined(separator: " ")
    }

    private static let sources = ["info": [MeetingStorage.metadataFile],
                                  "transcript": [MeetingStorage.attributedFile, MeetingStorage.speakersFile, MeetingCorrections.file],
                                  "notes": [MeetingNotesFile.notesFile]]

    /// When a part found changed was edited: its newest file's date, or now when that's no later than the edit before.
    /// A part seen for the first time has no known edit, so it loses to any copy that has one: a folder met again after
    /// its ledger was lost never overrides what the person changed elsewhere.
    // ponytail: this device's clock against another's, as with History; a clock that's far off wins or loses edits by
    // as much.
    static func edited(_ part: String, in directory: URL, after previous: Double?) -> Double {
        guard let previous else { return 0 }
        let newest = (sources[part] ?? []).compactMap {
            (try? directory.appendingPathComponent($0).resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate?.timeIntervalSince1970
        }.max()
        if let newest, newest > previous { return newest }
        return Date().timeIntervalSince1970
    }

    /// What the recording fixed, which no later edit changes.
    static func recorded(in directory: URL) -> JSON {
        var recorded: JSON = [:]
        if let session = MeetingStore.session(directory) {
            recorded["title"] = session.title
            recorded["kind"] = (session.kind ?? .call).rawValue
            recorded["source"] = session.source
            recorded["target"] = session.target
            recorded["startedAt"] = session.startedAt.timeIntervalSince1970
            recorded["endedAt"] = session.endedAt?.timeIntervalSince1970
            recorded["stopReason"] = session.stopReason
            recorded["language"] = session.language
        }
        let metadata = MeetingMetadata.read(directory)
        if metadata.interrupted { recorded["interrupted"] = true }
        recorded["sharedHash"] = metadata.sharedHash
        let participants = MeetingParticipants.read(directory)
        if !participants.all.isEmpty { recorded["participants"] = participants.all }
        recorded["me"] = participants.me
        recorded["typedNotes"] = MeetingTypedNotes.read(from: directory)
        recorded["marks"] = try? String(contentsOf: directory.appendingPathComponent(MeetingStorage.marksFile), encoding: .utf8)
        return recorded
    }

    static func body(folder: String, directory: URL, marks: [String: MeetingSyncLedger.Part]) throws -> Data {
        var object: JSON = ["folder": folder, "recorded": recorded(in: directory)]
        for (name, value) in parts(in: directory) { object[name] = ["at": marks[name]?.at ?? 0, "value": value] as JSON }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    struct Remote {
        var folder: String
        var recorded: JSON
        var parts: [String: (at: Double, value: JSON)]
    }

    static func read(_ body: Data) throws -> Remote {
        guard let object = try JSONSerialization.jsonObject(with: body) as? JSON, let folder = object["folder"] as? String else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var remote = Remote(folder: folder, recorded: object["recorded"] as? JSON ?? [:], parts: [:])
        for name in parts {
            guard let part = object[name] as? JSON, let at = part["at"] as? Double, let value = part["value"] as? JSON else { continue }
            remote.parts[name] = (at, value)
        }
        return remote
    }

    // MARK: Writing a folder

    /// A folder for a meeting that arrived from another device. It has no recording, so it's marked as a meeting whose
    /// audio was deleted is, and nothing offers to play or process it.
    static func create(_ directory: URL, id: UUID, recorded: JSON) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = directory.lastPathComponent
        let startedAt = (recorded["startedAt"] as? Double).map(Date.init(timeIntervalSince1970:))
            ?? MeetingStorage.date(fromFolderName: name) ?? Date()
        var session = MeetingSessionInfo(title: recorded["title"] as? String ?? MeetingStorage.title(fromFolderName: name),
                                         source: recorded["source"] as? String ?? "", target: recorded["target"] as? String ?? "",
                                         startedAt: startedAt)
        session.kind = (recorded["kind"] as? String).flatMap(MeetingKind.init(rawValue:))
        // Always ended: a folder with no end time reads as a recording that was cut short.
        session.endedAt = (recorded["endedAt"] as? Double).map(Date.init(timeIntervalSince1970:)) ?? startedAt
        session.stopReason = recorded["stopReason"] as? String
        session.language = recorded["language"] as? String
        try JSONEncoder.pretty.encode(session).write(to: directory.appendingPathComponent(MeetingStorage.sessionFile), options: .atomic)
        let participants = MeetingParticipants(all: recorded["participants"] as? [String] ?? [], me: recorded["me"] as? String)
        if !participants.all.isEmpty || participants.me != nil {
            try JSONEncoder.pretty.encode(participants).write(to: directory.appendingPathComponent(MeetingStorage.participantsFile), options: .atomic)
        }
        if let typed = recorded["typedNotes"] as? String { try MeetingTypedNotes.write(typed, to: directory) }
        if let marks = recorded["marks"] as? String {
            try Data(marks.utf8).write(to: directory.appendingPathComponent(MeetingStorage.marksFile), options: .atomic)
        }
        var metadata = MeetingMetadata()
        metadata.syncID = id
        metadata.interrupted = recorded["interrupted"] as? Bool ?? false
        metadata.sharedHash = recorded["sharedHash"] as? String
        metadata.audioDeletedAt = Date()
        try metadata.write(directory)
    }

    /// Writes one part into the folder's own files. The transcript goes before the notes.
    static func write(_ part: String, _ value: JSON, to directory: URL) throws {
        func save(_ object: Any, _ file: String) throws {
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
                .write(to: directory.appendingPathComponent(file), options: .atomic)
        }
        switch part {
        case "info":
            var metadata = MeetingMetadata.read(directory)
            metadata.title = value["title"] as? String
            metadata.starred = value["starred"] as? Bool ?? false
            try metadata.write(directory)
        case "transcript":
            let incoming = value["turns"] as? [JSON] ?? []
            // The device that recorded it keeps its word timings: its copy is replaced only when the words changed.
            let attributed = directory.appendingPathComponent(MeetingStorage.attributedFile)
            if hash(incoming) != hash(turns(directory)) || !FileManager.default.fileExists(atPath: attributed.path) {
                try save(incoming.map { turn in
                    var turn = turn
                    turn["words"] = [Any]()
                    return turn
                }, MeetingStorage.attributedFile)
            }
            try save(value["speakers"] as? JSON ?? [:], MeetingStorage.speakersFile)
            let corrections = value["corrections"] as? [Any] ?? []
            if corrections.isEmpty {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(MeetingCorrections.file))
            } else {
                try save(corrections, MeetingCorrections.file)
            }
        case "notes":
            guard var notes = value["notes"] as? JSON else {
                try MeetingNotesFile.delete(in: directory)
                try MeetingNotesHistory.delete(directory)
                return
            }
            var provenance = notes["written"] as? JSON ?? [:]
            provenance["transcriptHash"] = value["stale"] as? Bool == true ? "" : MeetingNotesFile.sourceHash(directory)
            notes["written"] = provenance
            // The notes they replace join the earlier versions, as when notes are written again here.
            try MeetingNotesHistory.keep(directory)
            try save(notes, MeetingNotesFile.notesFile)
            MeetingNotesHistory.prune(directory)
        default:
            break
        }
    }

    private static func json(_ directory: URL, _ file: String) -> Any? {
        (try? Data(contentsOf: directory.appendingPathComponent(file))).flatMap { try? JSONSerialization.jsonObject(with: $0) }
    }
}

extension MeetingStore {
    /// Finds what changed in the meetings since the ledger last looked, and gives each finished meeting its name in
    /// iCloud. Only a meeting with a processed transcript is looked at, so none goes up while it records or processes.
    func lookAtMeetings(_ ledger: inout MeetingSyncLedger) {
        var seen: Set<String> = []
        for meeting in list() where meeting.state == .ready {
            guard let id = syncID(of: meeting.directory, seen: &seen, ledger), ledger.meetings[id]?.deleted != true else { continue }
            var row = ledger.meetings[id] ?? MeetingSyncLedger.Meeting(folder: meeting.id)
            // Renamed in Finder: the ledger follows it.
            row.folder = meeting.id
            if row.gone {
                // Another device deleted it while it was busy here.
                ledger.meetings[id] = row
                _ = try? removeMeeting(id, &ledger)
                continue
            }
            // The parsed files are autoreleased: without a pool every meeting's stay in memory until the last one is read.
            autoreleasepool { look(at: meeting.directory, &row) }
            ledger.meetings[id] = row
        }
    }

    /// The meeting's name in iCloud, made the first time it's asked for. meeting.json's is kept, so a folder renamed in
    /// Finder stays the same meeting, unless the ledger's folder for it is another one that still holds it: then this
    /// is a copy, and gets its own. A meeting.json an older gob.lin left without one takes the ledger's for the folder.
    private func syncID(of directory: URL, seen: inout Set<String>, _ ledger: MeetingSyncLedger) -> String? {
        var metadata = MeetingMetadata.read(directory)
        let folder = directory.lastPathComponent
        let candidate: String?
        if let own = metadata.syncID?.uuidString {
            candidate = holdsElsewhere(own, ledger, than: directory) ? nil : own
        } else {
            candidate = ledger.meetings.first { $0.value.folder == folder && !$0.value.deleted }?.key
        }
        let id = candidate.flatMap { seen.contains($0) ? nil : $0 } ?? UUID().uuidString
        if metadata.syncID?.uuidString != id {
            metadata.syncID = UUID(uuidString: id)
            guard (try? metadata.write(directory)) != nil else { return nil }
        }
        seen.insert(id)
        return id
    }

    /// Reads the folder's parts when its files changed, and notes each part that differs with the time it was edited.
    private func look(at directory: URL, _ row: inout MeetingSyncLedger.Meeting) {
        guard MeetingSyncRecord.stamp(directory) != row.stamp else { return }
        let manager = FileManager.default
        // An older transcript gets its attribution written, and a relabel a run left half done is finished, so the
        // turns and the names read here are a pair.
        if manager.fileExists(atPath: directory.appendingPathComponent(MeetingStorage.relabelFile).path)
            || !manager.fileExists(atPath: directory.appendingPathComponent(MeetingStorage.attributedFile).path) {
            _ = try? MeetingPostProcessor.render(directory: directory)
        }
        var changed = false
        for (name, value) in MeetingSyncRecord.parts(in: directory) {
            let hash = MeetingSyncRecord.hash(value)
            guard row.parts[name]?.hash != hash else { continue }
            row.parts[name] = .init(hash: hash, at: MeetingSyncRecord.edited(name, in: directory, after: row.parts[name]?.at))
            changed = true
        }
        if changed { row.revision += 1 }
        row.stamp = MeetingSyncRecord.stamp(directory)
    }

    func outgoingMeeting(_ id: String, _ ledger: inout MeetingSyncLedger) throws -> SyncedOutgoingRecord? {
        guard var row = ledger.meetings[id], !row.deleted, !row.localOnly, !row.gone,
              let meeting = try? summary(row.folder), meeting.state == .ready else { return nil }
        look(at: meeting.directory, &row)
        ledger.meetings[id] = row
        return SyncedOutgoingRecord(type: MeetingSyncRecord.type,
                                    body: try MeetingSyncRecord.body(folder: row.folder, directory: meeting.directory, marks: row.parts),
                                    formatVersion: 1, serverFields: row.server, revision: row.revision)
    }

    /// A meeting's record from iCloud, fetched or returned when a save conflicted. A meeting not here yet becomes a
    /// folder; one that is takes each part edited later than its own, and what's left of its own goes up again.
    /// Returns whether anything here changed.
    func applyMeeting(_ record: SyncedRemoteRecord, _ ledger: inout MeetingSyncLedger) throws -> Bool {
        // Deleted here: the deletion wins, and goes out again.
        if ledger.meetings[record.name]?.deleted == true { return false }
        guard let id = UUID(uuidString: record.name), let remote = try? MeetingSyncRecord.read(record.body) else { return false }
        var row = ledger.meetings[record.name] ?? MeetingSyncLedger.Meeting(folder: remote.folder)
        guard !row.folder.isEmpty, !row.folder.hasPrefix("."), !row.folder.contains("/"), !row.folder.contains("\\") else { return false }
        let directory = root.appendingPathComponent(row.folder, isDirectory: true)
        var changed = false
        if FileManager.default.fileExists(atPath: directory.path) {
            var metadata = MeetingMetadata.read(directory)
            // Another meeting already has this folder's name here; two can't share it.
            if let held = metadata.syncID, held != id { return false }
            // Changing a meeting's files under a recording or a processing run would tear both.
            if recording.contains(row.folder) || processing.contains(row.folder) { throw MeetingStoreError.busy(row.folder) }
            if metadata.syncID == nil {
                metadata.syncID = id
                try metadata.write(directory)
            }
            // What changed here since the last look gets its time first, so the two sides are compared fairly.
            look(at: directory, &row)
        } else {
            try MeetingSyncRecord.create(directory, id: id, recorded: remote.recorded)
            // Whatever was known of a folder that's gone says nothing about the new one.
            (row.received, row.parts, row.stamp) = (true, [:], nil)
            changed = true
        }
        var ours = false
        for name in MeetingSyncRecord.parts {
            guard let theirs = remote.parts[name] else { continue }
            let hash = MeetingSyncRecord.hash(theirs.value)
            if let mine = row.parts[name], mine.hash != hash, (mine.at, mine.hash) > (theirs.at, hash) {
                // This device's edit is the later one: it stays, and goes up.
                ours = true
                continue
            }
            if row.parts[name]?.hash != hash {
                try MeetingSyncRecord.write(name, theirs.value, to: directory)
                changed = true
            }
            row.parts[name] = .init(hash: hash, at: theirs.at)
        }
        if changed, FileManager.default.fileExists(atPath: directory.appendingPathComponent(MeetingStorage.attributedFile).path) {
            // transcript.json, transcript.md and notes.md follow, as after any edit made here.
            try MeetingPostProcessor.render(directory: directory)
        }
        // As the folder reads now, so writing one part can't make another look edited at the next look.
        for (name, value) in MeetingSyncRecord.parts(in: directory) where row.parts[name] != nil {
            row.parts[name]!.hash = MeetingSyncRecord.hash(value)
        }
        row.stamp = MeetingSyncRecord.stamp(directory)
        row.server = record.serverFields
        row.revision += 1
        row.sent = ours ? nil : row.revision
        ledger.meetings[record.name] = row
        if changed { exportLedger?.noteMeetingChanged(row.folder, directory: directory) }
        return changed
    }

    /// A meeting deleted on another device goes here too, recording and all: the deletion wins over anything changed
    /// here. One that's busy waits for the next look. Returns whether it went.
    @discardableResult
    func removeMeeting(_ id: String, _ ledger: inout MeetingSyncLedger) throws -> Bool {
        guard let row = ledger.meetings[id] else { return false }
        let directory = root.appendingPathComponent(row.folder, isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path), MeetingMetadata.read(directory).syncID?.uuidString == id else {
            ledger.meetings[id] = nil
            return false
        }
        if recording.contains(row.folder) || processing.contains(row.folder) {
            ledger.meetings[id]!.gone = true
            return false
        }
        // Best effort: a People file that won't read mustn't keep a deleted meeting here.
        try? options.voices?.people.forget(meetingID: row.folder)
        try FileManager.default.removeItem(at: directory)
        ledger.meetings[id] = nil
        exportLedger?.noteMeetingDeleted(row.folder)
        return true
    }

    /// The person deleted the meeting in this folder, which meeting.json named `syncID`. If Sync Meetings knows it,
    /// the deletion is kept until iCloud has heard; a folder that goes missing any other way is never taken for one.
    /// A copy's deletion leaves its original's record alone. A meeting.json that lost its name is found by folder.
    func noteDeleted(folder: String, syncID: UUID?) {
        try? updateLedger { ledger in
            for id in records(deleting: folder, syncID: syncID, ledger) { ledger.meetings[id]!.deleted = true }
        }
    }

    /// Whether deleting the meeting in this folder would delete a record iCloud has: what its confirmation warns about.
    func deletingReachesICloud(folder: String) -> Bool {
        let ledger = ledger()
        let syncID = MeetingMetadata.read(root.appendingPathComponent(folder, isDirectory: true)).syncID
        return records(deleting: folder, syncID: syncID, ledger).contains { ledger.meetings[$0]!.server != nil && !ledger.meetings[$0]!.deleted }
    }

    /// The records deleting this folder's meeting marks: meeting.json's own unless the folder is a copy whose original
    /// still holds it, or by folder when meeting.json lost its name.
    private func records(deleting folder: String, syncID: UUID?, _ ledger: MeetingSyncLedger) -> [String] {
        if let id = syncID?.uuidString {
            guard ledger.meetings[id] != nil, !holdsElsewhere(id, ledger, than: root.appendingPathComponent(folder)) else { return [] }
            return [id]
        }
        return ledger.meetings.filter { $0.value.folder == folder }.map(\.key)
    }

    /// Whether the ledger's folder for `id` is another directory than `directory` that still holds it, the original
    /// of a copy. Told apart by the file system, so a rename that only changes case is still the same folder.
    private func holdsElsewhere(_ id: String, _ ledger: MeetingSyncLedger, than directory: URL) -> Bool {
        guard let folder = ledger.meetings[id]?.folder, folder != directory.lastPathComponent else { return false }
        let other = root.appendingPathComponent(folder, isDirectory: true)
        guard MeetingMetadata.read(other).syncID?.uuidString == id else { return false }
        func identity(_ url: URL) -> (any NSObjectProtocol)? { try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier }
        guard let a = identity(other), let b = identity(directory) else { return true }
        return !a.isEqual(b)
    }
}
