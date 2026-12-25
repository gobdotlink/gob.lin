import Foundation
import Testing
@testable import GoblinMeetings

@Suite struct RecordingFindTests {
    private func turn(_ text: String, _ start: Double, timed: Bool = true) -> TranscriptTurn {
        let words = text.split(separator: " ").enumerated().map { TranscriptWord(text: String($1), start: start + Double($0), end: start + Double($0) + 0.8) }
        return TranscriptTurn(speaker: "Speaker 1", label: "Speaker 1", track: .system, start: start, end: start + 20, text: text, words: timed ? words : [])
    }

    private func moment(_ id: Int, _ text: String?, _ spans: [(Double, Double)]) -> RecordingMoment {
        RecordingMoment(id: id, file: "\(id).heic", at: spans[0].0, spans: spans.map { .init(start: $0.0, end: $0.1) }, width: 100, height: 60,
                        reason: .brief, text: text)
    }

    @Test func findsWhatWasOnlyOnScreenAtEachVisit() {
        let found = RecordingFind.matches("folder unavailable", turns: [turn("Now I pick the folder again", 10)],
                                          moments: [moment(1, "Import\nFolder\nUnavailable", [(13, 15), (40, 41)]), moment(2, nil, [(20, 30)])])
        #expect(found.map(\.at) == [13, 40])
        #expect(found.map(\.place) == [.shown(moment: 1, visit: 1, of: 2), .shown(moment: 1, visit: 2, of: 2)])
        #expect(found[0].hit == "Folder Unavailable")
    }

    @Test func saidMatchesTakeTheWordsOwnTimeOnlyWhenThereIsOne() {
        let timed = turn("We open the café menu and then the Cafe door", 100), untimed = turn("The cafe closed", 200, timed: false)
        let found = RecordingFind.matches("cafe", turns: [timed, untimed], moments: [moment(3, "CAFE", [(103.5, 110)])])
        // In time order across both kinds, and no invented word time for the last.
        #expect(found.map(\.at) == [103, 103.5, 108, 200])
        #expect(found.map(\.id) == [0, 1, 2, 3])
        #expect(RecordingFind.matches("   ", turns: [timed], moments: []).isEmpty)
    }

    @Test func plainTextLeavesOutTheNameOfASingleVoice() {
        var other = turn("Hello back", 5)
        other.speaker = "Sam"; other.label = "Speaker 2"
        let one = RecordingTranscript(turns: [turn("Hello", 0)], engine: "test", hasWordTimes: true)
        let two = RecordingTranscript(turns: [turn("Hello", 0), other], engine: "test", hasWordTimes: true)
        #expect(RecordingPlainText.words(one) == "Hello")
        #expect(RecordingPlainText.words(two) == "Speaker 1: Hello\n\nSam: Hello back")
    }
}
