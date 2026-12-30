import ArgmaxCore
import CoreML
import FluidAudio
import Foundation
@preconcurrency import WhisperKit

public actor WhisperSpeechEngine: PCMSpeechEngine {
    public nonisolated let identifier: String
    public nonisolated let maximumWindowSamples = 240_000
    public nonisolated let decodesQuickly = false
    private let model: SpeechModelDescriptor
    private let directory: URL
    private var runtime: WhisperKit?
    private var decodingOptions: DecodingOptions?
    private var beginSuppressTokens: [Int] = []
    private let failedDecode = WhisperFailedDecode()
    private var detector: SpeechActivityDetector?
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(model: SpeechModelDescriptor, directory: URL) {
        precondition(model.kind == .whisper)
        self.model = model; self.directory = directory; identifier = model.id
    }

    public func prepare() async throws {
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        if runtime != nil { return }
        guard PinnedSpeechModelStore.isDownloaded(model: model, directory: directory) else { throw SpeechRuntimeError.modelNotInstalled }
        _ = try await Self.validateLocalTokenizer(model: model, directory: directory)
        let detector = try SpeechActivityDetector.load(beside: directory)
        #if os(iOS)
        // The SDK's mel stage defaults to CPU and GPU, and iOS refuses GPU work from an app in the background,
        // where iPhone takes are recognised. The encoder and decoder already stay on CPU and Neural Engine.
        let computeOptions: ModelComputeOptions? = ModelComputeOptions(melCompute: .cpuOnly)
        #else
        let computeOptions: ModelComputeOptions? = nil
        #endif
        let runtime = try await WhisperKit(WhisperKitConfig(modelFolder: directory.path, tokenizerFolder: directory,
            computeOptions: computeOptions, segmentSeeker: WhisperDictionarySegmentSeeker(failedDecode: failedDecode),
            verbose: false, prewarm: false, load: false, download: false))
        do {
            // Tokenizer injection would skip the SDK's model capability initialization.
            try await runtime.loadModels()
            guard runtime.modelVariant == Self.variant(for: model),
                  runtime.textDecoder.isModelMultilingual == runtime.modelVariant.isMultilingual,
                  runtime.tokenizer != nil, let vocabularySize = runtime.textDecoder.logitsSize else {
                throw SpeechModelStoreError.invalidCache
            }
            let configuration = try WhisperGenerationConfiguration.load(from: directory)
            decodingOptions = try configuration.decodingOptions(vocabularySize: vocabularySize)
            beginSuppressTokens = configuration.beginSuppressTokens
            // The SDK's inferred whitespace ID can be EOT; use the published IDs directly.
            runtime.textDecoder.logitsFilters = [WhisperBeginSuppressionFilter(tokens: configuration.beginSuppressTokens,
                sampleBegin: runtime.textDecoder.isModelMultilingual ? 4 : 2)]
            try Task.checkCancellation()
        } catch { decodingOptions = nil; await runtime.unloadModels(); throw error }
        self.runtime = runtime
        self.detector = detector
    }

    static func variant(for model: SpeechModelDescriptor) -> ModelVariant {
        switch model.id {
        case "whisper-tiny": .tiny
        case "whisper-tiny-en": .tinyEn
        case "whisper-base": .base
        case "whisper-base-en": .baseEn
        case "whisper-small": .small
        case "whisper-small-en": .smallEn
        case "whisper-medium": .medium
        case "whisper-medium-en": .mediumEn
        case "whisper-large-v3", "whisper-large-v3-turbo": .largev3
        default: preconditionFailure("Unsupported Whisper model: \(model.id)")
        }
    }

    static func validateLocalTokenizer(model: SpeechModelDescriptor, directory: URL) async throws -> TokenizerWrapper {
        // The SDK prefers its Hub subfolder and falls back to network on parse errors.
        let repository = SpeechModelAssets.manifest(for: model.id).files.first { $0.destination == "tokenizer.json" }!.repository
        let hubFolder = HubApiWrapper(downloadBase: directory).localRepoLocation(.init(id: repository))
        guard !FileManager.default.fileExists(atPath: hubFolder.appendingPathComponent("tokenizer.json").path) else {
            throw SpeechModelStoreError.invalidCache
        }
        return try await AutoTokenizerWrapper.from(modelFolder: directory)
    }

    public static func dictionaryUsage(terms: [String], model: SpeechModelDescriptor, directory: URL) async throws -> SpeechDictionaryUsage {
        guard PinnedSpeechModelStore.isDownloaded(model: model, directory: directory) else { throw SpeechRuntimeError.modelNotInstalled }
        let tokenizer = try await validateLocalTokenizer(model: model, directory: directory)
        guard let endToken = tokenizer.eosTokenId else { throw SpeechModelStoreError.invalidCache }
        try Task.checkCancellation()
        return try WhisperDictionary.prompt(terms: terms) {
            tokenizer.encode(text: $0, addSpecialTokens: false).filter { $0 < endToken }
        }.usage
    }

    public func unload() async {
        await acquire()
        defer { release() }
        await runtime?.unloadModels()
        runtime = nil; decodingOptions = nil; beginSuppressTokens = []; detector = nil
    }

    public func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult {
        guard request.audioFileURL.isFileURL, FileManager.default.isReadableFile(atPath: request.audioFileURL.path),
              try request.audioFileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw RecordedAudioError.invalidFile }
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        guard let runtime else { throw SpeechRuntimeError.modelNotInstalled }
        return try await recognize(AudioConverter().resampleAudioFile(request.audioFileURL), runtime: runtime, options: request.options)
    }

    public func transcribe(samples: [Float], options: RecognitionOptions) async throws -> TranscriptionResult {
        guard samples.count <= maximumWindowSamples else { throw SpeechRuntimeError.windowTooLong }
        guard samples.allSatisfy({ $0.isFinite && abs($0) <= 1 }) else { throw SpeechRuntimeError.invalidSamples }
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        guard let runtime else { throw SpeechRuntimeError.modelNotInstalled }
        return try await recognize(samples, runtime: runtime, options: options)
    }

    private func recognize(_ samples: [Float], runtime: WhisperKit, options: RecognitionOptions) async throws -> TranscriptionResult {
        let language = try options.validatedLanguage(for: model)
        guard let detector else { throw SpeechRuntimeError.speechDetectorNotInstalled }
        guard var decodeOptions = decodingOptions else { throw SpeechRuntimeError.modelNotInstalled }
        guard let tokenizer = runtime.tokenizer else { throw WhisperError.tokenizerUnavailable() }
        let prompt = try WhisperDictionary.prompt(terms: options.vocabulary) {
            tokenizer.encode(text: $0).filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        }
        let speech = try await detector.speech(in: samples)
        guard let speechEnd = speech.last?.upperBound else { return .init(text: "", speechPresence: .notDetected, dictionaryUsage: prompt.usage) }
        decodeOptions.language = language
        decodeOptions.detectLanguage = language == nil && runtime.textDecoder.isModelMultilingual
        decodeOptions.windowClipTime = samples.count <= WhisperKit.sampleRate ? 0 : 1
        var decoded = try await decode(samples, prompt: prompt.tokens, options: decodeOptions, runtime: runtime, tokenizer: tokenizer)
        if !prompt.tokens.isEmpty, failedDecode.happened || decoded.text.isEmpty {
            // The words threw the decoder off, or its text was dropped because the word timing came out as nothing, as a
            // lone "No" can. Leaving them out gives what an empty dictionary gives.
            try Task.checkCancellation()
            decoded = try await decode(samples, prompt: [], options: decodeOptions, runtime: runtime, tokenizer: tokenizer)
        }
        try Task.checkCancellation()
        return .init(text: decoded.text, tokens: decoded.tokens, speechPresence: .detected(endSeconds: speechEnd),
                     dictionaryUsage: prompt.usage, speech: speech, language: decoded.language)
    }

    private func decode(_ samples: [Float], prompt: [Int], options: DecodingOptions, runtime: WhisperKit,
                        tokenizer: any WhisperTokenizer) async throws -> (text: String, tokens: [TranscriptionToken], language: String?) {
        let sampleBegin = (runtime.textDecoder.isModelMultilingual ? 4 : 2) + (prompt.isEmpty ? 0 : prompt.count + 1)
        runtime.textDecoder.logitsFilters = [WhisperBeginSuppressionFilter(tokens: beginSuppressTokens, sampleBegin: sampleBegin)]
        if !prompt.isEmpty {
            // The SDK's multilingual timestamp filter looks for the task in the first three tokens.
            runtime.textDecoder.logitsFilters?.append(TimestampRulesFilter(specialTokens: tokenizer.specialTokens,
                sampleBegin: sampleBegin, maxInitialTimestampIndex: nil, isModelMultilingual: false))
        }
        failedDecode.reset()
        let results = try await runtime.transcribe(audioArray: samples, decodeOptions: WhisperDictionary.options(options, prompt: prompt))
        let tokens = results.flatMap(\.allWords).map {
            TranscriptionToken(text: $0.word, startSeconds: Double($0.start), endSeconds: Double($0.end), confidence: $0.probability)
        }
        return (results.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines), tokens, results.first?.language)
    }

    private func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    private func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}

struct WhisperGenerationConfiguration: Decodable {
    let suppressTokens: [Int]
    let beginSuppressTokens: [Int]

    enum CodingKeys: String, CodingKey {
        case suppressTokens = "suppress_tokens"
        case beginSuppressTokens = "begin_suppress_tokens"
    }

    static func load(from directory: URL) throws -> Self {
        do {
            return try JSONDecoder().decode(Self.self, from: Data(contentsOf: directory.appendingPathComponent("generation_config.json")))
        } catch { throw SpeechModelStoreError.invalidCache }
    }

    func decodingOptions(vocabularySize: Int) throws -> DecodingOptions {
        guard (suppressTokens + beginSuppressTokens).allSatisfy({ (0..<vocabularySize).contains($0) }) else {
            throw SpeechModelStoreError.invalidCache
        }
        return DecodingOptions(task: .transcribe, skipSpecialTokens: true, wordTimestamps: true,
                               suppressTokens: suppressTokens, concurrentWorkerCount: 1)
    }
}

struct WhisperBeginSuppressionFilter: LogitsFiltering {
    let filter: SuppressTokensFilter
    let sampleBegin: Int

    init(tokens: [Int], sampleBegin: Int) {
        filter = SuppressTokensFilter(suppressTokens: tokens)
        self.sampleBegin = sampleBegin
    }

    func filterLogits(_ logits: MLMultiArray, withTokens tokens: [Int]) -> MLMultiArray {
        tokens.count == sampleBegin ? filter.filterLogits(logits, withTokens: tokens) : logits
    }
}
