import Combine
import CryptoKit
import Foundation
import GoblinCore
import GoblinMeetings

/// The Hoard's ledger and the numbers behind it. History counts dictations (`HistoryStore.hoardTally`); meetings,
/// people and dictionary words are counted here. Treasures are never taken back, whatever is deleted later.
@MainActor
final class HoardModel: ObservableObject {
    @Published private(set) var ledger: HoardLedger
    /// The latest numbers, for progress toward what's next. Nil until the first count finishes.
    @Published private(set) var stats: HoardStats?
    /// History couldn't be read at the last count, so dictation progress may be behind.
    @Published private(set) var historyUnavailable = false
    /// History has given a tally since launch, so its shelves' progress is real rather than zero.
    @Published private(set) var dictationsKnown = false

    nonisolated static let ledgerKey = "hoard.ledger"
    /// The overlay switch: Settings › Overlay › Celebrate treasures.
    nonisolated static let celebrateKey = "overlay.milestones"
    /// The words-only milestones this replaced: their lifetime total and the last threshold reached.
    private static let legacyKeys = ["milestones.words", "milestones.celebrated"]

    private let defaults: UserDefaults
    private let history: HistoryModel
    private let meetings: MeetingsController
    private let recordings: RecordingsController
    private let dictionary: DictionaryModel
    private var counting: Task<[Treasure], Never>?
    /// The ledger as last written, so a dictation that changes nothing doesn't write it all again. Nil until the first
    /// save, which always writes: reading fills in what an older build's ledger lacks, such as a salt.
    private var saved: HoardLedger?
    /// The last tally History gave, so other shelves keep counting while it can't be read.
    private var lastTally: HoardTally?
    private var subscriptions: Set<AnyCancellable> = []
    /// The iCloud key-value store in a build signed for it; nil in any other, which never touches iCloud. Read once,
    /// before screenshots set `canSync` to show the switch.
    private let cloud: NSUbiquitousKeyValueStore?

    init(defaults: UserDefaults, history: HistoryModel, meetings: MeetingsController, dictionary: DictionaryModel, recordings: RecordingsController) {
        self.defaults = defaults
        self.history = history
        self.meetings = meetings
        self.dictionary = dictionary
        self.recordings = recordings
        cloud = dictionary.canSync ? .default : nil
        var ledger = defaults.data(forKey: Self.ledgerKey).flatMap { try? JSONDecoder().decode(HoardLedger.self, from: $0) } ?? HoardLedger()
        // Words the old milestones counted stay counted, even if History has since been cleared or trimmed.
        if !ledger.started { ledger.legacyWords = max(ledger.legacyWords, Self.legacyKeys.map(defaults.integer).max() ?? 0) }
        self.ledger = ledger
    }

    /// The first count, which files everything already in History, Meetings, People and the dictionary quietly, then
    /// a recount whenever any of them changes: a dictation saved, synced in or retried, a meeting finishing however
    /// it was processed, a person or dictionary word added. The first count is queued before anything can change, so
    /// what changes during it is counted next.
    func start() {
        guard counting == nil else { return }
        counting = Task { @MainActor in
            let quiet = !self.ledger.recordings.started
            for recording in await self.recordings.store.list() where !recording.isUnfinished {
                await self.countRecording(recording.id)
            }
            if quiet {
                let stats = HoardStats(recordings: self.ledger.recordings)
                let started = self.ledger.started
                self.ledger.record(Hoard.earned(stats), quietly: true)
                self.ledger.started = started
            }
            self.ledger.recordings.started = true
            return await self.count(includeMeetings: true)
        }
        history.$revision.dropFirst().sink { [weak self] _ in self?.recount() }.store(in: &subscriptions)
        // Every count published is a peak, even one undone a moment later by a merge from another device.
        dictionary.$entries.map(\.count).removeDuplicates().dropFirst().sink { [weak self] count in
            guard let self, self.ledger.started else { return }
            if count > self.ledger.dictionaryWords { self.ledger.dictionaryWords = count; self.save() }
            self.recount()
        }.store(in: &subscriptions)
        meetings.$people.map { $0.filter { !$0.isMe && !$0.isOnlyFromRecordings }.count }.removeDuplicates().dropFirst().sink { [weak self] count in
            guard let self, self.ledger.started else { return }
            if count > self.ledger.people { self.ledger.people = count; self.save() }
            self.recount()
        }.store(in: &subscriptions)
        meetings.$meetings.map { Set($0.filter { $0.state == .ready }.map(\.id)) }.removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.recount(meetings: true) }.store(in: &subscriptions)
        // Another device wrote the Hoard's copy, or History sync began syncing. Both hop to the main queue first:
        // iCloud posts from its own thread, and a change is published before it's set. Word that iCloud's storage is
        // full, or that its account changed, brings nothing from another device. The account is History sync's to
        // judge: it turns itself off when the account isn't the same person's.
        if let cloud, let sync = history.sync {
            NotificationCenter.default.publisher(for: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: cloud)
                .receive(on: DispatchQueue.main)
                .filter {
                    let reason = $0.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int
                    return reason != NSUbiquitousKeyValueStoreQuotaViolationChange && reason != NSUbiquitousKeyValueStoreAccountChange
                }
                .map { _ in }.merge(with: sync.$isSyncing.removeDuplicates().filter { $0 }.receive(on: DispatchQueue.main).map { _ in })
                .sink { [weak self] in self?.syncWithICloud() }.store(in: &subscriptions)
        }
    }

    var unseenCount: Int { ledger.unseen.count }

    /// Counts what's new and files every treasure it reaches; returns the ones just found. Counts run one at a time.
    /// `meetings` lists the meeting folders too, which a dictation doesn't need.
    @discardableResult
    func refresh(meetings includeMeetings: Bool = false) async -> [Treasure] {
        let previous = counting
        let task = Task { @MainActor in
            _ = await previous?.value
            return await self.count(includeMeetings: includeMeetings)
        }
        counting = task
        return await task.value
    }

    private func recount(meetings includeMeetings: Bool = false) {
        Task { await refresh(meetings: includeMeetings) }
    }

    /// Something only the app sees happen, such as dictating while a meeting records.
    func notice(_ secret: HoardSecret) {
        guard !ledger.noticed.contains(secret) else { return }
        ledger.noticed.insert(secret)
        save()
        recount()
    }

    /// Only this recording changed; serialize with the initial migration and other counts.
    func recordingChanged(_ id: UUID) {
        let previous = counting
        counting = Task { @MainActor in
            _ = await previous?.value
            let before = self.ledger.recordings
            await self.countRecording(id)
            guard before != self.ledger.recordings else { return [] }
            var stats = self.stats ?? HoardStats()
            stats.recordings = self.ledger.recordings
            let found = self.ledger.record(Hoard.earned(stats))
            self.stats = stats
            self.save()
            self.syncWithICloud()
            return found
        }
    }

    private func countRecording(_ id: UUID) async {
        let store = recordings.store
        guard let recording = try? await store.recording(id), !recording.isUnfinished,
              recording.download.status == .done else { return }
        func opaque(_ identity: String) -> String {
            SHA256.hash(data: Data((ledger.recordings.salt + identity).utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let identity: String
        var legacyKey: String?
        if let link = recording.source.link {
            identity = "link:" + link.identity
        } else if let file = recording.source.file {
            // shortcut: sampled digests can collide, use full content digests if imports ever require exact identity.
            let legacy = "file:\(file.bytes):\(file.modified.timeIntervalSince1970):\(file.path)"
            legacyKey = opaque(legacy)
            identity = file.sampleDigest.map { "file:\(file.bytes):" + $0.base64EncodedString() } ?? legacy
        } else { return }
        let key = legacyKey.flatMap { ledger.recordings.counted.contains($0) ? $0 : nil } ?? opaque(identity)
        let stamp = await store.hoardEvidenceStamp(id) + ":" + recording.transcript.status.rawValue
        if ledger.recordings.checked[key] == stamp {
            ledger.recordings.add(key: key, usable: ledger.recordings.counted.contains(key), link: recording.source.link != nil,
                                  format: recording.categories?.format?.rawValue, silentText: false, keptPicture: false)
            return
        }
        let speech = if !ledger.recordings.counted.contains(key), recording.transcript.status == .done {
            await store.hoardHasWords(id)
        } else { false }
        let pictures = await store.moments(id)
        let usable = ledger.recordings.counted.contains(key) || speech || !pictures.isEmpty
        ledger.recordings.checked[key] = stamp
        ledger.recordings.add(key: key, usable: usable, link: recording.source.link != nil,
                              format: recording.categories?.format?.rawValue,
                              silentText: recording.media?.hasVideo == true && recording.transcript.status == .skipped && pictures.contains { !($0.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty },
                              keptPicture: pictures.contains { $0.reason == .marked })
    }

    /// Whether the overlay celebrates new treasures.
    var celebrates: Bool { defaults.object(forKey: Self.celebrateKey) as? Bool ?? true }

    /// The one treasure to celebrate in the overlay now, if celebrations are on and none has shown today.
    func celebration(now: Date = Date()) -> Treasure? {
        guard celebrates else { return nil }
        guard let treasure = ledger.celebration(now: now) else { return nil }
        save()
        return treasure
    }

    /// The Hoard showed these as new: they aren't any more.
    func markSeen(_ ids: Set<String>) {
        guard !ledger.unseen.isDisjoint(with: ids) else { return }
        ledger.unseen.subtract(ids)
        save()
    }

    private func count(includeMeetings: Bool) async -> [Treasure] {
        // History failing doesn't stop meetings, people and dictionary words from counting; its first readable count
        // still files what was already there quietly.
        var tally = lastTally ?? HoardTally(), first = false
        if let counted = try? await history.store?.hoardTally() {
            (tally, first) = counted
            lastTally = tally
            historyUnavailable = false
            dictationsKnown = true
            // Words the old milestones counted beyond what History still held become a fixed head start.
            if ledger.legacyOffset == nil { ledger.legacyOffset = max(0, ledger.legacyWords - tally.words) }
        } else {
            historyUnavailable = true
        }
        if includeMeetings { await countMeetings() }
        // Read from People's own file rather than the published list, so the first count sees everyone already named.
        ledger.people = max(ledger.people, meetings.library.people.namedCount())
        ledger.dictionaryWords = max(ledger.dictionaryWords, dictionary.entries.count)
        tally.words = ledger.legacyOffset.map { tally.words + $0 } ?? max(tally.words, ledger.legacyWords)
        let now = Date()
        let stats = HoardStats(dictations: tally, meetings: ledger.meetings, people: ledger.people,
                               dictionaryWords: ledger.dictionaryWords, recordings: ledger.recordings, noticed: ledger.noticed)
        let found = ledger.record(Hoard.earned(stats, now: now), now: now, quietly: first)
        self.stats = stats
        save()
        syncWithICloud()
        for key in Self.legacyKeys { defaults.removeObject(forKey: key) }
        return found
    }

    /// Adds each finished meeting the Hoard hasn't counted. Only those load their marks.
    private func countMeetings() async {
        let store = meetings.library.store
        for summary in await store.list() where summary.state == .ready && !ledger.meetings.counted.contains(summary.id) {
            let marks = (try? await store.detail(summary.id).marks.count) ?? 0
            ledger.meetings.add(id: summary.id, seconds: summary.duration, voices: Set(summary.speakers).count, marks: marks)
        }
    }

    /// Shares the Hoard with the person's other devices while History syncs: Sync History is on and iCloud has said
    /// the same person is signed in. What other devices found is filed here, not new and not celebrated, and the copy
    /// is written back only when this Mac adds to it (`HoardLedger.syncRound`).
    // ponytail: the meters show this Mac's own numbers, never a larger one from another device, so a second Mac with
    // fewer meetings shows less progress than the first. Read the copy's `numbers` into `stats` if that matters.
    // ponytail: the numbers move with every dictation, so each one writes the copy (about 10 KB); iCloud spaces out
    // frequent writes itself. A count in the moment before History sync notices a new iCloud account can still write
    // this Mac's finds there.
    private func syncWithICloud() {
        guard let cloud, history.sync?.isSyncing == true else { return }
        var synced = ledger
        let push = synced.syncRound(remote: cloud.data(forKey: SyncedHoard.cloudKey), stats: stats)
        if synced != ledger { ledger = synced; save() }
        if let push { cloud.set(push, forKey: SyncedHoard.cloudKey) }
    }

    private func save() {
        guard ledger != saved, let data = try? JSONEncoder().encode(ledger) else { return }
        defaults.set(data, forKey: Self.ledgerKey)
        saved = ledger
    }
}
