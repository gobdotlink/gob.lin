import Foundation
import Testing
@testable import goblin_transcriber_nano

private let rate = Sound.rate

/// `seconds` of a room at rest, or of a voice.
private func room(_ seconds: Double) -> [Float] { (0..<Int(seconds * Double(rate))).map { $0 % 2 == 0 ? 0.0001 : -0.0001 } }
private func voice(_ seconds: Double) -> [Float] { (0..<Int(seconds * Double(rate))).map { 0.3 * sin(Float($0) * 0.2) } }

private func listener(_ read: @escaping ([Float]) throws -> Reading) -> Listener { Listener(read: read, note: { _ in }) }

/// One word for each second of sound.
private func counting(_ samples: [Float]) -> Reading {
    let words = (0..<samples.count / rate).map { Spoken(text: "w\($0)", start: Double($0), end: Double($0) + 0.9) }
    return Reading(text: words.map(\.text).joined(separator: " "), timed: words, ranOn: false)
}

@Test(arguments: [
    ("Yes — I “know” it … well.", ["Yes", "I", "“know”", "it", "well."]),
    ("Yes ( … ) no.", ["Yes", "no."]),
    ("Yes ( … )", ["Yes"]),
    ("(Laughs) ¿Qué? 50 % of ﬁve", ["(Laughs)", "¿Qué?", "50", "of", "five"]),
    ("今日は、港の「灯台」です。", ["今日", "は", "港", "の", "灯台", "です"]),
    ("One lost word here", ["One", "word", "here"]),
    ("Nothing has a time", []),
])
func everyCharacterOfTheTextIsInAWord(text: String, timed: [String]) {
    let timed = timed.enumerated().map { Spoken(text: $1, start: Double($0), end: Double($0) + 0.5) }
    let (words, guessed) = Spoken.words(of: text, timed: timed, in: 0...10)
    #expect(words.map(\.text).joined() == text)
    #expect(zip(words, words.dropFirst()).allSatisfy { $0.end <= $1.start } && words.allSatisfy { $0.start <= $0.end && $0.end <= 10 })
    #expect(guessed == words.filter { word in !timed.contains { $0.start == word.start } }.count)
}

@Test func punctuationGoesWithItsWord() {
    let timed = ["港", "の", "灯台"].enumerated().map { Spoken(text: $1, start: Double($0), end: Double($0) + 0.5) }
    #expect(Spoken.words(of: "港の「灯台」。", timed: timed, in: 0...3).words.map(\.text) == ["港", "の", "「灯台」。"])
}

@Test func aWordIsWhereItWasSaidAlsoAfterASilenceThatWasLeftOut() throws {
    var listener = listener(counting)
    let parts = try listener.hear(room(20) + voice(2) + room(30) + voice(2) + room(6), offset: 100, progress: { _ in })
    // A second of the room stays around each.
    #expect(parts.map { $0.start.rounded() } == [119, 151] && parts.map { $0.words.count } == [4, 4])
    #expect(listener.missing == 0)
}

@Test(arguments: ["今天我们去公园。明天一起去学校。", "今日は港に行きます。明日は学校に行きます。"])
func untimedWordsFallOnBothSidesOfARemovedPause(text: String) throws {
    var listener = listener { _ in Reading(text: text, timed: [], ranOn: false) }
    let parts = try listener.hear(voice(2) + room(10) + voice(2), offset: 0, progress: { _ in })
    #expect(parts.count == 2 && parts[0].end <= 3 && parts[1].start >= 11)
    #expect(parts.flatMap(\.words).map(\.text).joined() == text)
}

@Test func silenceIsNotRead() throws {
    var listener = listener { _ in Issue.record("there was nothing to hear"); return counting([]) }
    #expect(try listener.hear([Float](repeating: 0, count: 60 * rate), offset: 0, progress: { _ in }).isEmpty)
}

@Test func soundWithoutWordsIsHeardAgain() throws {
    var heard: [Int] = []
    var listener = listener { samples in
        heard.append(samples.count / rate)
        // As with two languages: of the whole it writes the first half only.
        let all = counting(samples).timed, some = heard.count == 1 ? Array(all.prefix(10)) : all
        return Reading(text: some.map(\.text).joined(separator: " "), timed: some, ranOn: false)
    }
    let words = try listener.hear(voice(20), offset: 0, progress: { _ in }).flatMap(\.words)
    #expect(heard == [20, 10] && words.count == 20)
    #expect(zip(words, words.dropFirst()).allSatisfy { $0.start <= $1.start })
}

@Test(arguments: [
    ("Again" + String(repeating: " the", count: 20), ["Again"], 4.0),
    ("Untimed" + String(repeating: " the", count: 20), ["Untimed"], 5.0),
    (String(repeating: "the ", count: 20), [], 0.0),
    ("Unclear", [], 0.0),
    ("", [], 0.0),
])
func gapRetryKeepsOnlySpeechBeforeAKnownLoop(retry: String, kept: [String], missing: Double) throws {
    var calls = 0
    var listener = listener { _ in
        calls += 1
        if calls == 1 { return Reading(text: "First", timed: [Spoken(text: "First", start: 0, end: 1)], ranOn: false) }
        let timed = retry.hasPrefix("Again") ? [Spoken(text: "Again", start: 0, end: 1)] : []
        return Reading(text: retry, timed: timed, ranOn: true)
    }
    let parts = try listener.hear(voice(6), offset: 0, progress: { _ in })
    #expect(calls == 2)
    #expect(parts.flatMap(\.words).map(\.text) == ["First"] + kept)
    #expect(parts.map(\.missing) == (kept.isEmpty ? [false] : [false, true]))
    #expect(listener.missing == missing)
}

@Test func whatStaysLostIsCountedAndWhatCameBeforeItIsKept() throws {
    // It loses the sound wherever the ninth second of these twenty is.
    var sound = voice(20)
    sound[8 * rate + 77] = 0.9
    var listener = listener { samples in
        samples.contains(0.9) ? Reading(text: "It was" + String(repeating: " the", count: 40), timed: [], ranOn: true) : counting(samples)
    }
    let parts = try listener.hear(sound, offset: 0, progress: { _ in })
    #expect(listener.missing > 0 && listener.missing < 8)
    let lost = parts.filter(\.missing)
    #expect(lost.count == 1 && lost[0].start < 8.1 && lost[0].end > 8 && lost[0].words.map(\.text) == ["It", " was"])
    #expect(!parts.flatMap(\.words).contains { $0.text.contains("the") })
}

@Test func aTextThatDoesNotEndIsNoticed() {
    let said = "The tower lost its lamp, two windows, and most of the stairs."
    // Thirty-five seconds end at about 500 tokens, not at the 891 that their length would allow.
    #expect(Reading.ranOn(said, tokens: 506, samples: 35 * rate) && !Reading.ranOn(said, tokens: 300, samples: 35 * rate))
    #expect(Reading.ranOn(said, tokens: 116, samples: 4 * rate) && !Reading.ranOn(said, tokens: 60, samples: 4 * rate))
    // The engine's own halves can end in a loop that it says nothing about.
    #expect(Reading.ranOn(said + String(repeating: " and then", count: 8), tokens: 90, samples: 30 * rate))
    #expect(Reading.ranOn("今日は" + String(repeating: "灯台です。", count: 8), tokens: 60, samples: 30 * rate))
    // Someone may really say it, and in a short piece that came to an end it stays.
    #expect(!Reading.ranOn("No, no, no, no, no, no, no, no, no, no!", tokens: 22, samples: 5 * rate))
    #expect(Reading.beforeLoop("今日は" + String(repeating: "灯台です。", count: 8)) == "今日は")
    #expect(Reading.beforeLoop(said) == said)
}

@Test func piecesFitTheModelAndLeaveNothingOut() {
    var sound = voice(100)
    for i in 32 * rate..<32 * rate + rate / 5 { sound[i] = 0 }
    let pieces = Sound.pieces(sound, 0..<sound.count)
    #expect(pieces.first!.lowerBound == 0 && pieces.last!.upperBound == sound.count)
    #expect(zip(pieces, pieces.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound } && pieces.allSatisfy { $0.count <= Sound.longest })
    // The first cut goes through the pause.
    #expect((32 * rate...32 * rate + rate / 5).contains(pieces[0].upperBound))
}

@Test func blocksAreTheSameHoweverTheSoundIsDelivered() throws {
    // Eleven minutes with a pause every seven seconds, some deeper than others.
    let sound = (0..<660 * rate).map { i in i % (7 * rate) < rate / 2 ? 0.001 * Float(1 + i / (7 * rate) % 5) : 0.3 * sin(Float(i) * 0.2) }
    let bytes = sound.withUnsafeBytes { Data($0) }
    func cut(by sizes: [Int]) throws -> [Int] {
        var blocks = Blocks(), at = 0, turn = 0, decoded = 0, all: [Int] = []
        while let block = try blocks.next(read: {
            let end = min(bytes.count, at + sizes[turn % sizes.count])
            defer { (at, turn) = (end, turn + 1) }
            return bytes[at..<end]
        }) {
            #expect(block.elementsEqual(sound.dropFirst(decoded).prefix(block.count)))
            decoded += block.count
            all.append(block.count)
        }
        return all
    }
    let whole = try cut(by: [bytes.count])
    #expect(whole.count == 3 && whole.reduce(0, +) == sound.count && whole.allSatisfy { $0 <= Blocks.longest })
    #expect(try cut(by: [1 << 20]) == whole)
    #expect(try cut(by: [65_536, 7_001, 3, 131_072, 40_001]) == whole)
}

@Test func soundThatEndsInsideASampleIsRefused() {
    var blocks = Blocks(), parts = [Data(count: 9)]
    #expect(throws: Refused.self) { try blocks.next(read: { parts.popLast() }) }
}

@Test func theCheckForgivesAWordAndNotNonsense() {
    let said = "Congress began funding the Obscenity Initiative in fiscal 2005 and specified that the FBI must devote 10 agents to adult pornography."
    let timed = [Spoken(text: "Congress", start: 0.5, end: 0.9), Spoken(text: "pornography.", start: 7.9, end: 8.5)]
    #expect(isRight(Reading(text: said, timed: timed, ranOn: false)))
    #expect(isRight(Reading(text: said.replacingOccurrences(of: "devote", with: "vote"), timed: timed, ranOn: false)))
    #expect(!isRight(Reading(text: "Congress the the the the the the", timed: timed, ranOn: true)))
    #expect(!isRight(Reading(text: said, timed: [], ranOn: false)))
}

private func sent(_ request: String, _ sound: [Float]) -> Data { Data((request + "\n").utf8) + sound.withUnsafeBytes { Data($0) } }

@Test(arguments: [1, 7, 4096, 1 << 20])
func requestsAreReadHoweverTheyArrive(chunk: Int) throws {
    var bytes = sent(#"{"samples":3,"language":"de","whole":false}"#, [0.5, .nan, -0.5]) + sent(#"{"samples":0,"language":"auto","whole":true}"#, [])
        + sent(#"{"samples":1,"language":"auto","whole":true}"#, [0.25])
    var requests = Requests {
        defer { bytes = Data(bytes.dropFirst(chunk)) }
        return Data(bytes.prefix(chunk))
    }
    let first = try #require(try requests.next())
    #expect(first.request == Request(samples: 3, language: "de", whole: false) && first.sound == [0.5, 0, -0.5])
    #expect(try requests.next()?.sound == [])
    #expect(try requests.next()?.sound == [0.25])
    #expect(try requests.next() == nil)
}

@Test(arguments: [(#"{"samples":4,"language":"en","whole":false}"#, "audio"), (#"{"samples":-1,"language":"en","whole":true}"#, "request"),
                  (#"{"samples":560001,"language":"en","whole":false}"#, "request"), ("nonsense", "request")])
func aRequestThatIsWrongIsRefused(line: String, code: String) {
    var chunks = [sent(line, [0.5, 0.5])]
    var requests = Requests { chunks.isEmpty ? Data() : chunks.removeFirst() }
    #expect { try requests.next() } throws: { ($0 as? Refused)?.code == code }
}

@Test func aWindowIsReadOnceUnlessSomethingWasLeftOut() throws {
    var reads = 0
    var hears = listener { samples in reads += 1; return counting(samples) }
    let all = try hears.answer(Request(samples: 12 * rate, language: "en", whole: false), voice(12))
    #expect(!all.isEmpty && reads == 1)
    reads = 0
    // Each second is louder than the one before and called by its number. It gives words for the first two seconds of what it hears.
    let sound = (0..<12).flatMap { second in voice(1).map { $0 * (1 + 0.1 * Float(second)) } }
    var listener = listener { samples in
        reads += 1
        let words = (0..<2).map { i in
            let loudest = samples[i * rate..<(i + 1) * rate].map(abs).max()!
            return Spoken(text: (i == 0 ? "" : " ") + "\(Int(((loudest / 0.3 - 1) * 10).rounded()))", start: Double(i), end: Double(i) + 0.9)
        }
        return Reading(text: words.map(\.text).joined(), timed: words, ranOn: false)
    }
    #expect(try listener.answer(Request(samples: sound.count, language: "en", whole: false), sound).map(\.text).joined() == "0 1 2 3" && reads == 2)
    #expect(try listener.answer(Request(samples: sound.count, language: "en", whole: true), sound).count > 2 && reads > 2)
}

@Test func wordsFoundLaterGoWhereTheyWereSaid() throws {
    var reads = 0
    var listener = listener { samples in
        reads += 1
        let words = reads == 1 ? [Spoken(text: "first", start: 0, end: 0.9), Spoken(text: " last.", start: 11, end: 11.9)]
            : (1..<10).map { Spoken(text: $0 == 1 ? "\($0)" : " \($0)", start: Double($0), end: Double($0) + 0.9) }
        return Reading(text: words.map(\.text).joined(), timed: words, ranOn: false)
    }
    let words = try listener.answer(Request(samples: 12 * rate, language: "en", whole: false), voice(12))
    #expect(words.map(\.text).joined() == "first 1 2 3 4 5 6 7 8 9 last." && reads == 2)
}

@Test func aLongDictationIsHeardToTheEnd() throws {
    var listener = listener(counting)
    let sound = voice(700), words = try listener.answer(Request(samples: sound.count, language: "en", whole: true), sound)
    #expect(words.count >= 640 && words.last!.end > 695)
    #expect(zip(words, words.dropFirst()).allSatisfy { $0.start <= $1.start })
    #expect(words.dropFirst().allSatisfy { $0.text.hasPrefix(" ") })
}

@Test func passagesAreJoinedAsTheirLanguageIsWritten() {
    func text(_ passages: [String]) -> String { Spoken.joined(passages.map { $0.isEmpty ? [] : [Spoken(text: $0, start: 0, end: 1)] }).map(\.text).joined() }
    #expect(text(["Hello.", "", "How are you?"]) == "Hello. How are you?")
    #expect(text(["今日は。", "明日。"]) == "今日は。明日。")
    #expect(text(["안녕하세요.", "네."]) == "안녕하세요. 네.")
}
