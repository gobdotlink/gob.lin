import Foundation
import Testing
@testable import GoblinEngines

/// Programs that stand in for the one that runs the model.
private func program(_ script: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("speech-helper-\(UUID().uuidString)")
    try "#!/bin/bash\n\(script)\n".write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
}

private struct Asked: Encodable { let samples: Int }
/// Reads a request and its two samples.
private let hear = "read -r line; head -c 8 >/dev/null"
private let ready = #"echo '{"event":"loading"}'; echo '{"event":"ready"}'"#

@Test func aSpeechHelperAnswersOneRequestAfterAnother() async throws {
    let program = try program(ready + "\nfor n in 1 2; do \(hear); echo \"{\\\"event\\\":\\\"heard\\\",\\\"n\\\":$n}\"; done; cat >/dev/null")
    defer { try? FileManager.default.removeItem(at: program) }
    let helper = try await SpeechHelper.start(program, [])
    for n in 1...2 {
        let answer = try await helper.ask(Asked(samples: 2), [0, 0], patience: 20)
        #expect(String(decoding: answer, as: UTF8.self) == #"{"event":"heard","n":\#(n)}"#)
    }
    #expect(helper.isRunning)
    await helper.stop()
    #expect(!helper.isRunning)
}

@Test func aSpeechHelperThatRefusesARequestGoesOn() async throws {
    let program = try program(ready + "\n\(hear); echo '{\"event\":\"error\",\"message\":\"too long\"}'; \(hear); echo '{\"event\":\"heard\"}'; cat >/dev/null")
    defer { try? FileManager.default.removeItem(at: program) }
    let helper = try await SpeechHelper.start(program, [])
    await #expect { try await helper.ask(Asked(samples: 2), [0, 0], patience: 20) } throws: {
        if case SpeechHelper.Failure.refused("too long") = $0 { true } else { false }
    }
    _ = try await helper.ask(Asked(samples: 2), [0, 0], patience: 20)
    await helper.stop()
}

@Test(arguments: ["exit 1", "exec sleep 60", "echo nonsense; exec sleep 60"])
func aSpeechHelperThatEndsHangsOrRamblesIsGone(instead: String) async throws {
    let program = try program(ready + "\n\(hear); \(instead)")
    defer { try? FileManager.default.removeItem(at: program) }
    let helper = try await SpeechHelper.start(program, []), start = ContinuousClock.now
    // Only the one that hangs is stopped for being late.
    await #expect { try await helper.ask(Asked(samples: 2), [0, 0], patience: instead == "exec sleep 60" ? 1 : 50) } throws: {
        if case SpeechHelper.Failure.gone = $0 { true } else { false }
    }
    // Asking one that has ended is an error too, not the end of gob.lin.
    await #expect(throws: SpeechHelper.Failure.self) { try await helper.ask(Asked(samples: 2), [0, 0], patience: 1) }
    await helper.stop()
    #expect(start.duration(to: .now) < .seconds(30))
}

@Test func aSpeechHelperThatIsntWantedAnyMoreStopsLoading() async throws {
    let program = try program("exec sleep 60")
    defer { try? FileManager.default.removeItem(at: program) }
    let start = Task { try await SpeechHelper.start(program, []) }, began = ContinuousClock.now
    try await Task.sleep(for: .milliseconds(200))
    start.cancel()
    await #expect(throws: CancellationError.self) { try await start.value }
    #expect(began.duration(to: .now) < .seconds(30))
}

@Test func aBuildWithoutTheSpeechHelperSaysSoBeforeItDownloads() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = PinnedSpeechModelStore(model: SpeechModelCatalog.cohereNano, directory: folder.appendingPathComponent(SpeechModelCatalog.cohereNano.cacheFolder),
                                       program: folder.appendingPathComponent("missing"))
    await #expect { try await store.ensureAvailable { _ in } } throws: {
        if case SpeechRuntimeError.notIncluded = $0 { true } else { false }
    }
    #expect(!FileManager.default.fileExists(atPath: folder.path))
}
