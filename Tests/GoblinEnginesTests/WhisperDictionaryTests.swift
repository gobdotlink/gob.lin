import Testing
@testable import GoblinEngines
@preconcurrency import WhisperKit

@Suite struct WhisperDictionaryTests {
    private let published = DecodingOptions(language: "en", suppressTokens: [58])

    @Test func anEmptyDictionaryDecodesAsBefore() {
        let options = WhisperDictionary.options(published, prompt: [])
        #expect(options.promptTokens == nil)
        #expect(options.temperatureFallbackCount == published.temperatureFallbackCount && options.temperatureFallbackCount > 0)
        #expect(options.firstTokenLogProbThreshold == published.firstTokenLogProbThreshold)
    }

    @Test func wordsGetOneTryAndKeepEveryCheck() {
        let options = WhisperDictionary.options(published, prompt: [11, 12])
        #expect(options.promptTokens == [11, 12])
        #expect(options.temperatureFallbackCount == 0)
        // Without these, a beep or a cough can come back as the dictionary's own words.
        #expect(options.firstTokenLogProbThreshold == -1.5)
        #expect(options.logProbThreshold == published.logProbThreshold && options.logProbThreshold != nil)
        #expect(options.compressionRatioThreshold == published.compressionRatioThreshold && options.compressionRatioThreshold != nil)
        #expect(options.noSpeechThreshold == published.noSpeechThreshold && options.noSpeechThreshold != nil)
        #expect(options.language == "en" && options.suppressTokens == [58])
    }

    @Test func oneFailedWindowIsRememberedUntilTheNextDecode() {
        let failed = WhisperFailedDecode()
        var good = DecodingResult.emptyResults, bad = good, silent = good
        good.fallback = nil
        bad.fallback = DecodingFallback(needsFallback: true, fallbackReason: "firstTokenLogProbThreshold")
        silent.fallback = DecodingFallback(needsFallback: false, fallbackReason: "silence")
        failed.note(good); failed.note(silent)
        #expect(!failed.happened)
        failed.note(bad); failed.note(good)
        #expect(failed.happened)
        failed.reset()
        #expect(!failed.happened)
    }
}
