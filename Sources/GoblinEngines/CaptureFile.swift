import Darwin
import Foundation
import GoblinCore

// The fixed-size header is checkpointed while recording, so recovery never requires an in-memory recording.
final class CaptureFile {
    let sessionID: UUID
    let partialURL: URL
    private let finalURL: URL
    private var handle: FileHandle?
    private(set) var sampleCount: Int64 = 0
    private var checkpointTime = ContinuousClock.now

    init(sessionID: UUID, directory: URL, note entry: HistoryEntry? = nil) throws {
        guard directory.isFileURL else { throw AudioCaptureFailure(.storageFailed) }
        self.sessionID = sessionID
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        partialURL = directory.appendingPathComponent(sessionID.uuidString + ".partial.wav")
        finalURL = directory.appendingPathComponent(sessionID.uuidString + ".wav")
        let fd = open(partialURL.path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw AudioCaptureFailure(.storageFailed) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd); try? FileManager.default.removeItem(at: partialURL)
            throw AudioCaptureFailure(.storageFailed)
        }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let note = [UInt8](entry.flatMap { try? JSONEncoder().encode($0) } ?? Data())
        fsetxattr(fd, Self.noteName, note, note.count, 0, 0)
        do { try handle!.write(contentsOf: Self.header(samples: 0)); try handle!.synchronize(); try Self.syncDirectory(directory) }
        catch { try? handle?.close(); handle = nil; try? FileManager.default.removeItem(at: partialURL); throw error }
    }

    func append(_ samples: [Float]) throws {
        guard let handle, sampleCount + Int64(samples.count) <= Int64((UInt32.max - 36) / 2) else {
            throw AudioCaptureFailure(.storageFailed, recoveryURL: partialURL)
        }
        // 16-bit, as meetings keep theirs: half the size of the float samples they arrive as.
        let pcm = samples.map { Int16((max(-1, min(1, $0)) * 32_767).rounded()).littleEndian }
        try pcm.withUnsafeBytes { try handle.write(contentsOf: Data($0)) }
        sampleCount += Int64(samples.count)
        if checkpointTime.duration(to: .now) >= .seconds(1) { try checkpoint(); checkpointTime = .now }
    }

    func checkpoint() throws {
        guard let handle else { return }
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Self.header(samples: sampleCount))
        try handle.truncate(atOffset: UInt64(44 + sampleCount * 2))
        try handle.seekToEnd()
        try handle.synchronize()
    }

    func finish(preRoll: Int) throws -> CapturedAudio {
        do {
            try checkpoint()
            // Keep the writer lock through the rename so recovery cannot race finalization.
            try FileManager.default.moveItem(at: partialURL, to: finalURL)
            try Self.syncDirectory(finalURL.deletingLastPathComponent())
        } catch {
            let recovery = FileManager.default.fileExists(atPath: finalURL.path) ? finalURL : partialURL
            throw AudioCaptureFailure(.storageFailed, recoveryURL: recovery)
        }
        defer { handle = nil }
        return CapturedAudio(sessionID: sessionID, fileURL: finalURL, sampleCount: sampleCount, preRollSampleCount: preRoll, lock: handle)
    }

    func cancel() throws {
        if FileManager.default.fileExists(atPath: partialURL.path) { try FileManager.default.removeItem(at: partialURL); try Self.syncDirectory(partialURL.deletingLastPathComponent()) }
        try handle?.close(); handle = nil
    }

    func preserve() {
        if let handle, let bytes = try? handle.seekToEnd(),
           bytes >= 44, bytes - 44 <= UInt64(UInt32.max - 36) {
            sampleCount = max(sampleCount, Int64((bytes - 44) / 2))
            try? checkpoint()
        }
        try? handle?.close(); handle = nil
    }

    /// Takes a crash or force-quit cut off, each given to `save` with its recording, which goes once `save` returns. Returns
    /// how many `save` added. A take another copy of gob.lin still has open, or one begun after `launch`, is left alone.
    static func recover(in directory: URL, before launch: Date, save: @Sendable (HistoryEntry, URL) async throws -> Bool) async -> Int {
        var added = 0
        for url in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            where url.pathExtension == "wav" {
            // Without a note it's from an earlier version, which didn't say what it was, or made this instant: locking
            // that one would stop its dictation.
            guard getxattr(url.path, noteName, nil, 0, 0, XATTR_NOFOLLOW) >= 0 else { continue }
            let fd = open(url.path, O_RDWR | O_NOFOLLOW)
            guard fd >= 0 else { continue }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0, let note = note(of: fd) else { continue }
            if !note.isEmpty {
                guard var entry = try? JSONDecoder().decode(HistoryEntry.self, from: note), entry.createdAt < launch,
                      let bytes = try? handle.seekToEnd() else { continue }
                let samples = min((Int64(bytes) - 44) / 2, Int64((UInt32.max - 36) / 2))
                // A microphone kept ready gives a take up to half a second from before it began.
                if samples > 8_000 {
                    entry.audioDuration = Double(samples) / 16_000
                    entry.completedAt = entry.createdAt.addingTimeInterval(entry.audioDuration)
                    do {
                        try handle.seek(toOffset: 0)
                        try handle.write(contentsOf: header(samples: samples))
                        try handle.truncate(atOffset: UInt64(44 + samples * 2))
                        try handle.synchronize()
                        if try await save(entry, url) { added += 1 }
                    } catch { continue }
                }
            }
            try? FileManager.default.removeItem(at: url)
        }
        return added
    }

    /// From now on a crash loses this take, as its person cancelled it.
    static func discard(_ sessionID: UUID, in directory: URL) {
        // In this order, a take renamed meanwhile is still found.
        for name in [".partial.wav", ".wav"] {
            setxattr(directory.appendingPathComponent(sessionID.uuidString + name).path, noteName, nil, 0, 0, XATTR_NOFOLLOW)
        }
    }

    /// What History would keep of the take, so the next launch can if this one never does. Empty for a take nobody meant to
    /// keep. It's on the file itself, so the two can't come apart.
    private static let noteName = "app.goblin.dictation"

    private static func note(of fd: Int32) -> Data? {
        let size = fgetxattr(fd, noteName, nil, 0, 0, 0)
        guard size >= 0 else { return nil }
        var note = Data(count: size)
        return note.withUnsafeMutableBytes { fgetxattr(fd, noteName, $0.baseAddress, size, 0, 0) } == size ? note : nil
    }

    private static func syncDirectory(_ directory: URL) throws {
        let fd = open(directory.path, O_RDONLY)
        guard fd >= 0 else { throw AudioCaptureFailure(.storageFailed) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw AudioCaptureFailure(.storageFailed) }
    }

    private static func header(samples: Int64) -> Data {
        var bytes = Data()
        func ascii(_ string: String) { bytes.append(contentsOf: string.utf8) }
        func u16(_ value: UInt16) { var value = value.littleEndian; withUnsafeBytes(of: &value) { bytes.append(contentsOf: $0) } }
        func u32(_ value: UInt32) { var value = value.littleEndian; withUnsafeBytes(of: &value) { bytes.append(contentsOf: $0) } }
        let size = UInt32(samples * 2)
        ascii("RIFF"); u32(36 + size); ascii("WAVEfmt "); u32(16)
        u16(1); u16(1); u32(16_000); u32(32_000); u16(2); u16(16)
        ascii("data"); u32(size)
        return bytes
    }
}
