#if os(macOS)
import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import GoblinMeetings

/// A program that speaks the transcriber's protocol, as a shell script. `$sound` is how many samples it was given.
private func program(in directory: URL, _ body: String) throws -> URL {
    let url = directory.appendingPathComponent("transcriber")
    try Data("""
    #!/bin/sh
    say() { printf '%s\\n' "$1"; }
    \(body)
    """.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
}

private let listen = "sound=$(( $(wc -c) / 4 ))"
private let hello = #"say '{"event":"part","start":0,"end":2,"missing":false,"words":[{"text":"Hello,","start":0.4,"end":0.8},{"text":" world.","start":0.8,"end":1.2}]}'"#

private func recording(in directory: URL, seconds: Double) throws -> URL {
    let url = directory.appendingPathComponent("sound.wav")
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: MeetingAudio.sampleRate, channels: 1, interleaved: false)!
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(seconds * MeetingAudio.sampleRate)))
    buffer.frameLength = buffer.frameCapacity
    for index in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][index] = 0.2 * sin(Float(index) / 12) }
    try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    return url
}

private func transcribe(_ url: URL, with cohere: CohereTranscriber, diarizer: MeetingDiarizer? = nil, pause: @escaping RecordingPause = {},
                        progress: @escaping @Sendable (RecordingProgress) -> Void = { _ in }) async throws -> RecordingTranscript {
    try await RecordingTranscriber.transcribe(url, facts: RecordingMedia.inspect(url), cohere: cohere, diarizer: diarizer, pause: pause,
                                              progress: progress, log: { _ in })
}

private func bench(_ body: String, neural: Bool = false, patience: TimeInterval = 20, seconds: Double = 60) throws -> (CohereTranscriber, URL, URL) {
    let directory = try Fixtures.temporaryDirectory()
    var cohere = CohereTranscriber(identifier: "cohere-transcribe-2", executable: try program(in: directory, body), model: directory, neural: neural ? directory : nil, settings: "s")
    cohere.patience = patience
    return (cohere, try recording(in: directory, seconds: seconds), directory)
}

@Test func transcriptsLeaveNoPipesOpen() async throws {
    let (cohere, url, directory) = try bench("\(listen)\n\(hello)\nsay '{\"event\":\"done\",\"seconds\":1,\"missing\":0}'", seconds: 1)
    defer { try? FileManager.default.removeItem(at: directory) }
    let before = Fixtures.openPipes()
    for _ in 0..<20 { _ = try await transcribe(url, with: cohere) }
    // They used to leave two each. Whatever else runs may have a few of its own.
    #expect(Fixtures.openPipes() < before + 20)
}

@Test func theOtherModelHearsAllOfItAndItsWordTimesTellTheVoicesApart() async throws {
    let (cohere, url, directory) = try bench("""
    \(listen)
    [ "$sound" = 960000 ] || exit 3
    \(hello)
    say '{"event":"progress","seconds":30}'
    say '{"event":"part","start":30,"end":60,"missing":false,"words":[{"text":" Goodbye.","start":31,"end":32}]}'
    say '{"event":"done","seconds":60,"missing":0}'
    """)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fractions = Mutex<[Double]>([])
    let transcript = try await transcribe(url, with: cohere, diarizer: { _, _ in
        DiarizationResult(spans: [DiarizedSpan(speaker: 0, start: 0, end: 10), DiarizedSpan(speaker: 1, start: 30, end: 40)])
    }, progress: { step in if let fraction = step.fraction { fractions.withLock { $0.append(fraction) } } })
    #expect(transcript.engine == "cohere-transcribe-2" && transcript.hasWordTimes)
    #expect(transcript.turns.map(\.text) == ["Hello, world.", "Goodbye."])
    #expect(transcript.turns.map(\.speaker) == ["Speaker 1", "Speaker 2"])
    #expect(transcript.turns.map(\.start) == [0.4, 31])
    #expect(transcript.missingNote == nil && transcript.speakersNote == nil)
    #expect(fractions.withLock { $0 } == [0.5])
}

@Test(arguments: [(2.0, "a few words"), (40.0, "14 languages")]) func lostWordsAreSaid(missing: Double, says: String) async throws {
    let (cohere, url, directory) = try bench("""
    \(listen)
    \(hello)
    say '{"event":"done","seconds":60,"missing":\(missing)}'
    """)
    defer { try? FileManager.default.removeItem(at: directory) }
    #expect(try await transcribe(url, with: cohere).missingNote?.contains(says) == true)
}

@Test func lossIsReportedEvenWhenNoWordsSurvive() async throws {
    let (cohere, url, directory) = try bench("""
    \(listen)
    say '{"event":"done","seconds":60,"missing":2}'
    """)
    defer { try? FileManager.default.removeItem(at: directory) }
    let result = try await transcribe(url, with: cohere)
    #expect(result.turns.isEmpty && result.missingNote?.contains("14 languages") == true)
}

/// Part of a transcript must never pass for all of it.
@Test(arguments: [
    "\(listen); \(hello)",
    "\(hello); exit 1",
    "exit 0",
    "\(listen); \(hello); say '{\"event\":\"error\",\"code\":\"engine\",\"message\":\"no\"}'; exit 1",
    "\(listen); say '{\"event\":\"part\",\"words\":[{\"text\":\"half'; say '{\"event\":\"part\",\"words\":7}'; say '{\"event\":\"done\",\"seconds\":60,\"missing\":0}'",
]) func onlyDoneIsDone(body: String) async throws {
    let (cohere, url, directory) = try bench(body)
    defer { try? FileManager.default.removeItem(at: directory) }
    await #expect(throws: CohereTranscriber.Failure.self) { try await transcribe(url, with: cohere) }
}

@Test func aNeuralEngineThatFailsLeavesItToTheGPU() async throws {
    let (cohere, url, directory) = try bench("""
    \(hello)
    case "$*" in *--neural*) touch "$0.tried"; exit 1;; esac
    test -e "$0.tried" || exit 2
    \(listen)
    say '{"event":"done","seconds":60,"missing":0}'
    """, neural: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    // From the start again, so nothing the first try heard is there twice.
    #expect(try await transcribe(url, with: cohere).turns.map(\.text) == ["Hello, world."])
}

@Test func oneThatHangsIsStopped() async throws {
    // It takes nothing, so writing to it blocks; and it takes everything, and never answers.
    for body in ["sleep 60", "\(listen); sleep 60"] {
        let (cohere, url, directory) = try bench(body, patience: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        let started = ContinuousClock.now
        await #expect(throws: CohereTranscriber.Failure.self) { try await transcribe(url, with: cohere) }
        #expect(started.duration(to: .now) < .seconds(15))
    }
}

@Test func helperHasExitedWhenTimeoutIsReported() async throws {
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("pid")
    let helper = try program(in: directory, #"trap '' TERM; echo $$ > "$1"; exec /bin/sleep 60"#)
    do {
        _ = try await ToolProcess.run(helper, [file.path], environment: [:], timeout: 1, waitOnTimeout: true)
        Issue.record("The helper should time out")
    } catch ToolProcess.Failure.timedOut {}
    let pid = try #require(pid_t(String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
    #expect(kill(pid, 0) != 0)
}

@Test func stoppingEndsTheProgramAtOnce() async throws {
    let (cohere, url, directory) = try bench("echo $$ > \"$(dirname \"$0\")/pid\"; sleep 60")
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("pid")
    let work = Task { try await transcribe(url, with: cohere) }
    var pid: pid_t?
    for _ in 0..<500 where pid == nil {
        try await Task.sleep(for: .milliseconds(20))
        pid = (try? String(contentsOf: file, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
    let started = ContinuousClock.now
    work.cancel()
    await #expect(throws: CancellationError.self) { try await work.value }
    #expect(started.duration(to: .now) < .seconds(10))
    let running = try #require(pid)
    #expect(kill(running, 0) != 0)
}

@Test func whatAnUnfinishedCompileLeavesIsCleared() async throws {
    let (plain, url, directory) = try bench("""
    \(listen)
    for one in "$$" "$PPID"; do mkdir -p "$HOME/Library/Caches/$(basename "$0")/25A1/x.tmp.${one}_7.bundle/inside"; done
    mkdir "$HOME/Library/Caches/$(basename "$0")/25A1/x.bundle"
    \(hello)
    say '{"event":"done","seconds":60,"missing":0}'
    """)
    // The folder is named after the program, so one of its own.
    let executable = directory.appendingPathComponent("transcriber-\(UUID().uuidString)"), cache = CohereTranscriber.cache(of: executable)
    try FileManager.default.moveItem(at: plain.executable, to: executable)
    defer { for used in [directory, cache] { try? FileManager.default.removeItem(at: used) } }
    _ = try await transcribe(url, with: CohereTranscriber(identifier: "cohere-transcribe-2", executable: executable, model: directory, neural: nil))
    func left() -> Set<String> { Set((try? FileManager.default.contentsOfDirectory(atPath: cache.appendingPathComponent("25A1").path)) ?? []) }
    // Finished ones stay, and so do those of a program that still runs: here, this one.
    #expect(left() == ["x.bundle", "x.tmp.\(getpid())_7.bundle"])
}

@Test func itIsFedOnlyWhileNothingElseComesFirst() async throws {
    let (cohere, url, directory) = try bench("\(listen); \(hello); say '{\"event\":\"done\",\"seconds\":60,\"missing\":0}'")
    defer { try? FileManager.default.removeItem(at: directory) }
    let asked = Mutex(0)
    _ = try await transcribe(url, with: cohere, pause: { asked.withLock { $0 += 1 } })
    // About once for each half second of sound.
    #expect(asked.withLock { $0 } > 20)
    await #expect(throws: CancellationError.self) { try await transcribe(url, with: cohere, pause: { throw CancellationError() }) }
}

@Test func charactersWrittenWithoutSpacesStayTogether() throws {
    func words(_ texts: [(String, Double)]) -> [String] {
        CohereTranscriber.segment(texts.map { CohereTranscriber.Word(text: $0.0, start: $0.1, end: $0.1 + 0.2) })?.words.map(\.text) ?? []
    }
    #expect(words([("你", 0), ("好", 0.2), ("。", 0.4), ("再", 0.6), ("见", 0.8)]) == ["你好。", "再见"])
    // A pause can hide another voice.
    #expect(words([("は", 0), ("い", 0.2), ("え", 3)]) == ["はい", "え"])
    #expect(words([("用", 0), (" iPhone", 0.2), (" 拍", 0.6), ("照", 0.8)]) == ["用", "iPhone", "拍照"])
    #expect(words([("Hello,", 0), (" world.", 0.2), (" ", 0.4)]) == ["Hello,", "world."])
    #expect(CohereTranscriber.segment([]) == nil)
}

@Test func gettingReadyFallsBackToTheGPUAndReadsWhatItFound() async throws {
    func prepared(_ body: String) async throws -> CohereTranscriber.Prepared {
        let (cohere, _, directory) = try bench(body, neural: true, seconds: 1)
        defer { try? FileManager.default.removeItem(at: directory) }
        return try await cohere.prepare()
    }
    let both = #"say '{"event":"prepared","settings":"x","gpu_speed":92.0,"both_speed":260.0}'"#
    let alone = #"say '{"event":"prepared","settings":"y","gpu_speed":92.0,"both_speed":null}'"#
    #expect(try await prepared(both) == .init(settings: "x", usesNeuralEngine: true))
    #expect(try await prepared(alone) == .init(settings: "y", usesNeuralEngine: false))
    #expect(try await prepared("case \"$*\" in *--neural*) kill -9 $$;; esac; \(alone)") == .init(settings: "y", usesNeuralEngine: false))
    await #expect(throws: CohereTranscriber.Failure.self) { try await prepared("exit 1") }
}
#endif
