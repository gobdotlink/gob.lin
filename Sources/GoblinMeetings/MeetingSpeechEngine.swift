import Foundation
import GoblinEngines
import os

/// The meeting's speech model. When dictation runs on a Parakeet that knows the meeting's languages, it is
/// dictation's own loaded engine, so there is one copy in memory; otherwise a Parakeet v3 the meeting loads for itself and unloads when it ends. It holds no lease
/// on dictation's model: the model can still be switched or unloaded mid-meeting, so it is looked up again for every
/// chunk. Every decode waits its turn behind dictation through `SpeechPriorityGate`.
public actor MeetingSpeechEngine: PCMSpeechEngine {
    public nonisolated let identifier = SpeechModelCatalog.parakeet.id
    public nonisolated let maximumWindowSamples = 240_000
    private let gate: SpeechPriorityGate
    private let dictationEngine: @Sendable () async throws -> (any PCMSpeechEngine)?
    private let onSource: @Sendable (String) -> Void
    private let onDownload: @Sendable (Double?) -> Void
    private let shouldYield: @Sendable () async -> Bool
    private var own: SpeechModelRuntime?
    private var ownReady: Task<Void, any Error>?
    private var source: String?

    /// `dictationEngine` answers with dictation's loaded engine, or nil when dictation's model can't serve a meeting.
    /// `onSource` hears which model the transcript uses, each time that changes. `onDownload` hears how far the
    /// meeting's own Parakeet has downloaded (0...1) the first time it's needed, then nil once it's done or failed;
    /// it's never called when the model is already on this Mac.
    public init(gate: SpeechPriorityGate, dictationEngine: @escaping @Sendable () async throws -> (any PCMSpeechEngine)?,
         shouldYield: @escaping @Sendable () async -> Bool = { false },
         onSource: @escaping @Sendable (String) -> Void = { _ in }, onDownload: @escaping @Sendable (Double?) -> Void = { _ in }) {
        self.gate = gate
        self.shouldYield = shouldYield
        self.dictationEngine = dictationEngine
        self.onSource = onSource
        self.onDownload = onDownload
    }

    /// The options the meeting's Parakeet takes for dictation's language; one it doesn't know falls back to detection.
    public static func recognition(language: String) -> RecognitionOptions {
        SpeechModelCatalog.parakeet.capabilities.options(for: language)
    }

    /// Transcribes what a live transcript left for after Stop, with an engine of its own for the job: dictation's
    /// when that's Parakeet, else a Parakeet loaded and unloaded here. What `decodes` remembers from the call isn't
    /// decoded again.
    public static func lateTranscriber(gate: SpeechPriorityGate,
                                       dictationEngine: @escaping @Sendable () async throws -> (any PCMSpeechEngine)?,
                                       decodes: LiveDecodes? = nil,
                                       onDownload: @escaping @Sendable (Double?) -> Void = { _ in }) -> MeetingLateTranscriber {
        { chunks, options in
            let engine = MeetingSpeechEngine(gate: gate, dictationEngine: dictationEngine, onDownload: onDownload)
            do {
                let segments = try await MeetingTranscriber.transcribeAll(chunks, engine: decodes.map(engine.remembering) ?? engine,
                                                                          options: options)
                await engine.unload()
                return segments
            } catch {
                await engine.unload()
                throw error
            }
        }
    }

    /// This engine for one call, keeping what it hears in `decodes`.
    public nonisolated func remembering(_ decodes: LiveDecodes) -> any PCMSpeechEngine {
        RememberingSpeechEngine(engine: self, decodes: decodes)
    }

    public func prepare() async throws { _ = try await resolve() }

    /// The model last announced to `onSource`, such as one an offer loaded before its recording began.
    public var announced: String? { source }

    /// Unloads the meeting's own copy, if it made one. Dictation's engine is never unloaded from here.
    public func unload() async {
        let runtime = own, ready = ownReady
        own = nil
        ownReady = nil
        source = nil
        ready?.cancel()
        _ = try? await ready?.value
        await runtime?.engine.unload()
    }

    public func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult {
        let engine = try await resolve()
        return try await gate.runBackground { try await engine.transcribe(request) }
    }

    public func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult {
        try await transcribe(samples: samples, options: options, remembering: nil)
    }

    func transcribe(samples: [Float], options: RecognitionOptions, remembering decodes: LiveDecodes?) async throws -> TranscriptionResult {
        if let decodes, !decodes.isEmpty {
            // The model `resolve` would answer with, without loading the meeting's own for what was already heard.
            let model = try await dictationEngine()?.identifier ?? SpeechModelCatalog.parakeet.id
            if let result = decodes.result(for: samples, model: model, options: options) { return result }
        }
        // The engine is found before waiting for a turn, so loading a model never counts as time dictation waited.
        let engine = try await resolve()
        do {
            return try await decode(engine, samples, options, decodes)
        } catch SpeechRuntimeError.modelNotInstalled {
            // Dictation's model was unloaded or switched while this chunk waited; look it up once more.
            let engine = try await resolve()
            return try await decode(engine, samples, options, decodes)
        }
    }

    private func decode(_ engine: any PCMSpeechEngine, _ samples: [Float], _ options: RecognitionOptions,
                        _ decodes: LiveDecodes?) async throws -> TranscriptionResult {
        while true {
            let result: TranscriptionResult? = try await gate.runBackground {
                // A meeting can begin while an import is loading its model or waiting for the gate.
                if await shouldYield() { return nil }
                return try await engine.transcribe(samples: samples, options: options)
            }
            if let result {
                decodes?.keep(result, for: samples, model: engine.identifier, options: options)
                return result
            }
            repeat { try await Task.sleep(for: .milliseconds(500)) } while await shouldYield()
        }
    }

    private func resolve() async throws -> any PCMSpeechEngine {
        if let engine = try await dictationEngine() {
            // Dictation moved to Parakeet mid-meeting: the spare copy goes.
            if own != nil { await unload() }
            announce("\(engine.identifier), shared with dictation")
            return engine
        }
        // Whoever asked may have given up while dictation's model was looked up (an offer answered no while dictation
        // switched models): a copy made now would outlive the unload that followed, with nothing left to unload it.
        if own == nil { try Task.checkCancellation() }
        let runtime = own ?? SpeechRuntimeFactory.make(SpeechModelCatalog.parakeet)
        own = runtime
        let ready = ownReady ?? Task { [onDownload] in
            try await MeetingModelInstaller.shared.install(runtime.store, onDownload: onDownload)
            try Task.checkCancellation()
            try await runtime.engine.prepare()
        }
        ownReady = ready
        do { try await ready.value } catch {
            if ownReady == ready { ownReady = nil }
            throw error
        }
        announce("\(runtime.engine.identifier), loaded for this meeting")
        return runtime.engine
    }

    private func announce(_ description: String) {
        guard description != source else { return }
        source = description
        onSource(description)
    }
}

/// Meetings and imports load separate engines but install the same files.
actor MeetingModelInstaller {
    static let shared = MeetingModelInstaller()
    private typealias Updates = AsyncThrowingStream<Double, Error>
    private struct Listeners {
        var latest: Double?
        var streams: [UUID: Updates.Continuation] = [:]
    }
    private var listeners = OSAllocatedUnfairLock(initialState: Listeners())
    private var running: Task<Void, Never>?

    func install(_ store: any SpeechModelAcquiring, onDownload: @Sendable (Double?) -> Void) async throws {
        try Task.checkCancellation()
        if running?.isCancelled != false {
            // Drain a cancelled writer before a new one touches the same files.
            let previous = running
            listeners = OSAllocatedUnfairLock(initialState: Listeners())
            running = Task { [listeners] in
                await previous?.value
                do {
                    try Task.checkCancellation()
                    _ = try await store.ensureAvailable { update in
                        guard update.phase == .downloading else { return }
                        let fraction = update.fractionCompleted ?? 0
                        listeners.withLock { state in
                            state.latest = fraction
                            for stream in state.streams.values { stream.yield(fraction) }
                        }
                    }
                    listeners.withLock { for stream in $0.streams.values { stream.finish() } }
                } catch {
                    listeners.withLock { for stream in $0.streams.values { stream.finish(throwing: error) } }
                }
                if !Task.isCancelled { running = nil }
            }
        }

        let id = UUID(), current = listeners, transfer = running
        let (updates, stream) = Updates.makeStream(bufferingPolicy: .bufferingNewest(1))
        current.withLock { state in
            state.streams[id] = stream
            if let latest = state.latest { stream.yield(latest) }
        }
        var downloading = false
        defer {
            let last = current.withLock { state in
                state.streams[id] = nil
                return state.streams.isEmpty
            }
            if last { transfer?.cancel() }
            if downloading { onDownload(nil) }
        }
        for try await fraction in updates {
            downloading = true
            onDownload(fraction)
        }
        try Task.checkCancellation()
    }
}
