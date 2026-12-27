#if os(macOS)
import Foundation
import Synchronization
import Testing
@testable import GoblinMeetings

/// A minute of a recording, and a program that speaks the transcriber's protocol and leaves files in `$here`.
private struct Bench {
    let directory: URL, cohere: CohereTranscriber
    private let url: URL

    init(_ script: String, neural: Bool = false) throws {
        directory = try Fixtures.temporaryDirectory()
        url = directory.appendingPathComponent("sound.wav")
        try Fixtures.writeSilence(seconds: 60, to: url)
        let program = directory.appendingPathComponent("transcriber")
        try Data("#!/bin/sh\nhere=$(dirname \"$0\")\n\(script)\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        var cohere = CohereTranscriber(identifier: "cohere-transcribe-2", executable: program, model: directory, neural: neural ? directory : nil)
        cohere.patience = 20
        self.cohere = cohere
    }

    func has(_ name: String) -> Bool { FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) }
    func leave(_ name: String) { FileManager.default.createFile(atPath: directory.appendingPathComponent(name).path, contents: nil) }
    func wait(for name: String) async throws { while !has(name) { try await Task.sleep(for: .milliseconds(10)) } }

    func transcribe(together: Bool = true, diarizer: @escaping MeetingDiarizer) async throws -> RecordingTranscript {
        try await RecordingTranscriber.transcribe(url, facts: RecordingMedia.inspect(url), cohere: cohere, diarizer: diarizer, together: together,
                                                  pause: { try Task.checkCancellation() }, progress: { _ in }, log: { _ in })
    }
}

private let words = """
cat > /dev/null
echo '{"event":"part","words":[{"text":"Hello.","start":1,"end":2},{"text":" Goodbye.","start":31,"end":32}]}'
echo '{"event":"done","seconds":60,"missing":0}'
"""
private let twoVoices = DiarizationResult(spans: [DiarizedSpan(speaker: 0, start: 0, end: 10), DiarizedSpan(speaker: 1, start: 30, end: 40)])

@Test(.timeLimit(.minutes(1)), arguments: [true, false]) func voicesAreToldApartBesideTheWordsWhereThereIsRoom(together: Bool) async throws {
    // Beside each other, the words end only once the voices have begun. One after the other, the words have ended by then.
    let bench = try Bench(together ? "while [ ! -e \"$here/voices\" ]; do sleep 0.05; done\n\(words)" : "\(words)\ntouch \"$here/words\"")
    defer { try? FileManager.default.removeItem(at: bench.directory) }
    let transcript = try await bench.transcribe(together: together) { samples, _ in
        #expect(samples.count == 960_000)
        if together { bench.leave("voices") } else { #expect(bench.has("words")) }
        return twoVoices
    }
    #expect(transcript.turns.map(\.text) == ["Hello.", "Goodbye."])
    #expect(transcript.turns.map(\.speaker) == ["Speaker 1", "Speaker 2"])
    #expect(transcript.speakersNote == nil)
}

@Test func voicesThatFailBesideTheWordsNeverCostThem() async throws {
    let bench = try Bench(words)
    defer { try? FileManager.default.removeItem(at: bench.directory) }
    struct Broken: Error {}
    let transcript = try await bench.transcribe { _, _ in throw Broken() }
    #expect(transcript.turns.map(\.text) == ["Hello. Goodbye."])
    #expect(transcript.speakersNote != nil)
}

/// Without words to give to anyone, nobody waits for the voices: words that failed, and a recording in which nobody spoke.
@Test(.timeLimit(.minutes(1)), arguments: ["exit 1", "cat > /dev/null; echo '{\"event\":\"done\",\"seconds\":60,\"missing\":0}'"])
func withoutWordsTheVoicesStop(ending: String) async throws {
    let bench = try Bench("while [ ! -e \"$here/voices\" ]; do sleep 0.05; done\n\(ending)")
    defer { try? FileManager.default.removeItem(at: bench.directory) }
    let stopped = Mutex(false)
    let voices: MeetingDiarizer = { _, _ in
        bench.leave("voices")
        do { try await Task.sleep(for: .seconds(600)) } catch { stopped.withLock { $0 = true }; throw error }
        return twoVoices
    }
    if ending == "exit 1" {
        await #expect(throws: CohereTranscriber.Failure.self) { try await bench.transcribe(diarizer: voices) }
    } else {
        let transcript = try await bench.transcribe(diarizer: voices)
        #expect(transcript.turns.isEmpty && transcript.speakersNote == nil)
    }
    #expect(stopped.withLock { $0 })
}

@Test(.timeLimit(.minutes(1))) func stoppingEndsTheWordsAndTheVoices() async throws {
    let bench = try Bench("echo $$ > \"$here/pid\"; touch \"$here/words\"; sleep 600")
    defer { try? FileManager.default.removeItem(at: bench.directory) }
    let work = Task {
        try await bench.transcribe { _, _ in
            bench.leave("voices")
            try await Task.sleep(for: .seconds(600))
            return twoVoices
        }
    }
    for name in ["words", "voices"] { try await bench.wait(for: name) }
    work.cancel()
    await #expect(throws: CancellationError.self) { try await work.value }
    let text = try String(contentsOf: bench.directory.appendingPathComponent("pid"), encoding: .utf8)
    let pid = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    #expect(kill(pid, 0) != 0)
}

@Test func aSecondTryAtTheWordsHearsTheVoicesOnce() async throws {
    let bench = try Bench("case \"$*\" in *--neural*) touch \"$here/tried\"; exit 1;; esac\ntest -e \"$here/tried\" || exit 2\n\(words)", neural: true)
    defer { try? FileManager.default.removeItem(at: bench.directory) }
    let heard = Mutex(0)
    let transcript = try await bench.transcribe { _, _ in heard.withLock { $0 += 1 }; return twoVoices }
    #expect(heard.withLock { $0 } == 1)
    #expect(transcript.turns.map(\.speaker) == ["Speaker 1", "Speaker 2"])
}
#endif
