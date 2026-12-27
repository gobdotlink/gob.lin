import CryptoKit
import Foundation

/// A call's microphone with the call's sound taken out, kept from the live echo canceller so the pass after the call
/// needn't take it out again. It's a second copy of what was said, about 230 MB an hour: it goes as soon as processing
/// succeeds, and with the audio everywhere the audio is deleted (`MeetingStore`).
///
/// The file is a 32-byte seal, then the samples as Float32: the after-call transcript changes with 16-bit ones. The seal
/// is a hash over the model, every microphone sample and every sample of the call's sound the canceller was given, and
/// every sample it gave back. `load` works it out again from the two WAVs and the file, and hands the samples over only
/// when it matches, so they are what cancelling those WAVs gives. A call it stopped partway through, call audio that
/// came too late to be paired, a gap one side didn't hear, a crash, another recording's file: each one leaves a seal
/// that doesn't match, or none, and the call is cancelled as if there were no file.
enum CleanedMicrophone {
    static let sealBytes = SHA256.byteCount
    /// The disk space left to everything else: with less than this free, the file goes and the recording keeps the space.
    static let minimumFreeBytes: Int64 = 1_000_000_000

    static func url(in directory: URL) -> URL { directory.appendingPathComponent(MeetingStorage.cleanedMicrophoneFile) }

    static func remove(from directory: URL) throws {
        let url = url(in: directory)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    /// Free bytes on the volume `directory` is on; nil when it can't be told.
    static func freeBytes(_ directory: URL) -> Int64? {
        (try? FileManager.default.attributesOfFileSystem(forPath: directory.path)[.systemFreeSize] as? NSNumber)?.int64Value
    }

    /// What the seal is made from.
    private struct Seal {
        private var microphone = SHA256(), reference = SHA256(), cleaned = SHA256()

        mutating func heard(microphone samples: [Float], reference call: ArraySlice<Float>) {
            samples.withUnsafeBytes { microphone.update(bufferPointer: $0) }
            call.withUnsafeBytes { reference.update(bufferPointer: $0) }
        }

        mutating func heardSilence(_ count: Int) {
            let silence = [Float](repeating: 0, count: min(count, 65_536))
            for start in stride(from: 0, to: count, by: 65_536) {
                silence.prefix(count - start).withUnsafeBytes { reference.update(bufferPointer: $0) }
            }
        }

        mutating func gave(_ samples: [Float]) { samples.withUnsafeBytes { cleaned.update(bufferPointer: $0) } }

        func value(model: String) -> Data {
            var all = SHA256()
            all.update(data: Data("cleaned microphone 1\n\(model)\n".utf8))
            for digest in [microphone.finalize(), reference.finalize(), cleaned.finalize()] {
                digest.withUnsafeBytes { all.update(bufferPointer: $0) }
            }
            return Data(all.finalize())
        }
    }

    /// Writes the file while a call records. Only the live canceller's worker uses it, never a capture or a track's
    /// recorder, so the recording doesn't wait on it; and whatever goes wrong here drops this file alone.
    final class Writer {
        private let directory: URL
        private let model: String
        private let free: (URL) -> Int64?
        private let log: (String) -> Void
        /// Nil once the file is finished or dropped.
        private var file: FileHandle?
        private var seal = Seal()
        private var heard = 0, written = 0

        /// Nil when the file can't be made.
        init?(directory: URL, model: String = MeetingEchoModel.files.identity,
              free: @escaping (URL) -> Int64? = CleanedMicrophone.freeBytes, log: @escaping (String) -> Void) {
            self.directory = directory
            self.model = model
            self.free = free
            self.log = log
            let url = CleanedMicrophone.url(in: directory)
            // Made as the recorder makes a track's WAV, so with the same permissions.
            guard FileManager.default.createFile(atPath: url.path, contents: Data(count: sealBytes)),
                  let file = try? FileHandle(forWritingTo: url), (try? file.seekToEnd()) != nil else { return nil }
            self.file = file
        }

        /// What the canceller was given, silence that stood in for the call's sound included.
        func heard(_ microphone: [Float], reference: [Float]) {
            guard file != nil else { return }
            seal.heard(microphone: microphone, reference: reference[...])
            heard += microphone.count
        }

        /// What it gave back, as the live transcript hears it.
        func append(_ samples: [Float]) {
            guard let file, !samples.isEmpty else { return }
            guard free(directory).map({ $0 >= CleanedMicrophone.minimumFreeBytes }) ?? true else { return drop("the disk is nearly full") }
            do { try samples.withUnsafeBytes { try file.write(contentsOf: Data($0)) } } catch { return drop(error.localizedDescription) }
            seal.gave(samples)
            written += samples.count
        }

        /// Once the canceller has given everything back: the seal, last, makes the file one that can be used.
        func finish() {
            guard let file else { return }
            guard heard > 0, written == heard else { return drop("\(written) samples came back for \(heard)") }
            do {
                try file.seek(toOffset: 0)
                try file.write(contentsOf: seal.value(model: model))
                try file.close()
                self.file = nil
                log("echo-cancelled microphone kept for after the call")
            } catch { drop(error.localizedDescription) }
        }

        func drop(_ reason: String) {
            guard let file else { return }
            self.file = nil
            try? file.close()
            try? CleanedMicrophone.remove(from: directory)
            log("echo-cancelled microphone not kept for after the call: \(reason)")
        }
    }

    /// The samples the live canceller gave for exactly these tracks, or nil when it left none or they can't be shown to
    /// be: then the file is of no use and goes. `system` may be longer or shorter than the microphone; the canceller
    /// hears silence past its end.
    static func load(from directory: URL, microphone: [Float], system: [Float], model: String = MeetingEchoModel.files.identity,
                     log: (String) -> Void) -> [Float]? {
        guard FileManager.default.fileExists(atPath: url(in: directory).path) else { return nil }
        if let samples = read(directory, count: microphone.count, matching: { seal, samples in
            var expected = Seal()
            expected.heard(microphone: microphone, reference: system.prefix(microphone.count))
            expected.heardSilence(max(0, microphone.count - system.count))
            expected.gave(samples)
            return expected.value(model: model) == seal
        }) { return samples }
        log("the echo-cancelled microphone kept from the call isn't whole or isn't this recording's, so it's made again")
        try? remove(from: directory)
        return nil
    }

    /// The file's samples when there are `count` of them and `matching` says so. They're checked after they're read, so
    /// what was checked is what's used.
    private static func read(_ directory: URL, count: Int, matching: (Data, [Float]) -> Bool) -> [Float]? {
        guard let file = try? FileHandle(forReadingFrom: url(in: directory)) else { return nil }
        defer { try? file.close() }
        let bytes = count * MemoryLayout<Float>.size
        guard count > 0, (try? file.seekToEnd()) == UInt64(sealBytes + bytes), (try? file.seek(toOffset: 0)) != nil,
              let seal = try? file.read(upToCount: sealBytes), seal.count == sealBytes, seal.contains(where: { $0 != 0 }) else { return nil }
        // Straight into the array: the whole track is a quarter of a gigabyte an hour.
        let samples = [Float](unsafeUninitializedCapacity: count) { buffer, filled in
            let raw = UnsafeMutableRawBufferPointer(buffer)
            var done = 0
            while done < bytes {
                let got = Darwin.read(file.fileDescriptor, raw.baseAddress! + done, min(bytes - done, 16_777_216))
                guard got > 0 else { break }
                done += got
            }
            filled = done / MemoryLayout<Float>.size
        }
        return samples.count == count && matching(seal, samples) ? samples : nil
    }
}
