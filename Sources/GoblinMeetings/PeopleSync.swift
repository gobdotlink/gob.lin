import Foundation
import GoblinCore

/// A person as iCloud holds them: one record each, named by their ID. People keeps no edit times or deletion marks of
/// its own, so the record carries the two the merge needs.
struct SyncedPerson: Codable, Equatable {
    var person: Person
    /// When the name last changed, on any device; 0 when nobody has changed it since it was first seen.
    var nameAt: Double
    /// Samples removed from this person, by ID, and when. A sample is made once and never comes back under the same
    /// ID, so a mark is enough to keep another device's copy from restoring it.
    var removed: [String: Double]
}

/// People's declined voices as iCloud holds them, in the one `People` record: a voice is declined while it was added
/// later than it was removed.
struct SyncedDeclined: Codable, Equatable {
    var added: [String: Double]
    var removed: [String: Double]
}

/// How People merges between devices. Everything here gives the same answer whichever device runs it and in whichever
/// order the copies meet, so the devices end up alike.
enum PeopleSync {
    static let personType = "Person"
    static let declinedType = "People"
    static let declinedName = "declined"

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }

    static func hash<T: Encodable>(_ value: T) -> String { MeetingNotesFile.hash((try? encode(value)) ?? Data()) }

    /// A person as they go to iCloud, with their samples in one order everywhere: newest first.
    static func synced(_ person: Person, nameAt: Double, removed: [String: Double]) -> SyncedPerson {
        var person = person
        person.samples.sort { $0.heardAt != $1.heardAt ? $0.heardAt > $1.heardAt : $0.id.uuidString < $1.id.uuidString }
        return SyncedPerson(person: person, nameAt: nameAt, removed: removed)
    }

    /// What of People goes to iCloud: what meetings taught. Voices from recordings, and people known only from them, stay
    /// here with the recordings, and so does a You no meeting taught. `known` are the people iCloud was told of: you stay
    /// there when recordings are all that's left of your voice, as when nothing is.
    static func shared(_ document: PeopleStore.Document, known: [String: MeetingSyncLedger.PersonRow]) -> PeopleStore.Document {
        var shared = document
        shared.people = document.people.compactMap { person in
            guard !person.isOnlyFromRecordings
                || ((person.isMe || person.samples.isEmpty) && known[person.id.uuidString] != nil) else { return nil }
            var person = person
            person.samples = person.meetingSamples
            return person
        }
        shared.declined?.removeAll(where: VoiceSample.isFromRecording)
        return shared
    }

    /// `shared` as People keeps it, with what `document`'s recordings taught put back under whoever each person is now, or
    /// on their own when nobody shared is them. `known` is what `shared(_:known:)` was asked with: a You without samples it
    /// left out for that stays too.
    static func joined(_ shared: PeopleStore.Document, keepingRecordingsOf document: PeopleStore.Document,
                       known: [String: MeetingSyncLedger.PersonRow]) -> PeopleStore.Document {
        var joined = shared
        for person in document.people
        where !person.recordingIDs.isEmpty || (person.samples.isEmpty && known[person.id.uuidString] == nil) {
            let samples = person.samples.filter { $0.recordingID != nil }
            // Merged into someone on another device, they're whoever holds what meetings taught of their voice.
            let taught = Set(person.meetingSamples.map(\.id))
            if let index = joined.people.firstIndex(where: { $0.id == person.id })
                ?? joined.people.firstIndex(where: { $0.samples.contains { taught.contains($0.id) } })
                ?? joined.people.firstIndex(where: { ($0.isMe && person.isMe) || PeopleStore.sameName($0.name, person.name) }) {
                joined.people[index].samples += samples
            } else {
                var person = person
                person.samples = samples
                joined.people.append(person)
            }
        }
        let declined = (shared.declined ?? []) + (document.declined ?? []).filter(VoiceSample.isFromRecording)
        joined.declined = declined.isEmpty ? nil : declined
        return joined
    }

    /// Two copies of one person, or two people who turned out to be one, joined under `mine`'s ID. Samples are united
    /// by ID, less every removed one; the name is the one changed last; "me" on either side is "me".
    static func merge(_ mine: SyncedPerson, _ theirs: SyncedPerson) -> SyncedPerson {
        var merged = mine
        merged.removed = mine.removed.merging(theirs.removed) { max($0, $1) }
        var samples: [UUID: VoiceSample] = [:]
        // Where both hold a sample, iCloud's copy of it stands.
        for sample in mine.person.samples + theirs.person.samples { samples[sample.id] = sample }
        merged.person.samples = samples.values.filter { merged.removed[$0.id.uuidString] == nil }
        if later(theirs, than: mine) { (merged.person.name, merged.nameAt) = (theirs.person.name, theirs.nameAt) }
        merged.person.isMe = mine.person.isMe || theirs.person.isMe
        merged.person.createdAt = min(mine.person.createdAt, theirs.person.createdAt)
        return synced(merged.person, nameAt: merged.nameAt, removed: merged.removed)
    }

    /// Whether `a`'s name is the one to keep: the stand-in for a nameless "me" never is, then the later change, and
    /// for two changed at once the same one on every device.
    private static func later(_ a: SyncedPerson, than b: SyncedPerson) -> Bool {
        let placeholders = (a.person.name == PeopleStore.defaultMeName, b.person.name == PeopleStore.defaultMeName)
        if placeholders.0 != placeholders.1 { return placeholders.1 }
        return (a.nameAt, a.person.name) > (b.nameAt, b.person.name)
    }

    /// Lets the oldest samples go beyond `PeopleStore.samplesPerPerson`, as learning does. Returns their declined keys.
    static func cap(_ person: inout SyncedPerson) -> [String] {
        let sorted = synced(person.person, nameAt: 0, removed: [:]).person.samples
        person.person.samples = Array(sorted.prefix(PeopleStore.samplesPerPerson))
        return sorted.dropFirst(PeopleStore.samplesPerPerson).map { PeopleStore.key($0.meetingID, $0.label) }
    }

    /// Two entries that are one human become one: everyone who is "me", and people of the same name, which is how
    /// learning tells people apart. The one with the smaller ID stays, so every device keeps the same one.
    static func settle(_ people: [SyncedPerson]) -> [SyncedPerson] {
        var people = people.sorted { $0.person.id.uuidString < $1.person.id.uuidString }
        var index = 0
        while index < people.count {
            // A merge can change the name or make them "me", which may match someone passed over: look again.
            if let other = people.indices.dropFirst(index + 1).first(where: { same(people[index], people[$0]) }) {
                people[index] = merge(people[index], people[other])
                people.remove(at: other)
            } else {
                index += 1
            }
        }
        return people
    }

    static func same(_ a: SyncedPerson, _ b: SyncedPerson) -> Bool {
        (a.person.isMe && b.person.isMe) || PeopleStore.sameName(a.person.name, b.person.name)
    }
}

extension MeetingStore {
    /// Finds what changed in People since the ledger last looked. With Remember voices off, or People forgotten,
    /// what the ledger knew of it is dropped rather than read as everyone having been removed, and everything is
    /// fetched again when voices are remembered again.
    func lookAtPeople(_ ledger: inout MeetingSyncLedger) throws {
        guard let people = peopleToSync(&ledger) else { return }
        // People is read again only when its file changed. Asked of the file each time: a URL remembers what it was told.
        let values = try? FileManager.default.attributesOfItem(atPath: people.url.path)
        let stamp = "\(values?[.size] as? Int ?? -1)@\((values?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        guard stamp != ledger.peopleStamp else { return }
        // A file that won't read throws here, so it's never taken for an empty People.
        let edited = (values?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? Date().timeIntervalSince1970
        try people.updateDocument { document in note(PeopleSync.shared(document, known: ledger.people), edited: edited, &ledger) }
        ledger.peopleStamp = stamp
    }

    /// People, while Remember voices is on. When it's off, or People was forgotten and its file is gone, the ledger
    /// lets go of what it knew, so nobody is read as removed.
    private func peopleToSync(_ ledger: inout MeetingSyncLedger) -> PeopleStore? {
        let people = syncsPeople
        if people.map({ !FileManager.default.fileExists(atPath: $0.url.path) && !ledger.people.isEmpty }) ?? true {
            ledger.people = [:]
            ledger.declined = .init()
            ledger.peopleJoined = false
            ledger.peopleStamp = nil
        }
        return people
    }

    /// When People was last changed here: its file's date. Sync may notice a change long after it was made.
    private static func edited(_ people: PeopleStore) -> Double {
        ((try? FileManager.default.attributesOfItem(atPath: people.url.path))?[.modificationDate] as? Date)?.timeIntervalSince1970
            ?? Date().timeIntervalSince1970
    }

    /// Notes each sample that went, each name that changed and each person who went, dated `edited`, and bumps the
    /// revision of whatever now differs from what iCloud has. As with meetings, a change dated no later than the one
    /// before it is dated now.
    private func note(_ document: PeopleStore.Document, edited: Double, _ ledger: inout MeetingSyncLedger) {
        let now = Date().timeIntervalSince1970
        func at(after previous: Double) -> Double { edited > previous ? edited : now }
        var present: Set<String> = []
        for person in document.people {
            let id = person.id.uuidString
            present.insert(id)
            var row = ledger.people[id] ?? .init(name: person.name, nameAt: 0)
            row.deleted = false
            let samples = person.samples.map(\.id.uuidString)
            for gone in row.samples where !samples.contains(gone) { row.removed[gone] = edited }
            row.samples = samples
            if row.name != person.name { (row.name, row.nameAt) = (person.name, at(after: row.nameAt)) }
            let hash = PeopleSync.hash(PeopleSync.synced(person, nameAt: row.nameAt, removed: row.removed))
            if hash != row.hash { (row.hash, row.revision) = (hash, row.revision + 1) }
            ledger.people[id] = row
        }
        // Removed here, by hand or by a merge. A record iCloud never had counts as deleted when it's asked to.
        for id in ledger.people.keys where !present.contains(id) { ledger.people[id]!.deleted = true }
        let declined = Set(document.declined ?? []), known = ledger.declined.keys
        for key in declined.subtracting(known) { ledger.declined.added[key] = at(after: ledger.declined.removed[key] ?? 0) }
        for key in known.subtracting(declined) { ledger.declined.removed[key] = at(after: ledger.declined.added[key] ?? 0) }
        noteDeclined(&ledger.declined)
    }

    private func noteDeclined(_ declined: inout MeetingSyncLedger.Declined) {
        let hash = PeopleSync.hash(SyncedDeclined(added: declined.added, removed: declined.removed))
        if hash != declined.hash { (declined.hash, declined.revision) = (hash, declined.revision + 1) }
    }

    func outgoingPerson(_ name: String, _ ledger: MeetingSyncLedger) throws -> SyncedOutgoingRecord? {
        guard let people = syncsPeople else { return nil }
        if name == PeopleSync.declinedName {
            let declined = ledger.declined
            return SyncedOutgoingRecord(type: PeopleSync.declinedType,
                                        body: try PeopleSync.encode(SyncedDeclined(added: declined.added, removed: declined.removed)),
                                        formatVersion: 1, serverFields: declined.server, revision: declined.revision)
        }
        guard let row = ledger.people[name], !row.deleted, var person = people.people().first(where: { $0.id.uuidString == name }) else { return nil }
        person.samples = person.meetingSamples
        return SyncedOutgoingRecord(type: PeopleSync.personType,
                                    body: try PeopleSync.encode(PeopleSync.synced(person, nameAt: row.nameAt, removed: row.removed)),
                                    formatVersion: 1, serverFields: row.server, revision: row.revision)
    }

    /// People's records from iCloud, and people deleted there. Each person is joined with the copy here, then people
    /// who are one human are made one, the sample cap is applied again, and whatever now differs from iCloud's copy is
    /// left to send. Returns whether People changed.
    func applyPeople(saves: [SyncedRemoteRecord], deletions: [String], _ ledger: inout MeetingSyncLedger) throws -> Bool {
        // With Remember voices off no voiceprint is kept here; turning it on fetches everything again.
        guard let people = peopleToSync(&ledger) else { peopleSkipped = true; return false }
        ledger.peopleStamp = nil
        let edited = Self.edited(people)
        return try people.updateDocument { whole in
            let known = ledger.people
            var document = PeopleSync.shared(whole, known: known)
            defer { whole = PeopleSync.joined(document, keepingRecordingsOf: whole, known: known) }
            let before = document
            // What changed here since the last look gets its marks first, so nothing removed here comes back.
            note(document, edited: edited, &ledger)
            var all: [String: SyncedPerson] = [:]
            for person in document.people {
                guard let row = ledger.people[person.id.uuidString] else { continue }
                all[person.id.uuidString] = PeopleSync.synced(person, nameAt: row.nameAt, removed: row.removed)
            }
            for name in deletions {
                all[name] = nil
                ledger.people[name] = nil
            }
            var theirs: [String: (hash: String, server: Data)] = [:]
            for record in saves where record.type == PeopleSync.personType {
                // Removed here: the removal wins, and goes out again.
                if ledger.people[record.name]?.deleted == true { continue }
                guard let remote = try? JSONDecoder.meeting.decode(SyncedPerson.self, from: record.body),
                      remote.person.id.uuidString == record.name else { continue }
                theirs[record.name] = (PeopleSync.hash(remote), record.serverFields)
                all[record.name] = all[record.name].map { PeopleSync.merge($0, remote) } ?? remote
            }

            var evicted: [String] = [], kept: Set<String> = []
            document.people = PeopleSync.settle(Array(all.values)).map { settled in
                var settled = settled
                evicted += PeopleSync.cap(&settled)
                let id = settled.person.id.uuidString
                kept.insert(id)
                var row = ledger.people[id] ?? .init(name: settled.person.name, nameAt: settled.nameAt)
                (row.deleted, row.name, row.nameAt, row.removed) = (false, settled.person.name, settled.nameAt, settled.removed)
                row.samples = settled.person.samples.map(\.id.uuidString)
                let hash = PeopleSync.hash(settled)
                if hash != row.hash { (row.hash, row.revision) = (hash, row.revision + 1) }
                if let remote = theirs[id] { (row.server, row.sent) = (remote.server, remote.hash == hash ? row.revision : nil) }
                ledger.people[id] = row
                return settled.person
            }
            // Someone who was merged into another goes from iCloud too.
            for id in all.keys where !kept.contains(id) {
                var row = ledger.people[id] ?? .init(name: "", nameAt: 0)
                if let remote = theirs[id] { row.server = remote.server }
                row.deleted = true
                ledger.people[id] = row
            }

            var declined = ledger.declined
            let now = Date().timeIntervalSince1970
            // A sample let go for space is declined, as when learning lets one go.
            for key in evicted where !declined.keys.contains(key) { declined.added[key] = now }
            var remoteHash: String?
            for record in saves where record.type == PeopleSync.declinedType {
                guard let remote = try? JSONDecoder().decode(SyncedDeclined.self, from: record.body) else { continue }
                declined.added.merge(remote.added) { max($0, $1) }
                declined.removed.merge(remote.removed) { max($0, $1) }
                declined.server = record.serverFields
                remoteHash = PeopleSync.hash(remote)
            }
            noteDeclined(&declined)
            if let remoteHash { declined.sent = remoteHash == declined.hash ? declined.revision : nil }
            ledger.declined = declined
            let keys = declined.keys, current = document.declined ?? []
            let next = current.filter(keys.contains) + keys.subtracting(current).sorted()
            document.declined = next.isEmpty ? nil : next
            return Set(document.people) != Set(before.people) || Set(next) != Set(before.declined ?? [])
        }
    }
}
