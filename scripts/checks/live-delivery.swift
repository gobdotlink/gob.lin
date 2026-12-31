import Darwin
import AppKit
import Foundation
import GoblinCore
@testable import GoblinApp
@testable import GoblinEngines

private actor DeliveryEngine: PCMSpeechEngine {
    nonisolated let identifier = SpeechModelCatalog.parakeet.id
    nonisolated let maximumWindowSamples = 240_000
    func prepare() async throws {}
    func unload() async {}
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult { .init(text: "") }
    func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult { .init(text: "delivered") }
}

private actor DeliveryStore: SpeechModelAcquiring {
    nonisolated let directory = URL(fileURLWithPath: "/unused-delivery-check")
    func ensureAvailable(progress: @escaping @Sendable (SpeechModelPreparationProgress) -> Void) async throws -> SpeechModelCacheUse { .cached }
    func removeCachedModel() async throws {}
}

@main
struct LiveDeliveryCheck {
    @MainActor static func main() async throws {
        let suite = "app.goblin.delivery-check." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let engine = DeliveryEngine()
        let models = SpeechModelService(engine: engine, store: DeliveryStore(), defaults: defaults)
        let lease = try models.beginSession()
        let active = ActiveDictation(session: DictationSession(target: nil), lease: lease,
            readiness: Task<any PCMSpeechEngine, Error> { engine })
        let frames = active.frames, live = active.live, handler = active.onEvent
        let consumer = Task.detached {
            var positions: [Int64] = []
            for await frame in frames {
                positions.append(frame.samplePosition)
                await live.append(frame.samples, at: frame.samplePosition)
            }
            return positions
        }
        let feeder = Task.detached {
            let id = UUID()
            for frame in 0..<200 {
                handler(.frame(.init(sessionID: id, samplePosition: Int64(frame * 160), samples: .init(repeating: 0.1, count: 160))))
                handler(.level(sessionID: id, rms: Double(frame)))
                try await Task.sleep(for: .milliseconds(2))
            }
            handler(.cancelled(sessionID: id))
        }
        // Deliberately block rendering longer than the old mixed queue's entire capacity.
        usleep(1_000_000)
        try await feeder.value
        let positions = await consumer.value
        precondition(positions == (0..<200).map { Int64($0 * 160) }, "UI stall dropped or reordered live audio")
        let needsRecovery = await live.requiresFinalRecovery
        precondition(!needsRecovery, "UI stall forced original-file recovery")
        var controlCount = 0
        for await event in active.events {
            guard case .cancelled = event else { preconditionFailure("Audio or meter leaked into control events") }
            controlCount += 1
        }
        precondition(controlCount == 1, "Terminal control event was lost")
        var meterValues: [Double] = []
        for await rms in active.levels { meterValues.append(rms) }
        precondition(meterValues == [199], "Meter retained a backlog instead of the latest snapshot")
        await live.cancel()
        models.endSession(lease)
        await models.shutdown()
        print("Live delivery passed: 200 ordered audio frames survive a one-second UI stall; meter coalesces and terminal events drain.")
        try await checkEmptyCleanupCompletion()
    }

    @MainActor private static func checkEmptyCleanupCompletion() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let suite = "app.goblin.empty-cleanup-check." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let model = AppModel(dataDirectory: directory, defaults: defaults, servicesEnabled: false)
        model.lastTranscript = "Previous transcript."
        await model.history.reload()
        let fixtures: [(TranscriptProcessingResult, String?)] = [
            (.init(rawText: "um uh erm", finalText: "", tone: .formal, polished: true), nil),
            (.init(rawText: "", finalText: "", tone: .formal, polished: false), DiagnosticFailure.noTranscriptAvailable.message),
            (.init(rawText: "uh", finalText: "", tone: .formal, polished: false, warning: .rewrite(.transport)), DiagnosticFailure.rewrite(.transport).message),
        ]
        for (result, expectedWarning) in fixtures {
            let audio = directory.appendingPathComponent(UUID().uuidString + ".wav")
            let syntheticBytes = Data([0x52, 0x49, 0x46, 0x46])
            try syntheticBytes.write(to: audio)
            let session = DictationSession(target: nil)
            try await model.finishDictation(result, model: "fixture", audioURL: audio, duration: 1,
                                            timings: DictationTimings(), session: session)
            let entry = model.history.entries.first { $0.id == session.id }
            precondition(entry?.rawText == result.rawText && entry?.finalText == "" && entry?.polished == result.polished,
                         "Empty cleanup lost the original History entry")
            precondition(entry?.processingWarning == expectedWarning, "Intentional empty cleanup became a dictation failure")
            precondition(model.lastTranscript == "Previous transcript." && model.insertion.outcome == .idle,
                         "Empty cleanup changed the previous transcript or attempted insertion")
            guard let savedAudio = try await model.history.store?.audioFileURL(for: session.id) else { preconditionFailure("Missing original audio") }
            let savedBytes = try Data(contentsOf: savedAudio)
            precondition(savedBytes == syntheticBytes, "Empty cleanup lost the original audio")
            precondition(session.audioOwnedByHistory && !FileManager.default.fileExists(atPath: audio.path), "Capture ownership was not transferred")
        }
        print("Empty cleanup completion passed: no insertion or failure; original text/audio retained; missing ASR and provider errors still warn.")
        try await checkCutOffDictation(model, directory: directory)
        try await checkCommandRecovery(model)
        await model.shutdown()
        precondition(model.unsavedCommandID == nil, "Quitting retained a command result")
    }

    /// A recording a crash left behind shows in History as a dictation to transcribe again, and nothing else happens.
    @MainActor private static func checkCutOffDictation(_ model: AppModel, directory: URL) async throws {
        let captures = directory.appendingPathComponent("Captures", isDirectory: true)
        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true)
        let taken = HistoryEntry(rawText: "", finalText: "", targetApplicationName: "Notes", createdAt: Date(timeIntervalSinceNow: 1))
        let left = captures.appendingPathComponent(UUID().uuidString + ".partial.wav"), note = [UInt8](try JSONEncoder().encode(taken))
        try Data(count: 44 + 64_000).write(to: left)
        precondition(setxattr(left.path, "app.goblin.dictation", note, note.count, 0, 0) == 0)
        await model.history.recoverDictations(in: captures, before: Date(timeIntervalSinceNow: 2))
        let entry = model.history.entries.first
        precondition(entry?.id == taken.id && entry?.createdAt == taken.createdAt && entry?.audioDuration == 2 && entry?.audioFilename != nil,
                     "A cut-off dictation didn't come back")
        precondition(entry?.processingWarning == "I quit before I finished this dictation, so I kept the recording.")
        precondition(model.lastTranscript == "Previous transcript." && model.insertion.outcome == .idle && model.history.pending.isEmpty)
        precondition(!FileManager.default.fileExists(atPath: left.path), "The recovered recording was left behind")
        print("Cut-off dictation recovery passed: listed once with its time, length, audio and warning; nothing pasted.")
    }

    @MainActor private static func checkCommandRecovery(_ model: AppModel) async throws {
        precondition(model.pasteboard.name != .general)
        let originalCount = model.pasteboard.changeCount
        let first = CommandResult(text: "Synthetic first result")
        let second = CommandResult(text: "Synthetic second result")
        await model.history.saveRetention(.init(maximumUnstarredCount: 0))
        guard let notice = await model.storeCommandResult(first), notice == .commandUnsaved(first.id) else {
            preconditionFailure("Zero retention lost the command result")
        }
        model.overlay.model.phase = notice
        model.overlay.hide()
        let items = model.statusMenu.flatMap { $0 }
        guard let staleCopy = items.first(where: { $0.title == "Copy Command Result" }) else {
            preconditionFailure("The copy action vanished with the overlay")
        }
        precondition(items.contains { $0.title == "Discard Command Result…" })
        precondition(!items.contains { $0.title.contains(first.text) || $0.subtitle?.contains(first.text) == true })

        model.keepUnsavedCommand(second)
        staleCopy.perform()
        model.overlay.model.perform(.copyCommand(first.id))
        model.discardCommandResult(first.id)
        precondition(model.unsavedCommandID == second.id && model.pasteboard.changeCount == originalCount,
                     "A stale action handled a different result")
        model.overlay.model.phase = .listening
        model.statusMenu.flatMap { $0 }.first { $0.title == "Copy Command Result" }?.perform()
        precondition(model.pasteboard.string(forType: .string) == second.text && model.unsavedCommandID == nil)
        precondition(model.overlay.model.phase == .listening && model.lastTranscript == "Previous transcript.",
                     "Command recovery changed a later recording or Paste Last")

        model.keepUnsavedCommand(first)
        model.discardCommandResult(first.id)
        precondition(model.unsavedCommandID == nil && model.pasteboard.string(forType: .string) == second.text)
        model.keepUnsavedCommand(first)
        model.overlay.model.perform(.copyCommand(first.id))
        precondition(model.pasteboard.string(forType: .string) == first.text && model.unsavedCommandID == nil)
        let commands = try await model.history.store?.commands()
        precondition(commands?.isEmpty == true, "Recovery wrote to History")
        model.keepUnsavedCommand(second)
        await model.history.saveRetention(.init())
        let saved = await model.storeCommandResult(first)
        precondition(saved == .commandSaved(first.id) && model.unsavedCommandID == second.id,
                     "A saved command displaced an unsaved result")
        print("Unsaved commands remain available after the overlay is hidden. Stale actions, explicit copy and discard passed.")

        let history = model.history
        guard let store = history.store else { preconditionFailure("Missing command store") }
        for index in 1...200 {
            _ = try await store.saveCommand(CommandResult(createdAt: first.createdAt.addingTimeInterval(Double(index)), text: "Row \(index)"))
        }
        history.section = .commands
        await history.reloadCommands(limit: 400)
        history.commandFocus = first.id
        await history.remoteChanged()
        precondition(history.commandFocus == first.id && history.commands.count == 201, "Refresh displaced an older selection")
        history.commandSearch = "Row"
        await history.reloadCommands()
        precondition(history.commands.count == 200 && history.commandFocus != first.id)
        await history.saveRetention(.init(maximumUnstarredCount: 1))
        history.requestCommand(first.id)
        await history.reloadCommands()
        precondition(history.commandFocus == nil && history.commandUnavailable && history.commands.count == 1,
                     "Opening an expired command selected another result")
    }
}
