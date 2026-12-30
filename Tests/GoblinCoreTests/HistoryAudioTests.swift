import AVFAudio
import Foundation
import Testing
@testable import GoblinCore

/// Recordings are kept as FLAC only when every sample survives; anything else stays the file it was.
final class HistoryAudioTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("history-audio-test-" + UUID().uuidString)
    private var audio: URL { directory.appendingPathComponent("audio") }

    init() throws { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: directory) }

    private func recording(_ frames: Int, _ format: AVAudioCommonFormat = .pcmFormatInt16, channels: UInt32 = 1) throws -> URL {
        let url = directory.appendingPathComponent(UUID().uuidString + ".wav")
        let layout = try #require(AVAudioFormat(commonFormat: format, sampleRate: 16_000, channels: channels, interleaved: true))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: layout, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        for index in 0..<frames * Int(channels) {
            // A tone with noise, and both extremes, which a lossy or float round trip would move.
            let value = index % 997 == 0 ? Int16.min : index % 991 == 0 ? .max : Int16(sin(Double(index) / 9) * 9_000) + .random(in: -40...40)
            buffer.int16ChannelData?[0][index] = value
            buffer.floatChannelData?[0][index] = Float(value) / 32_768
        }
        let file = try AVAudioFile(forWriting: url, settings: layout.settings, commonFormat: format, interleaved: true)
        try file.write(from: buffer)
        file.close()
        return url
    }

    private func samples(_ url: URL) throws -> [Int16] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        let part = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_096))
        var all: [Int16] = []
        while file.framePosition < file.length {
            try file.read(into: part)
            try #require(part.frameLength > 0)
            all += UnsafeBufferPointer(start: part.int16ChannelData![0], count: Int(part.frameLength))
        }
        return all
    }

    private func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: audio.path).sorted() }

    // One block, a sample either side of the 65,536 read at a time, and several reads.
    @Test(arguments: [4_608, 65_535, 65_537, 200_000])
    func everySampleIsKeptInLessSpace(frames: Int) async throws {
        let store = try HistoryStore(directory: directory), source = try recording(frames)
        try await store.setSyncEnabled(true)
        let entry = HistoryEntry(rawText: "words", finalText: "Words.", targetApplicationName: "Notes", audioDuration: 0.1 + 0.2)
        let saved = try await store.insert(entry, untrimmedAudioURL: source)
        // A change made while the recording is being made smaller survives it.
        try await store.setStarred(true, id: entry.id)
        let seconds = try await HistoryStore(directory: directory.appendingPathComponent("plain")).insertedSeconds(entry)
        let revision = try await store.outgoingRecord(id: entry.id)?.revision

        let kept = try #require(try await store.audioFileURL(for: entry.id))
        #expect(kept.pathExtension == "flac")
        #expect(try files() == [kept.lastPathComponent])
        #expect(try samples(kept) == samples(source))
        let attributes = try FileManager.default.attributesOfItem(atPath: kept.path)
        let size = try #require(attributes[.size] as? Int)
        #expect(size < frames * 2)
        #expect(attributes[.posixPermissions] as? Int == 0o600)

        var expected = saved
        expected.audioFilename = kept.lastPathComponent
        expected.starred = true
        #expect(try await HistoryStore(directory: directory).entry(id: entry.id) == expected)
        #expect(try await store.counts().totalSeconds == seconds)
        #expect(try await store.outgoingRecord(id: entry.id)?.revision == revision, "iCloud never hears of the recording")

        // Transcribe Again saves a copy of the FLAC under a new dictation.
        let again = try await store.insert(HistoryEntry(rawText: "words", finalText: "words"), untrimmedAudioURL: kept)
        let copy = try #require(try await store.audioFileURL(for: again.id))
        #expect(copy != kept && copy.pathExtension == "flac")
        #expect(try Data(contentsOf: copy) == Data(contentsOf: kept))
        try await store.deleteAll()
        #expect(try files().isEmpty)
    }

    @Test(arguments: ["short", "float", "stereo", "not audio", "empty"])
    func anythingElseStaysTheFileItWas(kind: String) async throws {
        let store = try HistoryStore(directory: directory)
        let source = switch kind {
        case "short": try recording(4_607)
        case "float": try recording(20_000, .pcmFormatFloat32)
        case "stereo": try recording(20_000, channels: 2)
        default: directory.appendingPathComponent("broken.wav")
        }
        if kind == "not audio" { try Data([0, 1, 2, 3]).write(to: source) }
        if kind == "empty" { try Data().write(to: source) }
        let saved = try await store.insert(HistoryEntry(rawText: "words", finalText: "words"), untrimmedAudioURL: source)
        let kept = try #require(try await store.audioFileURL(for: saved.id))
        #expect(kept.lastPathComponent == saved.audioFilename)
        #expect(try files() == [kept.lastPathComponent])
        #expect(try Data(contentsOf: kept) == Data(contentsOf: source))
    }

    @Test func aFLACThatCannotBeWrittenIsRefused() async throws {
        let source = try recording(20_000), missing = directory.appendingPathComponent("missing/take.flac")
        #expect(await LosslessAudio.write(source, to: missing) == false)
    }

    @Test func deletingWhileItIsMadeSmallerLeavesNothing() async throws {
        let store = try HistoryStore(directory: directory), source = try recording(400_000)
        for delay in 0..<12 {
            let id = try await store.insert(HistoryEntry(rawText: "words", finalText: "words"), untrimmedAudioURL: source).id
            let finished = Task { try? await store.audioFileURL(for: id) }
            try await Task.sleep(for: .milliseconds(delay * 2))
            try await store.delete(id: id)
            _ = await finished.value
            #expect(try files().isEmpty)
        }
    }

    @Test func aRelaunchKeepsOnlyTheRecordingHistoryNames() async throws {
        let store = try HistoryStore(directory: directory)
        let small = try await store.insert(HistoryEntry(rawText: "a", finalText: "a"), untrimmedAudioURL: try recording(20_000))
        let large = try await store.insert(HistoryEntry(rawText: "b", finalText: "b"), untrimmedAudioURL: try recording(100))
        let flac = try #require(try await store.audioFileURL(for: small.id)), wav = try #require(try await store.audioFileURL(for: large.id))
        #expect(flac.pathExtension == "flac" && wav.pathExtension == "wav")
        // As if killed after the swap, and before it.
        try Data([1]).write(to: flac.deletingPathExtension().appendingPathExtension("wav"))
        try Data([1]).write(to: wav.deletingPathExtension().appendingPathExtension("flac"))
        // Files no dictation names aren't this code's to judge.
        let strangers = ["stranger.flac", "stranger.wav", "alone.flac"]
        for name in strangers { try Data([1]).write(to: audio.appendingPathComponent(name)) }
        await store.removeSpareRecordings()
        #expect(try files() == ([flac.lastPathComponent, wav.lastPathComponent] + strangers).sorted())
        // Deleted before a relaunch could clear the WAV.
        try Data([1]).write(to: flac.deletingPathExtension().appendingPathExtension("wav"))
        try await store.delete(id: small.id)
        #expect(try files() == ([wav.lastPathComponent] + strangers).sorted())
    }
}

private extension HistoryStore {
    /// The total History counts for this dictation saved without a recording.
    func insertedSeconds(_ entry: HistoryEntry) throws -> Double {
        try insert(entry)
        try setStarred(true, id: entry.id)
        return try counts().totalSeconds
    }
}
