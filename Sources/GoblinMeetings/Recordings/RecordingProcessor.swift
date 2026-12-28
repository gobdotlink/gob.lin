import Foundation
import GoblinEngines

/// Takes one recording through its waiting stages: fetch it, then transcribe it and find its key pictures side by side.
/// Each stage saves its own result, and one that fails leaves the others' results and work alone. The app runs it for
/// several recordings at once, which wait for each other only at the same stage; the CLI for one.
public struct RecordingProcessor: Sendable {
    public let store: RecordingStore
    /// Yields to dictation by itself (`MeetingSpeechEngine`).
    let engine: any PCMSpeechEngine
    let options: RecognitionOptions
    /// Tells voices apart; nil leaves every line to one voice.
    let diarizer: MeetingDiarizer?
    let log: @Sendable (String) -> Void
    private let lanes = RecordingLanes()
    /// Voiceprints aren't a stage of their own, so they take turns here, as the transcripts they're made from do.
    let voiceprints = RecordingLanes()
    #if os(macOS)
    /// Asked before each transcript: the other speech model, while the person has it chosen, instead of `engine`.
    public var cohere: @Sendable () async throws -> CohereTranscriber? = { nil }
    #endif

    public init(store: RecordingStore, engine: any PCMSpeechEngine, options: RecognitionOptions = .init(), diarizer: MeetingDiarizer?,
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.store = store
        self.engine = engine
        self.options = options
        self.diarizer = diarizer
        self.log = log
    }

    /// Runs what's waiting. `link` is the address as pasted, when it's still in memory. A cancelled job leaves the
    /// stage it was in `running` and the ones after it `waiting`: only the caller knows whether that's a stop or a quit.
    public func run(_ id: UUID, link: RecordingLink? = nil, pause: @escaping RecordingPause = { try Task.checkCancellation() },
                    progress: @escaping @Sendable (RecordingProgress) -> Void = { _ in }) async throws {
        defer { try? FileManager.default.removeItem(at: store.scratch(id)) }
        let run: @Sendable (RecordingStage) async throws -> Void = { try await step($0, id, link: link, pause: pause, progress: progress) }
        let isNew = try await store.recording(id).isUnfinished
        try await run(.download)
        // Neither needs the other: one is the sound, one is the picture.
        async let transcript: Void = {
            try await run(.transcript)
            try await makeVoiceprints(id, ahead: isNew, pause: pause)
        }()
        async let pictures: Void = run(.pictures)
        _ = try await (transcript, pictures)
    }

    /// After the transcript is saved and done, so whatever goes wrong here costs the voiceprints and never the words. A
    /// recording without them gets another try the next time it's opened. One recording at a time: each holds its whole
    /// sound in memory, and decoding blocks its thread, so one for every core would leave none for the decoder and stop
    /// them all for good. New work goes `ahead` of recordings that were only opened: it isn't ready until this is done.
    private func makeVoiceprints(_ id: UUID, ahead: Bool, pause: @escaping RecordingPause) async throws {
        if !voiceprints.enter(.transcript) {
            // One that needs none doesn't wait behind those that do.
            guard await store.needsVoiceprints(id) else { return }
            try await voiceprints.wait(.transcript, ahead: ahead)
        }
        defer { voiceprints.leave(.transcript) }
        do { try await RecordingVoiceprints.make(id, in: store, pause: pause) } catch where !(error is CancellationError || Task.isCancelled) {
            log("voices: \(type(of: error))")
        }
    }

    /// One stage, when it's waiting: its turn, its work, and how that ended, saved.
    private func step(_ stage: RecordingStage, _ id: UUID, link: RecordingLink?, pause: @escaping RecordingPause,
                      progress: @escaping @Sendable (RecordingProgress) -> Void) async throws {
        guard try await store.recording(id)[stage].status == .waiting else { return }
        if !lanes.enter(stage) {
            progress(RecordingProgress(stage: stage, state: .waiting))
            try await lanes.wait(stage)
        }
        defer { lanes.leave(stage) }
        try await store.update(id) { $0[stage] = RecordingWork(.running) }
        progress(RecordingProgress(stage: stage))
        // A folder each, since two stages can be at it.
        let scratch = store.scratch(id).appendingPathComponent(stage.rawValue, isDirectory: true)
        do {
            try? FileManager.default.removeItem(at: scratch)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            try await pause()
            let result = try await perform(stage, id, link: link, scratch: scratch, pause: pause, progress: progress)
            try Task.checkCancellation()
            try await store.update(id) { $0[stage] = result }
        } catch where error is CancellationError || Task.isCancelled {
            throw CancellationError()
        } catch RecordingError.notFound {
            throw RecordingError.notFound
        } catch {
            log("\(stage.rawValue) failed: \(type(of: error))")
            let message = (error as? CocoaError)?.code == .fileWriteOutOfSpace ? RecordingError.noSpace.localizedDescription : error.localizedDescription
            let failureCode = stage == .summary ? nil : RecordingFailureCode.classify(error, stage: stage)
            try await store.update(id) { recording in
                recording[stage] = RecordingWork(.failed, message: message, failureCode: failureCode)
                // Nothing after a failed fetch can run, and it runs again with it.
                if stage == .download {
                    for later in [RecordingStage.transcript, .pictures] where recording[later].status == .waiting { recording[later] = RecordingWork(.cancelled) }
                }
            }
        }
        progress(RecordingProgress(stage: stage, state: .ended))
    }

    private func perform(_ stage: RecordingStage, _ id: UUID, link: RecordingLink?, scratch: URL, pause: @escaping RecordingPause,
                         progress: @escaping @Sendable (RecordingProgress) -> Void) async throws -> RecordingWork {
        let report: @Sendable (Double?) -> Void = { progress(RecordingProgress(stage: stage, fraction: $0)) }
        switch stage {
        case .download:
            guard let source = try await store.recording(id).source.link else { return RecordingWork(.done) }
            guard let link = try link ?? RecordingLink(saved: source) else { throw RecordingError.freshLinkNeeded }
            let fetched = try await RecordingDownloader.fetch(link, into: scratch, progress: progress, log: log)
            try await keep(fetched, for: id)
            return RecordingWork(.done)

        case .transcript:
            let (url, facts) = try await open(id)
            guard facts.hasAudio else { return RecordingWork(.skipped, message: "It has no sound.") }
            let transcript = try await transcribe(url, facts: facts, pause: pause, progress: progress)
            try Task.checkCancellation()
            try await store.save(transcript, for: id)
            return transcript.turns.isEmpty ? RecordingWork(.skipped, message: transcript.missingNote ?? "Nobody said anything I could make out.") : RecordingWork(.done)

        case .pictures:
            let (url, facts) = try await open(id)
            guard facts.hasVideo else { return RecordingWork(.skipped, message: "It has no picture.") }
            let found = try await RecordingPictures.scan(url, facts: facts, into: scratch, pause: pause, progress: report, log: log)
            try Task.checkCancellation()
            try await store.replaceMoments(found, imagesIn: scratch, for: id)
            return RecordingWork(.done)

        case .summary:
            return RecordingWork(.none)
        }
    }

    private func transcribe(_ url: URL, facts: RecordingMediaFacts, pause: @escaping RecordingPause,
                            progress: @escaping @Sendable (RecordingProgress) -> Void) async throws -> RecordingTranscript {
        #if os(macOS)
        if let cohere = try await cohere() {
            return try await RecordingTranscriber.transcribe(url, facts: facts, cohere: cohere, diarizer: diarizer, pause: pause, progress: progress, log: log)
        }
        #endif
        return try await RecordingTranscriber.transcribe(url, facts: facts, engine: engine, options: options, diarizer: diarizer,
                                                         pause: pause, progress: progress, log: log)
    }

    /// Makes fetched media the recording's own. Everything that can refuse it comes first, and the stage is done in the
    /// same save as the file, so a quit never leaves media that has to be fetched again.
    func keep(_ fetched: RecordingDownloader.Fetched, for id: UUID) async throws {
        // A page or a broken file never becomes a recording.
        let facts = try await RecordingMedia.inspect(fetched.file)
        // A site can misstate both duration and resolution. Never keep a video over either limit.
        if let cap = fetched.maximumShortSide, facts.hasVideo,
           !(1...min(cap, RecordingDownloader.automaticShortSide(facts.duration, slack: 1))).contains(min(facts.height, facts.width)) {
            throw RecordingError.download("That video is larger than I fetch for another app, so I didn't keep it. To add it yourself, paste its link in Recordings.", code: .exceedsLimit)
        }
        // Fetched again, it has to fit the times saved from it before. Another encoding of it can differ a little in length.
        let before = try await store.evidence(id), hasTimes = before.transcript?.turns.isEmpty == false || !before.moments.isEmpty
        if hasTimes, let known = before.recording.media,
           abs(known.duration - facts.duration) > 2 || (known.hasAudio && !facts.hasAudio) || (known.hasVideo && !facts.hasVideo) {
            throw RecordingError.download("What's at that link now doesn't match this recording, so I kept what I had. "
                + "To keep both versions, add the new one as a file or use a different link.", code: .unsupportedMedia)
        }
        let name = "media." + (fetched.file.pathExtension.isEmpty ? "mp4" : fetched.file.pathExtension)
        let kept = store.directory(id).appendingPathComponent(name)
        try Task.checkCancellation()
        try? FileManager.default.removeItem(at: kept)
        try FileManager.default.moveItem(at: fetched.file, to: kept)
        try await store.update(id) { recording in
            recording.source.link?.mediaFile = name
            recording.source.link?.fetchedAt = Date()
            if let channel = fetched.channel { recording.source.link?.channel = channel }
            recording.media = facts
            if let chapters = fetched.chapters, !chapters.isEmpty { recording.chapters = chapters }
            if let title = fetched.title, !title.isEmpty, !recording.titled { recording.title = title }
            recording.download = RecordingWork(.done)
        }
    }

    /// The media and what it holds, read once and kept.
    private func open(_ id: UUID) async throws -> (URL, RecordingMediaFacts) {
        let url = try await store.mediaURL(id)
        if let facts = try await store.recording(id).media { return (url, facts) }
        let facts = try await RecordingMedia.inspect(url)
        try await store.update(id) { $0.media = facts }
        return (url, facts)
    }
}
