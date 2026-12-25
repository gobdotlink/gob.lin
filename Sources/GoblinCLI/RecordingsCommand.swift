import Foundation
import GoblinCore
import GoblinEngines
import GoblinMeetings

/// `goblin recordings …`: the same import, transcript, pictures and summary as the app, without it. Output is JSON on
/// stdout; `--verbose` sends progress lines to stderr. The person's own library is only touched with `--root` left out
/// of `list` and `show`, which read: anything that writes needs a folder of its own.
enum RecordingsCommand {
    static let usage = """
    Usage: goblin recordings import <file or https link> --root <dir> [--one-voice] [--verbose]
           goblin recordings list [--root <dir>]
           goblin recordings show <id> [--markdown] [--root <dir>]
           goblin recordings summarize <id> --root <dir> [--tool codex|claude] [--notes-model <id>] [--thinking <level>]
             [--style concise|detailed] [--ask <text>] [--verbose]
      import transcribes on this Mac and keeps a video's telling pictures. import - takes the link from stdin, as in
      "pbpaste | goblin recordings import - --root <dir>", which keeps a signed link out of the process list.
      summarize sends the transcript and pictures to Codex or Claude Code.
    """

    static func needsSpeechModel(_ arguments: [String]) -> Bool { arguments.dropFirst().first == "import" }

    private struct Shown: Encodable {
        let recording: Recording
        let transcript: RecordingTranscript?
        let moments: [RecordingMoment]
        let summary: RecordingSummary?
    }

    private struct ImportFailed: LocalizedError { let errorDescription: String? }

    static func run(_ arguments: [String], engine: (any PCMSpeechEngine)? = nil, recognition: RecognitionOptions = .init()) async throws {
        var rest = Array(arguments.dropFirst())
        guard !rest.isEmpty else { throw CommandError.usage(usage) }
        let command = rest.removeFirst()
        func take(_ option: String) throws -> String? {
            guard let index = rest.firstIndex(of: option) else { return nil }
            guard index + 1 < rest.count, !rest[index + 1].hasPrefix("--") else { throw CommandError.usage("\(option) needs a value.") }
            defer { rest.removeSubrange(index...index + 1) }
            return rest[index + 1]
        }
        func flag(_ option: String) -> Bool {
            guard let index = rest.firstIndex(of: option) else { return false }
            rest.remove(at: index)
            return true
        }
        func one() throws -> String {
            guard rest.count == 1, !rest[0].hasPrefix("--") else { throw CommandError.usage(usage) }
            return rest[0]
        }
        let root = try take("--root").map { URL(fileURLWithPath: $0, isDirectory: true) }
        let store = RecordingStore(root: root ?? RecordingStore.defaultRoot)
        let verbose = flag("--verbose")
        let log: @Sendable (String) -> Void = { if verbose { FileHandle.standardError.write(Data(($0 + "\n").utf8)) } }
        let progress: @Sendable (RecordingProgress) -> Void = { step in
            guard step.state == .running else { return }
            log("\(step.stage.rawValue)" + (step.fraction.map { " \(Int($0 * 100))%" } ?? "") + (step.detail.map { " · \($0)" } ?? ""))
        }
        func shown(_ id: UUID) async throws -> Shown {
            Shown(recording: try await store.recording(id), transcript: await store.transcript(id), moments: await store.moments(id),
                  summary: await store.summary(id))
        }
        func id(_ text: String) throws -> UUID {
            guard let id = UUID(uuidString: text) else { throw RecordingError.notFound }
            return id
        }

        switch command {
        case "import":
            guard root != nil else { throw CommandError.usage("import needs --root, so it never writes into the app's own recordings.") }
            guard let engine else { throw RecordedAudioError.engineNotConfigured }
            let oneVoice = flag("--one-voice")
            let argument = try one()
            // A signed link can hold a secret, and every process on the Mac can read another's arguments.
            let text = argument == "-" ? readLine() ?? "" : argument
            let source: RecordingSource, title: String
            var link: RecordingLink?
            if argument == "-" || text.contains("://") {
                let parsed = try RecordingLink(text)
                link = parsed
                source = RecordingSource(name: parsed.site, link: parsed.saved)
                title = parsed.site
            } else {
                let url = URL(fileURLWithPath: text)
                source = RecordingSource(name: url.lastPathComponent, file: try RecordingStore.reference(url))
                title = url.deletingPathExtension().lastPathComponent
            }
            MeetingVocabulary.dictionary = { (try? DictionaryRepository.applicationDefault.load()) ?? [] }
            let recording = Recording(title: title, source: source)
            try await store.add(recording)
            let processor = RecordingProcessor(store: store, engine: engine, options: recognition,
                                               diarizer: oneVoice ? nil : MeetingPostProcessOptions.nemotron(preset: MeetingPostProcessOptions.defaultPreset),
                                               log: log)
            try await processor.run(recording.id, link: link, progress: progress)
            let result = try await shown(recording.id)
            try write(result)
            // The processor saves a stage's failure and returns. What was saved is printed; the command still fails.
            if let failed = [result.recording.download, result.recording.transcript, result.recording.pictures].first(where: { $0.status == .failed }) {
                throw ImportFailed(errorDescription: failed.message)
            }
        case "list":
            guard rest.isEmpty else { throw CommandError.usage(usage) }
            // The store takes a folder it can't read for an empty library, which only the default one can be.
            if let root { _ = try FileManager.default.contentsOfDirectory(atPath: root.path) }
            try write(await store.list())
        case "show":
            let markdown = flag("--markdown")
            let id = try id(try one())
            if markdown { FileHandle.standardOutput.write(Data((try await store.markdown(id) + "\n").utf8)) } else { try write(try await shown(id)) }
        case "summarize":
            guard root != nil else { throw CommandError.usage("summarize needs --root, so it never writes into the app's own recordings.") }
            let name = try take("--tool") ?? "claude"
            guard let tool = NotesTool.allCases.first(where: { $0.rawValue == name || $0.command == name }) else {
                throw CommandError.usage("--tool takes codex or claude")
            }
            guard let style = NotesStyle(rawValue: try take("--style") ?? NotesStyle.concise.rawValue) else {
                throw CommandError.usage("--style takes concise or detailed")
            }
            let settings = NotesSettings(tool: tool, model: try take("--notes-model"), effort: try take("--thinking"), style: style, ask: try take("--ask"))
            let id = try id(try one())
            guard let install = await NotesTools.find(tool) else { throw MeetingNotesError.notInstalled(tool) }
            guard install.signedIn else { throw MeetingNotesError.signedOut(tool) }
            let vocabulary = ((try? DictionaryRepository.applicationDefault.load()) ?? []).map(\.spelling)
            let summary = try await RecordingSummaryWriter.write(id, in: store, settings: settings, vocabulary: vocabulary, runner: NotesTools.runner(install),
                                                                 progress: progress, log: log)
            try await store.update(id) { $0.summary = RecordingWork(.done) }
            try write(summary)
        default:
            throw CommandError.usage(usage)
        }
    }

    private static func write(_ value: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try FileHandle.standardOutput.write(contentsOf: try encoder.encode(value) + Data([0x0A]))
    }
}
