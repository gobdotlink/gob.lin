import CryptoKit
import Foundation
import GoblinEngines
import os

/// What the speech model answered during one call, so the pass after it needn't ask again. That pass cuts a call's
/// cleaned microphone into the very chunks the live transcript heard, and the model gives the same samples the same
/// answer: Parakeet starts every chunk afresh, with nothing carried over from the one before.
///
/// An answer is found again only for the same samples, bit for bit, asked of the same model with the same options.
/// Anything else is decoded, such as chunks the live transcript decoded together, or after a change of model. It's in
/// memory alone, for one call, and goes when that call has been processed: after a quit, and for Try Again, everything
/// is decoded.
public final class LiveDecodes: Sendable {
    private struct Key: Hashable {
        let samples: SHA256.Digest
        let model: String
        let options: RecognitionOptions

        init(_ samples: [Float], _ model: String, _ options: RecognitionOptions) {
            self.samples = samples.withUnsafeBytes { SHA256.hash(data: $0) }
            self.model = model
            self.options = options
        }
    }

    private let results = OSAllocatedUnfairLock(initialState: [Key: TranscriptionResult]())

    public init() {}

    var isEmpty: Bool { results.withLock { $0.isEmpty } }

    /// `model` is the identifier of the engine that would decode the samples now.
    func result(for samples: [Float], model: String, options: RecognitionOptions) -> TranscriptionResult? {
        let key = Key(samples, model, options)
        return results.withLock { $0[key] }
    }

    /// `model` is the identifier of the engine that did decode them.
    func keep(_ result: TranscriptionResult, for samples: [Float], model: String, options: RecognitionOptions) {
        let key = Key(samples, model, options)
        results.withLock { $0[key] = result }
    }
}

/// The meeting's speech model for one call: what it has already heard comes from `decodes`, and what it hears goes there.
struct RememberingSpeechEngine: PCMSpeechEngine {
    let engine: MeetingSpeechEngine
    let decodes: LiveDecodes

    var identifier: String { engine.identifier }
    var maximumWindowSamples: Int { engine.maximumWindowSamples }

    /// With something remembered, the model is loaded by the first chunk that needs it, which may be none.
    func prepare() async throws { if decodes.isEmpty { try await engine.prepare() } }
    func unload() async { await engine.unload() }
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult { try await engine.transcribe(request) }
    func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult {
        try await engine.transcribe(samples: samples, options: options, remembering: decodes)
    }
}
