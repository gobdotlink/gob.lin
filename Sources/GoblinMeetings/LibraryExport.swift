import CryptoKit
import Darwin
import Foundation
import GoblinCore

/// Which library collection an exported item belongs to.
public enum LibraryExportKind: String, Codable, Sendable, Equatable, Hashable {
    case meeting
    case recording
}

/// Which library sources are currently permitted for export.
public struct LibraryExportAccess: Codable, Sendable, Equatable {
    public var meetings: Bool
    public var recordings: Bool

    public init(meetings: Bool, recordings: Bool) {
        self.meetings = meetings
        self.recordings = recordings
    }

    /// Reads whether Sync Meetings is currently enabled in `Meetings/.sync.json`, without creating or modifying it.
    public static func meetingsSyncEnabled(in meetingsRoot: URL) -> Bool {
        let url = meetingsRoot.appendingPathComponent(MeetingSyncLedger.file)
        guard let data = try? Data(contentsOf: url) else { return false }
        struct SwitchOnly: Decodable { var enabled: Bool? }
        return (try? JSONDecoder().decode(SwitchOnly.self, from: data))?.enabled == true
    }

    func allows(_ kind: LibraryExportKind) -> Bool {
        switch kind {
        case .meeting: meetings
        case .recording: recordings
        }
    }
}

/// Atomic marker written to `export.rev` after durable ledger commits.
public struct LibraryExportMarker: Codable, Sendable, Equatable {
    public var epoch: String
    public var seq: Int64

    public init(epoch: String, seq: Int64) {
        self.epoch = epoch
        self.seq = seq
    }
}

/// Opaque cursor formatted as `EPOCH:SEQ` with a nonnegative JS-safe integer sequence.
public struct LibraryExportCursor: Sendable, Equatable {
    public static let maxSafeSequence: Int64 = 9_007_199_254_740_991

    public var epoch: String
    public var seq: Int64

    public init(epoch: String, seq: Int64) {
        self.epoch = epoch
        self.seq = seq
    }

    public init?(parsing text: String) {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let epoch = String(parts[0]), seqText = String(parts[1])
        guard !epoch.isEmpty, epoch.utf8.count <= 128,
              epoch.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }),
              !seqText.isEmpty, seqText.allSatisfy({ $0.isASCII && $0.isNumber }),
              let seq = Int64(seqText), (0...Self.maxSafeSequence).contains(seq) else { return nil }
        self.epoch = epoch
        self.seq = seq
    }

    public var stringValue: String { "\(epoch):\(seq)" }
}

public struct LibraryExportPassage: Codable, Sendable, Equatable {
    public var text: String
    public var seconds: Int?
    public var speaker: String?
    public var imagePath: String?

    public init(text: String, seconds: Int? = nil, speaker: String? = nil, imagePath: String? = nil) {
        self.text = text
        self.seconds = seconds
        self.speaker = speaker
        self.imagePath = imagePath
    }
}

public struct LibraryExportActivity: Codable, Sendable, Equatable {
    public var seconds: Int?
    public var from: String?

    public init(seconds: Int? = nil, from: String? = nil) {
        self.seconds = seconds
        self.from = from
    }
}

/// One exported JSONL upsert record.
public struct LibraryExportUpsert: Codable, Sendable, Equatable {
    public var v: Int = 1
    public var op: String = "upsert"
    public var id: String
    public var kind: LibraryExportKind
    public var revision: String
    public var at: String
    public var title: String
    public var url: String?
    public var author: String?
    public var passages: [LibraryExportPassage]
    public var topics: [String]?
    public var activity: LibraryExportActivity?
}

/// One exported JSONL delete record.
public struct LibraryExportDelete: Codable, Sendable, Equatable {
    public var v: Int = 1
    public var op: String = "delete"
    public var id: String
    public var kind: LibraryExportKind
    public var revision: String
}

/// Final JSONL checkpoint line when the cursor is valid.
public struct LibraryExportCheckpoint: Codable, Sendable, Equatable {
    public var v: Int = 1
    public var op: String = "checkpoint"
    public var nextCursor: String
    public var more: Bool
    public var sources: LibraryExportAccess
}

/// Sole JSONL line emitted when a cursor's epoch is foreign or its sequence is ahead of or expired from the ledger.
public struct LibraryExportResyncRequired: Codable, Sendable, Equatable {
    public var v: Int = 1
    public var op: String = "resync_required"

    public init() {}
}

public enum LibraryExportRecord: Sendable, Equatable {
    case upsert(LibraryExportUpsert)
    case delete(LibraryExportDelete)

    public var id: String {
        switch self {
        case .upsert(let item): item.id
        case .delete(let item): item.id
        }
    }

    public var kind: LibraryExportKind {
        switch self {
        case .upsert(let item): item.kind
        case .delete(let item): item.kind
        }
    }

    public var revision: String {
        switch self {
        case .upsert(let item): item.revision
        case .delete(let item): item.revision
        }
    }
}

public struct LibraryExportPage: Sendable, Equatable {
    public var resyncRequired: Bool
    public var records: [LibraryExportRecord]
    public var checkpoint: LibraryExportCheckpoint?

    /// Encodes the page as single-line JSONL records ready for stdout.
    public func jsonLines() throws -> [String] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        func encodeLine(_ value: some Encodable) throws -> String {
            String(decoding: try encoder.encode(value), as: UTF8.self)
        }
        if resyncRequired { return [try encodeLine(LibraryExportResyncRequired())] }
        var lines: [String] = []
        lines.reserveCapacity(records.count + 1)
        for record in records {
            switch record {
            case .upsert(let item): lines.append(try encodeLine(item))
            case .delete(let item): lines.append(try encodeLine(item))
            }
        }
        if let checkpoint { lines.append(try encodeLine(checkpoint)) }
        return lines
    }
}

/// Durable, crash-recoverable incremental export ledger and atomic `export.rev` marker for Gob.lin's file-based
/// Meetings and Recordings stores.
///
/// Writers (in-app stores) update single items incrementally in O(1); startup and `GoblinApp export` reconcile using
/// POSIX stat stamps so unchanged items are never re-decoded while crashes or offline edits are recovered cleanly.
public final class LibraryExportLedger: Sendable {
    public static let markerFile = "export.rev"
    public static let ledgerFile = "export-ledger.json"
    public static let lockFile = ".export-ledger.lock"
    public static let defaultLimit = 100
    public static let maximumLimit = 1_000

    public static var defaultDataDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("gob.lin", isDirectory: true).standardizedFileURL
    }

    public let dataDirectory: URL
    public let meetingsRoot: URL
    public let recordingsRoot: URL
    public var ledgerURL: URL { dataDirectory.appendingPathComponent(Self.ledgerFile) }
    public var lockURL: URL { dataDirectory.appendingPathComponent(Self.lockFile) }
    public var markerURL: URL { dataDirectory.appendingPathComponent(Self.markerFile) }

    private let lock = NSLock()
    private let accessProvider: @Sendable () -> LibraryExportAccess

    public init(dataDirectory: URL = LibraryExportLedger.defaultDataDirectory, meetingsRoot: URL? = nil,
                recordingsRoot: URL? = nil, access: (@Sendable () -> LibraryExportAccess)? = nil) {
        let root = dataDirectory.standardizedFileURL
        self.dataDirectory = root
        let meetings = (meetingsRoot ?? root.appendingPathComponent("Meetings", isDirectory: true)).standardizedFileURL
        let recordings = (recordingsRoot ?? root.appendingPathComponent("Recordings", isDirectory: true)).standardizedFileURL
        self.meetingsRoot = meetings
        self.recordingsRoot = recordings
        self.accessProvider = access ?? { LibraryExportAccess(meetings: true, recordings: true) }
    }

    // MARK: Ledger Schema

    private struct Document: Codable, Equatable {
        var version = 1
        var epoch: String
        var seq: Int64 = 0
        var lastMeetingsAllowed = false
        var lastRecordingsAllowed = false
        /// Keyed by `"meeting:<id>"` or `"recording:<id>"`.
        var items: [String: Entry] = [:]

        static func fresh() -> Document { Document(epoch: UUID().uuidString.lowercased()) }
    }

    private struct Entry: Codable, Equatable {
        enum State: String, Codable, Equatable {
            case upsert
            case delete
            /// Folder exists on disk but is not yet exportable (recording/processing/failed/empty).
            case unready
        }

        var kind: LibraryExportKind
        var id: String
        var state: State
        var seq: Int64
        var revision: String?
        var stamp: String?
    }

    private static func itemKey(_ kind: LibraryExportKind, _ id: String) -> String { "\(kind.rawValue):\(id)" }

    // MARK: Single-Item Incremental Hooks (O(1))

    /// Records a meeting commit or edit if meetings export is currently permitted.
    public func noteMeetingChanged(_ id: String, directory: URL? = nil) {
        guard accessProvider().meetings else { return }
        _ = try? withLockedLedger { doc, dirty in
            let access = accessProvider()
            guard access.meetings else { return }
            applyAccessTransitions(&doc, access: access, dirty: &dirty)
            let folder = directory ?? meetingsRoot.appendingPathComponent(id, isDirectory: true)
            let key = Self.itemKey(.meeting, id)
            guard FileManager.default.fileExists(atPath: folder.path), MeetingStore.isMeetingFolder(folder) else {
                markDeleted(&doc, kind: .meeting, id: id, dirty: &dirty)
                return
            }
            let stamp = Self.meetingStamp(in: folder)
            let canonical = Self.extractMeeting(id: id, directory: folder)
            applyInspection(&doc, key: key, kind: .meeting, id: id, stamp: stamp, canonical: canonical, dirty: &dirty)
        }
    }

    /// Records a meeting deletion if meetings export is currently permitted.
    public func noteMeetingDeleted(_ id: String) {
        guard accessProvider().meetings else { return }
        _ = try? withLockedLedger { doc, dirty in
            let access = accessProvider()
            guard access.meetings else { return }
            applyAccessTransitions(&doc, access: access, dirty: &dirty)
            markDeleted(&doc, kind: .meeting, id: id, dirty: &dirty)
        }
    }

    /// Records a recording commit or edit if recordings export is currently permitted.
    public func noteRecordingChanged(_ id: UUID) {
        guard accessProvider().recordings else { return }
        _ = try? withLockedLedger { doc, dirty in
            let access = accessProvider()
            guard access.recordings else { return }
            applyAccessTransitions(&doc, access: access, dirty: &dirty)
            let idString = id.uuidString
            let folder = recordingsRoot.appendingPathComponent(idString, isDirectory: true)
            let key = Self.itemKey(.recording, idString)
            guard FileManager.default.fileExists(atPath: folder.appendingPathComponent(RecordingStore.recordFile).path) else {
                markDeleted(&doc, kind: .recording, id: idString, dirty: &dirty)
                return
            }
            let stamp = Self.recordingStamp(in: folder)
            let canonical = Self.extractRecording(id: id, recordingsRoot: recordingsRoot)
            applyInspection(&doc, key: key, kind: .recording, id: idString, stamp: stamp, canonical: canonical, dirty: &dirty)
        }
    }

    /// Records a recording deletion if recordings export is currently permitted.
    public func noteRecordingDeleted(_ id: UUID) {
        guard accessProvider().recordings else { return }
        _ = try? withLockedLedger { doc, dirty in
            let access = accessProvider()
            guard access.recordings else { return }
            applyAccessTransitions(&doc, access: access, dirty: &dirty)
            markDeleted(&doc, kind: .recording, id: id.uuidString, dirty: &dirty)
        }
    }

    /// Reconciles after a settings or sync switch changed. Avoids creating ledger/marker files while both sources have
    /// never been enabled.
    public func noteAccessChanged(_ access: LibraryExportAccess? = nil) {
        let probe = access ?? accessProvider()
        if !probe.meetings && !probe.recordings && !FileManager.default.fileExists(atPath: ledgerURL.path) { return }
        _ = try? reconcile(access: access)
    }

    // MARK: Reconcile & Export

    /// Incrementally reconciles enabled file stores against stat stamps and repairs `export.rev` if missing or stale.
    @discardableResult
    public func reconcile(access override: LibraryExportAccess? = nil) throws -> LibraryExportMarker {
        try withLockedLedger { doc, dirty in
            let access = override ?? accessProvider()
            applyAccessTransitions(&doc, access: access, dirty: &dirty)
            var cache: [String: LibraryExportUpsert] = [:]
            try reconcileSources(&doc, access: access, dirty: &dirty, extracted: &cache)
            return LibraryExportMarker(epoch: doc.epoch, seq: doc.seq)
        }
    }

    /// Reconciles enabled sources, repairs the marker if needed, validates `since`, and returns one bounded page.
    public func export(since: LibraryExportCursor? = nil, limit: Int = defaultLimit,
                       access override: LibraryExportAccess? = nil) throws -> LibraryExportPage {
        let boundedLimit = min(max(1, limit), Self.maximumLimit)
        return try withLockedLedger { doc, dirty in
            let access = override ?? accessProvider()
            applyAccessTransitions(&doc, access: access, dirty: &dirty)
            var extracted: [String: LibraryExportUpsert] = [:]
            try reconcileSources(&doc, access: access, dirty: &dirty, extracted: &extracted)

            if let since, since.epoch != doc.epoch || since.seq > doc.seq {
                return LibraryExportPage(resyncRequired: true, records: [], checkpoint: nil)
            }
            let startSeq = since?.seq ?? 0
            let candidates = doc.items.values
                .filter { ($0.state == .upsert || $0.state == .delete) && $0.seq > startSeq }
                .sorted { $0.seq < $1.seq }

            let slice = Array(candidates.prefix(boundedLimit))
            let more = candidates.count > boundedLimit
            let nextSeq: Int64 = if more { slice.last?.seq ?? doc.seq } else { doc.seq }

            var records: [LibraryExportRecord] = []
            records.reserveCapacity(slice.count)
            for entry in slice where access.allows(entry.kind) {
                switch entry.state {
                case .delete:
                    records.append(.delete(LibraryExportDelete(id: entry.id, kind: entry.kind,
                                                               revision: entry.revision ?? "del:\(entry.seq)")))
                case .upsert:
                    let key = Self.itemKey(entry.kind, entry.id)
                    if let cached = extracted[key] {
                        records.append(.upsert(cached))
                    } else if let built = extract(kind: entry.kind, id: entry.id) {
                        records.append(.upsert(built))
                    }
                case .unready:
                    break
                }
            }
            let checkpoint = LibraryExportCheckpoint(nextCursor: LibraryExportCursor(epoch: doc.epoch, seq: nextSeq).stringValue,
                                                     more: more, sources: access)
            return LibraryExportPage(resyncRequired: false, records: records, checkpoint: checkpoint)
        }
    }

    /// Reads the current `export.rev` marker if present and valid.
    public func readMarker() -> LibraryExportMarker? {
        guard let data = try? Data(contentsOf: markerURL) else { return nil }
        return try? JSONDecoder().decode(LibraryExportMarker.self, from: data)
    }

    // MARK: Locked Ledger Operations

    private func withLockedLedger<T>(_ body: (inout Document, inout Bool) throws -> T) throws -> T {
        try lock.withLock {
            try withFileLock {
                var (doc, needsWrite) = try loadLedger()
                let result = try body(&doc, &needsWrite)
                if needsWrite {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                    try Self.writeAtomicDurable(try encoder.encode(doc), to: ledgerURL)
                }
                let expectedMarker = LibraryExportMarker(epoch: doc.epoch, seq: doc.seq)
                if readMarker() != expectedMarker {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                    let data = try encoder.encode(expectedMarker) + Data([0x0A])
                    try Self.writeAtomicDurable(data, to: markerURL)
                }
                return result
            }
        }
    }

    private func loadLedger() throws -> (Document, Bool) {
        guard FileManager.default.fileExists(atPath: ledgerURL.path) else {
            return (.fresh(), true)
        }
        let data = try Data(contentsOf: ledgerURL)
        if let decoded = try? JSONDecoder().decode(Document.self, from: data), !decoded.epoch.isEmpty, decoded.seq >= 0 {
            return (decoded, false)
        }
        // Corrupted ledger JSON: recover cleanly with a fresh epoch so consumers resync safely.
        return (.fresh(), true)
    }

    private func withFileLock<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: lockURL.path])
        }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: lockURL.path])
            }
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    private static func writeAtomicDurable(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: temporary.path])
        }
        var closed = false
        do {
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let count = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: temporary.path])
                    }
                    written += count
                }
            }
            if fcntl(fd, F_FULLFSYNC) != 0 { _ = fsync(fd) }
            close(fd)
            closed = true
            guard rename(temporary.path, url.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
            }
        } catch {
            if !closed { close(fd) }
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    // MARK: Consent Transitions & Reconciliation

    private func applyAccessTransitions(_ doc: inout Document, access: LibraryExportAccess, dirty: inout Bool) {
        func handle(kind: LibraryExportKind, now: Bool, was: inout Bool) {
            if now && !was {
                // Re-publish existing active items and tombstones so nothing skipped while disabled is missed.
                let keys = doc.items.values
                    .filter { $0.kind == kind && ($0.state == .upsert || $0.state == .delete) }
                    .sorted { ($0.seq, $0.id) < ($1.seq, $1.id) }
                    .map { Self.itemKey($0.kind, $0.id) }
                for key in keys {
                    doc.seq += 1
                    doc.items[key]?.seq = doc.seq
                    if doc.items[key]?.state == .delete { doc.items[key]?.revision = "del:\(doc.seq)" }
                }
                was = true
                dirty = true
            } else if !now && was {
                was = false
                dirty = true
            }
        }
        handle(kind: .meeting, now: access.meetings, was: &doc.lastMeetingsAllowed)
        handle(kind: .recording, now: access.recordings, was: &doc.lastRecordingsAllowed)
    }

    private func reconcileSources(_ doc: inout Document, access: LibraryExportAccess, dirty: inout Bool,
                                  extracted: inout [String: LibraryExportUpsert]) throws {
        if access.meetings { try reconcileMeetings(&doc, dirty: &dirty, extracted: &extracted) }
        if access.recordings { try reconcileRecordings(&doc, dirty: &dirty, extracted: &extracted) }
    }

    private func reconcileMeetings(_ doc: inout Document, dirty: inout Bool,
                                   extracted: inout [String: LibraryExportUpsert]) throws {
        let folders = try directoryChildren(of: meetingsRoot)
        var present: Set<String> = []
        for folder in folders {
            guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  MeetingStore.isMeetingFolder(folder) else { continue }
            let id = folder.lastPathComponent
            present.insert(id)
            let key = Self.itemKey(.meeting, id)
            let stamp = Self.meetingStamp(in: folder)
            if let existing = doc.items[key], existing.state != .delete, existing.stamp == stamp { continue }
            let canonical = Self.extractMeeting(id: id, directory: folder)
            if let canonical { extracted[key] = canonical }
            applyInspection(&doc, key: key, kind: .meeting, id: id, stamp: stamp, canonical: canonical, dirty: &dirty)
        }
        let missing = doc.items.values
            .filter { $0.kind == .meeting && $0.state != .delete && !present.contains($0.id) }
            .sorted { $0.id < $1.id }
        for entry in missing { markDeleted(&doc, kind: .meeting, id: entry.id, dirty: &dirty) }
    }

    private func reconcileRecordings(_ doc: inout Document, dirty: inout Bool,
                                     extracted: inout [String: LibraryExportUpsert]) throws {
        let folders = try directoryChildren(of: recordingsRoot)
        var present: Set<String> = []
        for folder in folders {
            guard let uuid = UUID(uuidString: folder.lastPathComponent),
                  FileManager.default.fileExists(atPath: folder.appendingPathComponent(RecordingStore.recordFile).path) else { continue }
            let id = uuid.uuidString
            present.insert(id)
            let key = Self.itemKey(.recording, id)
            let stamp = Self.recordingStamp(in: folder)
            if let existing = doc.items[key], existing.state != .delete, existing.stamp == stamp { continue }
            let canonical = Self.extractRecording(id: uuid, recordingsRoot: recordingsRoot)
            if let canonical { extracted[key] = canonical }
            applyInspection(&doc, key: key, kind: .recording, id: id, stamp: stamp, canonical: canonical, dirty: &dirty)
        }
        let missing = doc.items.values
            .filter { $0.kind == .recording && $0.state != .delete && !present.contains($0.id) }
            .sorted { $0.id < $1.id }
        for entry in missing { markDeleted(&doc, kind: .recording, id: entry.id, dirty: &dirty) }
    }

    private func directoryChildren(of root: URL) throws -> [URL] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory) else { return [] }
        guard isDirectory.boolValue else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTDIR), userInfo: [NSFilePathErrorKey: root.path])
        }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                           options: [.skipsHiddenFiles])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func applyInspection(_ doc: inout Document, key: String, kind: LibraryExportKind, id: String, stamp: String,
                                 canonical: LibraryExportUpsert?, dirty: inout Bool) {
        let existing = doc.items[key]
        if let canonical {
            if var current = existing, current.state == .upsert, current.revision == canonical.revision {
                // Non-semantic file change (e.g. audio/media retention expiry): refresh stamp only, zero seq bump.
                if current.stamp != stamp {
                    current.stamp = stamp
                    doc.items[key] = current
                    dirty = true
                }
                return
            }
            doc.seq += 1
            doc.items[key] = Entry(kind: kind, id: id, state: .upsert, seq: doc.seq, revision: canonical.revision, stamp: stamp)
            dirty = true
        } else {
            if let current = existing {
                if current.state == .upsert {
                    // Previously exported item temporarily re-processing (e.g. Try Again): never emit a bogus delete.
                    return
                }
                if current.state == .unready, current.stamp != stamp {
                    doc.items[key]?.stamp = stamp
                    dirty = true
                }
                return
            }
            doc.items[key] = Entry(kind: kind, id: id, state: .unready, seq: 0, revision: nil, stamp: stamp)
            dirty = true
        }
    }

    private func markDeleted(_ doc: inout Document, kind: LibraryExportKind, id: String, dirty: inout Bool) {
        let key = Self.itemKey(kind, id)
        guard let existing = doc.items[key] else { return }
        switch existing.state {
        case .upsert:
            doc.seq += 1
            doc.items[key] = Entry(kind: kind, id: id, state: .delete, seq: doc.seq, revision: "del:\(doc.seq)", stamp: nil)
            dirty = true
        case .unready:
            doc.items[key] = nil
            dirty = true
        case .delete:
            break
        }
    }

    private func extract(kind: LibraryExportKind, id: String) -> LibraryExportUpsert? {
        switch kind {
        case .meeting:
            Self.extractMeeting(id: id, directory: meetingsRoot.appendingPathComponent(id, isDirectory: true))
        case .recording:
            UUID(uuidString: id).flatMap { Self.extractRecording(id: $0, recordingsRoot: recordingsRoot) }
        }
    }

    // MARK: Fast Stat-Only Stamps

    private static let meetingSemanticFiles = [
        MeetingStorage.sessionFile, MeetingStorage.metadataFile, MeetingStorage.transcriptFile,
        MeetingNotesFile.notesFile, MeetingNotesFile.markdownFile, MeetingStorage.typedNotesFile,
        MeetingStorage.marksFile, MeetingScreens.indexFile, MeetingStorage.speakersFile, MeetingCorrections.file,
    ]

    private static let recordingSemanticFiles = [
        RecordingStore.recordFile, RecordingStore.transcriptFile, RecordingStore.speakersFile,
        RecordingStore.notVoicesFile, RecordingStore.momentsFile, RecordingStore.summaryFile,
        RecordingStore.framesFolder,
    ]

    private static func meetingStamp(in directory: URL) -> String { statStamp(meetingSemanticFiles, in: directory) }
    private static func recordingStamp(in directory: URL) -> String { statStamp(recordingSemanticFiles, in: directory) }

    private static func statStamp(_ names: [String], in directory: URL) -> String {
        names.map { name in
            var info = stat()
            let path = directory.appendingPathComponent(name).path
            guard lstat(path, &info) == 0 else { return "-" }
            return "\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
        }.joined(separator: "|")
    }

    // MARK: Canonical Content Extraction

    private struct HashPayload: Encodable {
        var id: String
        var kind: LibraryExportKind
        var at: String
        var title: String
        var url: String?
        var author: String?
        var passages: [LibraryExportPassage]
        var topics: [String]?
        var activity: LibraryExportActivity?
    }

    private static func revisionHash(_ payload: HashPayload) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(payload)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func wholeSeconds(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        return max(0, Int(value.rounded(.down)))
    }

    private static func isoTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    /// Extracts a ready meeting without mutating disk. Never exports raw audio, `ask.json`, voiceprints, or shared screen images.
    static func extractMeeting(id: String, directory: URL) -> LibraryExportUpsert? {
        guard let session = MeetingStore.session(directory), let endedAt = session.endedAt else { return nil }
        let metadata = MeetingMetadata.read(directory)
        guard metadata.failure == nil, !metadata.pending else { return nil }
        let transcriptURL = directory.appendingPathComponent(MeetingStorage.transcriptFile)
        guard let transcriptData = try? Data(contentsOf: transcriptURL),
              let turns = try? JSONDecoder.meeting.decode([TranscriptTurn].self, from: transcriptData) else { return nil }

        let notes = MeetingNotesFile.read(directory)
        let title = MeetingTitles.display(typed: metadata.title,
                                          recorded: session.title.isEmpty ? MeetingStorage.title(fromFolderName: id) : session.title,
                                          generated: notes?.title)
        let startedAt = session.startedAt
        let duration = max(0, endedAt.timeIntervalSince(startedAt))
        let kind = session.kind ?? .call
        let sourceName = kind == .inPerson ? "In person" : (session.source.isEmpty ? "Call" : session.source)

        var passages: [LibraryExportPassage] = []

        // 1. AI notes (resolved speaker tokens + active spelling fixes), falling back to notes.md when notes.json is absent.
        var notedMarkTimes: Set<Int> = []
        if let notes {
            let names = MeetingNotesFile.names(for: notes, directory: directory)
            func resolve(_ text: String) -> String { notes.resolve(text, names: names).trimmingCharacters(in: .whitespacesAndNewlines) }
            let summary = resolve(notes.summary)
            if !summary.isEmpty { passages.append(LibraryExportPassage(text: summary)) }
            for decision in notes.decisions {
                let body = resolve(decision.text)
                guard !body.isEmpty else { continue }
                let label = decision.status == .decided ? "Decision" : "Decision (\(decision.status.rawValue))"
                passages.append(LibraryExportPassage(text: "\(label): \(body)", seconds: decision.at.map(wholeSeconds)))
            }
            for item in notes.actionItems {
                let task = resolve(item.task)
                guard !task.isEmpty else { continue }
                let done = item.done == true ? " (done)" : ""
                let owner = notes.ownerName(item, names: names).map { " (\($0))" } ?? ""
                let due = item.due.map(resolve).flatMap { $0.isEmpty ? nil : " [due: \($0)]" } ?? ""
                passages.append(LibraryExportPassage(text: "Action item\(done)\(owner): \(task)\(due)", seconds: item.at.map(wholeSeconds)))
            }
            for section in notes.sections {
                let heading = resolve(section.heading)
                for item in section.items {
                    let body = resolve(item.text)
                    guard !body.isEmpty else { continue }
                    let text = heading.isEmpty ? body : "\(heading): \(body)"
                    passages.append(LibraryExportPassage(text: text, seconds: item.at.map(wholeSeconds)))
                }
            }
            for mark in notes.marks {
                let note = resolve(mark.note)
                guard !note.isEmpty else { continue }
                let sec = wholeSeconds(mark.t)
                notedMarkTimes.insert(sec)
                let prefix = mark.label.map(resolve).flatMap { $0.isEmpty ? nil : "Marked moment (\($0)): " } ?? "Marked moment: "
                passages.append(LibraryExportPassage(text: prefix + note, seconds: sec))
            }
        } else if let markdown = MeetingQuery.notesMarkdown(directory) {
            for raw in markdown.components(separatedBy: "\n") {
                var text = raw.trimmingCharacters(in: .whitespaces)
                if text.isEmpty || text.hasPrefix("#") || (text.hasPrefix("_Notes by ") && text.hasSuffix("_")) { continue }
                text = text.trimmingCharacters(in: CharacterSet(charactersIn: "-*• ")).trimmingCharacters(in: .whitespaces)
                for box in ["[ ] ", "[x] ", "[X] "] where text.hasPrefix(box) { text.removeFirst(box.count) }
                guard !text.isEmpty else { continue }
                passages.append(LibraryExportPassage(text: text, seconds: MeetingQuery.notesTime(text).map(wholeSeconds)))
            }
        }

        // 2. Typed Sidekick notes.
        if let typed = MeetingTypedNotes.read(from: directory) {
            for line in typed.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { passages.append(LibraryExportPassage(text: trimmed)) }
            }
        }

        // 3. Labeled marks not already represented by notes.marks.
        for mark in MeetingMark.read(directory) {
            let label = mark.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let sec = wholeSeconds(mark.t)
            if !label.isEmpty, !notedMarkTimes.contains(sec) {
                passages.append(LibraryExportPassage(text: "Marked moment: \(label)", seconds: sec))
            }
        }

        // 4. Shared screens: caption + OCR text only (never imagePath for meetings).
        let screenCaptions = Dictionary((notes?.screens ?? []).map { ($0.id, $0.caption) }) { first, _ in first }
        for screen in MeetingScreens.load(from: directory) {
            let caption = screenCaptions[screen.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let ocr = screen.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let combined = [caption, ocr].filter { !$0.isEmpty }.joined(separator: "\n")
            guard !combined.isEmpty else { continue }
            let sharer = screen.sharer?.trimmingCharacters(in: .whitespacesAndNewlines)
            passages.append(LibraryExportPassage(text: combined, seconds: wholeSeconds(screen.at),
                                                 speaker: sharer?.isEmpty == false ? sharer : nil))
        }

        // 5. Rendered transcript turns.
        for turn in turns {
            let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let speaker = turn.speaker.trimmingCharacters(in: .whitespacesAndNewlines)
            passages.append(LibraryExportPassage(text: text, seconds: wholeSeconds(turn.start),
                                                 speaker: speaker.isEmpty ? nil : speaker))
        }

        guard !passages.isEmpty else { return nil }

        let at = isoTimestamp(startedAt)
        let activity = LibraryExportActivity(seconds: max(0, Int(duration.rounded())), from: sourceName)
        let revision = revisionHash(HashPayload(id: id, kind: .meeting, at: at, title: title, url: nil, author: nil,
                                                passages: passages, topics: nil, activity: activity))
        return LibraryExportUpsert(id: id, kind: .meeting, revision: revision, at: at, title: title, url: nil,
                                   author: nil, passages: passages, topics: nil, activity: activity)
    }

    private static var recordingDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    /// Extracts a core-ready recording without mutating disk. Uses user-given speaker names only (no voiceprint guesses),
    /// redacts private link filenames, includes verified `imagePath` inside `frames/`, and never exports raw media.
    static func extractRecording(id: UUID, recordingsRoot: URL) -> LibraryExportUpsert? {
        let directory = recordingsRoot.appendingPathComponent(id.uuidString, isDirectory: true)
        func read<Value: Decodable>(_ type: Value.Type, _ file: String) -> Value? {
            (try? Data(contentsOf: directory.appendingPathComponent(file))).flatMap { try? recordingDecoder.decode(type, from: $0) }
        }
        guard let recording = read(Recording.self, RecordingStore.recordFile) else { return nil }
        // Core stage readiness, independent of summary.
        guard !recording.isUnfinished, recording.transcript.status == .done || recording.pictures.status == .done else { return nil }

        let given = read([String: String].self, RecordingStore.speakersFile) ?? [:]
        let names = given.filter { $0.key != $0.value }
        let notVoices = Set(read([String].self, RecordingStore.notVoicesFile) ?? []).filter { MeetingTimeline.isUnnamed(given[$0] ?? $0) }

        var transcript = read(RecordingTranscript.self, RecordingStore.transcriptFile)
        if var loaded = transcript {
            for index in loaded.turns.indices {
                let label = loaded.turns[index].label ?? loaded.turns[index].speaker
                let shown = names[label] ?? label
                loaded.turns[index].label = label
                loaded.turns[index].speaker = notVoices.contains(label) ? RecordingTranscript.notVoice(shown) : shown
            }
            transcript = loaded
        }
        let moments = (read([RecordingMoment].self, RecordingStore.momentsFile) ?? []).sorted { ($0.at, $0.id) < ($1.at, $1.id) }

        var passages: [LibraryExportPassage] = []

        // 1. AI Summary (if written), redacted for private link filenames.
        if let rawSummary = read(RecordingSummary.self, RecordingStore.summaryFile) {
            let summary = MCPBrowse.shared(rawSummary, of: recording, transcript, names: names)
            func resolve(_ text: String) -> String { summary.resolve(text, names: names).trimmingCharacters(in: .whitespacesAndNewlines) }
            let overview = resolve(summary.overview)
            if !overview.isEmpty { passages.append(LibraryExportPassage(text: overview)) }
            for point in summary.keyPoints {
                let body = resolve(point.text)
                guard !body.isEmpty else { continue }
                passages.append(LibraryExportPassage(text: body, seconds: point.at.map(wholeSeconds)))
            }
            for chapter in summary.chapters {
                let heading = resolve(chapter.title)
                if chapter.points.isEmpty {
                    if !heading.isEmpty { passages.append(LibraryExportPassage(text: heading, seconds: wholeSeconds(chapter.start))) }
                } else {
                    for point in chapter.points {
                        let body = resolve(point.text)
                        guard !body.isEmpty else { continue }
                        let text = heading.isEmpty ? body : "\(heading): \(body)"
                        passages.append(LibraryExportPassage(text: text, seconds: wholeSeconds(point.at ?? chapter.start)))
                    }
                }
            }
        }

        // 2. Transcript turns.
        if let transcript {
            let showSpeakers = transcript.showsSpeakers
            for turn in transcript.turns {
                let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let speaker = showSpeakers ? turn.speaker.trimmingCharacters(in: .whitespacesAndNewlines) : nil
                passages.append(LibraryExportPassage(text: text, seconds: wholeSeconds(turn.start),
                                                     speaker: speaker?.isEmpty == false ? speaker : nil))
            }
        }

        // 3. Key pictures with verified trusted imagePath inside `Recordings/<UUID>/frames/`.
        let framesDir = directory.appendingPathComponent(RecordingStore.framesFolder, isDirectory: true)
        let resolvedDirPrefix = directory.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let resolvedFrames = framesDir.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedFramesPrefix: String? = resolvedFrames.hasPrefix(resolvedDirPrefix) ? (resolvedFrames + "/") : nil
        for moment in moments {
            let ocr = moment.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let verifiedPath = resolvedFramesPrefix.flatMap { Self.verifiedFramePath(moment.file, in: framesDir, resolvedPrefix: $0) }
            guard verifiedPath != nil || !ocr.isEmpty else { continue }
            passages.append(LibraryExportPassage(text: ocr, seconds: wholeSeconds(moment.at), imagePath: verifiedPath))
        }

        guard !passages.isEmpty else { return nil }

        let idString = recording.id.uuidString
        let at = isoTimestamp(recording.addedAt)
        let title = MCPBrowse.title(recording)
        let url = MCPBrowse.page(recording)
        let author = recording.source.link?.channel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let topics = recording.categories?.words
        let durationSeconds = recording.media.map { max(0, Int($0.duration.rounded())) }
        let fromSource = recording.source.link != nil ? recording.source.name : nil
        let activity: LibraryExportActivity? = (durationSeconds != nil || fromSource != nil)
            ? LibraryExportActivity(seconds: durationSeconds, from: fromSource) : nil

        let revision = revisionHash(HashPayload(id: idString, kind: .recording, at: at, title: title, url: url,
                                                author: author?.isEmpty == false ? author : nil, passages: passages,
                                                topics: topics?.isEmpty == false ? topics : nil, activity: activity))
        return LibraryExportUpsert(id: idString, kind: .recording, revision: revision, at: at, title: title, url: url,
                                   author: author?.isEmpty == false ? author : nil, passages: passages,
                                   topics: topics?.isEmpty == false ? topics : nil, activity: activity)
    }

    private static func verifiedFramePath(_ file: String, in framesDir: URL, resolvedPrefix: String) -> String? {
        guard !file.isEmpty, !file.hasPrefix("."), !file.contains("/"), !file.contains("\\") else { return nil }
        let candidate = framesDir.appendingPathComponent(file)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue else { return nil }
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolved.hasPrefix(resolvedPrefix) else { return nil }
        return resolved
    }
}

// MARK: - CLI Environment & Dispatch

/// Argument parsing, isolated synthetic storage resolution, and stdio execution for `GoblinApp export`.
public enum LibraryExportCLI {
    public static let dataDirEnv = "GOBLIN_DATA_DIR"
    public static let syntheticPreferencesFile = "preferences.plist"

    public struct Options: Sendable, Equatable {
        public var since: LibraryExportCursor?
        public var limit: Int = LibraryExportLedger.defaultLimit

        public init(since: LibraryExportCursor? = nil, limit: Int = LibraryExportLedger.defaultLimit) {
            self.since = since
            self.limit = limit
        }
    }

    public struct RuntimeEnvironment: Sendable {
        public let dataDirectory: URL
        public let meetingsRoot: URL
        public let recordingsRoot: URL
        /// True only when `GOBLIN_DATA_DIR` points to an isolated directory outside real `Application Support/gob.lin`.
        public let isIsolated: Bool
        private let readBool: @Sendable (String) -> Bool

        public init(dataDirectory: URL, meetingsRoot: URL, recordingsRoot: URL, isIsolated: Bool,
                    readBool: @escaping @Sendable (String) -> Bool) {
            self.dataDirectory = dataDirectory
            self.meetingsRoot = meetingsRoot
            self.recordingsRoot = recordingsRoot
            self.isIsolated = isIsolated
            self.readBool = readBool
        }

        public func bool(forKey key: String) -> Bool { readBool(key) }

        public func meetingsAllowed(enabledKey: String) -> Bool {
            readBool(enabledKey) || LibraryExportAccess.meetingsSyncEnabled(in: meetingsRoot)
        }

        public func exportAccess(meetingsEnabledKey: String) -> LibraryExportAccess {
            LibraryExportAccess(meetings: meetingsAllowed(enabledKey: meetingsEnabledKey),
                                recordings: readBool(MCPLibraryAccess.recordingsKey))
        }
    }

    public enum ParseError: Error, LocalizedError, Equatable {
        case usage(String)

        public var errorDescription: String? {
            switch self {
            case .usage(let message): message
            }
        }
    }

    /// Parses arguments following `export` (`[--since EPOCH:SEQ] [--limit N]`).
    public static func parse(_ arguments: [String]) throws -> Options {
        var options = Options()
        var sawSince = false, sawLimit = false
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--since":
                guard !sawSince, index + 1 < arguments.count else {
                    throw ParseError.usage("Usage: GoblinApp export [--since EPOCH:SEQ] [--limit N]")
                }
                guard let cursor = LibraryExportCursor(parsing: arguments[index + 1]) else {
                    throw ParseError.usage("Invalid --since cursor. Expected EPOCH:SEQ with a nonnegative integer sequence.")
                }
                options.since = cursor
                sawSince = true
                index += 2
            case "--limit":
                guard !sawLimit, index + 1 < arguments.count else {
                    throw ParseError.usage("Usage: GoblinApp export [--since EPOCH:SEQ] [--limit N]")
                }
                let raw = arguments[index + 1]
                guard raw.allSatisfy({ $0.isASCII && $0.isNumber }),
                      let limit = Int(raw), (1...LibraryExportLedger.maximumLimit).contains(limit) else {
                    throw ParseError.usage("--limit must be an integer between 1 and \(LibraryExportLedger.maximumLimit).")
                }
                options.limit = limit
                sawLimit = true
                index += 2
            default:
                throw ParseError.usage("Usage: GoblinApp export [--since EPOCH:SEQ] [--limit N]")
            }
        }
        return options
    }

    /// Resolves storage roots and access-switch reader. Synthetic `preferences.plist` is ONLY honored when
    /// `GOBLIN_DATA_DIR` resolves outside real `~/Library/Application Support/gob.lin`, preventing consent bypass.
    public static func resolveEnvironment(environment: [String: String] = ProcessInfo.processInfo.environment,
                                          realDataDirectory: URL = LibraryExportLedger.defaultDataDirectory,
                                          defaults: (@Sendable (String) -> Bool)? = nil) -> RuntimeEnvironment {
        let readDefault: @Sendable (String) -> Bool = defaults ?? { MeetingStorage.appDefaults.bool(forKey: $0) }
        let realResolved = canonicalPath(realDataDirectory)
        if let raw = environment[dataDirEnv]?.trimmingCharacters(in: .whitespacesAndNewlines),
           raw.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
            let candidateResolved = canonicalPath(candidate)
            let meetingsCandidate = candidate.appendingPathComponent("Meetings", isDirectory: true)
            let recordingsCandidate = candidate.appendingPathComponent("Recordings", isDirectory: true)
            let meetingsResolved = canonicalPath(meetingsCandidate)
            let recordingsResolved = canonicalPath(recordingsCandidate)
            if !overlaps(candidateResolved, realResolved),
               !overlaps(meetingsResolved, realResolved),
               !overlaps(recordingsResolved, realResolved) {
                let prefsURL = candidate.appendingPathComponent(syntheticPreferencesFile)
                return RuntimeEnvironment(
                    dataDirectory: candidate,
                    meetingsRoot: meetingsCandidate,
                    recordingsRoot: recordingsCandidate,
                    isIsolated: true,
                    readBool: { key in Self.readPlistBool(key, from: prefsURL) }
                )
            }
        }
        return RuntimeEnvironment(
            dataDirectory: realDataDirectory.standardizedFileURL,
            meetingsRoot: realDataDirectory.appendingPathComponent("Meetings", isDirectory: true).standardizedFileURL,
            recordingsRoot: realDataDirectory.appendingPathComponent("Recordings", isDirectory: true).standardizedFileURL,
            isIsolated: false,
            readBool: readDefault
        )
    }

    /// Runs `GoblinApp export` on stdout (with stray stdout redirected to stderr) and exits.
    public static func serveStandardIO(arguments: [String], meetingsEnabledKey: String) -> Never {
        let protocolOutput = dup(STDOUT_FILENO)
        dup2(STDERR_FILENO, STDOUT_FILENO)
        signal(SIGPIPE, SIG_IGN)
        let output = FileHandle(fileDescriptor: protocolOutput, closeOnDealloc: false)
        let options: Options
        do {
            options = try parse(arguments)
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("\(error.localizedDescription)\n".utf8))
            exit(2)
        }
        let env = resolveEnvironment()
        let ledger = LibraryExportLedger(dataDirectory: env.dataDirectory, meetingsRoot: env.meetingsRoot,
                                         recordingsRoot: env.recordingsRoot) {
            env.exportAccess(meetingsEnabledKey: meetingsEnabledKey)
        }
        do {
            let page = try ledger.export(since: options.since, limit: options.limit)
            let lines = try page.jsonLines()
            var payload = Data()
            for line in lines {
                payload.append(contentsOf: line.utf8)
                payload.append(0x0A)
            }
            try output.write(contentsOf: payload)
            exit(0)
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("gob.lin export failed: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func readPlistBool(_ key: String, from url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let value = plist[key] as? Bool else { return false }
        return value
    }

    /// Resolves symlinks (including dangling symlinks and non-existent leaves) by walking to the deepest existing node.
    private static func canonicalPath(_ url: URL, depth: Int = 0) -> String {
        guard depth < 40 else { return url.standardizedFileURL.path }
        var current = url.standardizedFileURL
        var tail: [String] = []
        while true {
            var info = stat()
            if lstat(current.path, &info) == 0 {
                if (info.st_mode & S_IFMT) == S_IFLNK,
                   let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: current.path) {
                    let target = destination.hasPrefix("/")
                        ? URL(fileURLWithPath: destination)
                        : current.deletingLastPathComponent().appendingPathComponent(destination)
                    var rebuilt = target.standardizedFileURL
                    for component in tail.reversed() { rebuilt.appendPathComponent(component) }
                    return canonicalPath(rebuilt, depth: depth + 1)
                }
                break
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            tail.append(current.lastPathComponent)
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for component in tail.reversed() { resolved.appendPathComponent(component) }
        return resolved.standardizedFileURL.path
    }

    private static func overlaps(_ a: String, _ b: String) -> Bool {
        a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
    }
}
