import CohereMetal
import Foundation

/// What the app asks for while someone dictates: a line of JSON, and right after it that many 32-bit float samples.
struct Request: Decodable, Equatable {
    var samples: Int
    var language: String
    /// All of a dictation, of any length. Otherwise it's a window of at most `Sound.longest`, and wanted at once.
    var whole: Bool
}

/// Takes requests from standard input. `more` waits for some bytes and gives none at the end.
struct Requests {
    let more: () -> Data
    private var waiting = Data()

    init(more: @escaping () -> Data) { self.more = more }

    /// Nil once the app has closed its side.
    mutating func next() throws -> (request: Request, sound: [Float])? {
        while !waiting.contains(0x0A) {
            let chunk = more()
            if chunk.isEmpty {
                if waiting.isEmpty { return nil }
                throw Refused(code: "request", message: "a request ends in the middle")
            }
            waiting.append(chunk)
        }
        let end = waiting.firstIndex(of: 0x0A)!
        guard let request = try? JSONDecoder().decode(Request.self, from: waiting[..<end]), request.samples >= 0,
              request.whole || request.samples <= Sound.longest else { throw Refused(code: "request", message: "a request can't be read") }
        var bytes = Data(waiting[(end + 1)...])
        bytes.reserveCapacity(request.samples * 4)
        while bytes.count < request.samples * 4 {
            let chunk = more()
            if chunk.isEmpty { throw Refused(code: "audio", message: "the sound ends too early") }
            bytes.append(chunk)
        }
        waiting = Data(bytes.dropFirst(request.samples * 4))
        let sound = bytes.withUnsafeBytes { raw in
            (0..<request.samples).map { i in
                let sample = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)))
                return sample.isFinite ? sample : 0
            }
        }
        return (request, sound)
    }
}

/// The answer to one request. Joined together, the words are the text.
struct Heard: Encodable {
    let event = "heard"
    let words: [Spoken]
}

extension Listener {
    /// The words of a dictation, or of a window of it. A window isn't rid of its silences first, which takes longer than there is.
    mutating func answer(_ request: Request, _ sound: [Float]) throws -> [Spoken] {
        guard request.whole else { return try glance(sound) }
        var passages: [Passage] = [], start = 0
        while start < sound.count {
            let left = sound.count - start
            let end = left <= Blocks.longest ? sound.count
                : Sound.quietest(sound, start + Blocks.longest - 20 * Sound.rate..<start + Blocks.longest, for: 3 * Sound.rate / 10)
            passages += try hear(Array(sound[start..<end]), offset: Double(start) / Double(Sound.rate), progress: { _ in })
            start = end
        }
        return Spoken.joined(passages.map(\.words))
    }
}

extension Spoken {
    /// Passages one after the other. The model begins each without a space, which only Chinese and Japanese do without.
    static func joined(_ passages: [[Spoken]]) -> [Spoken] {
        func unspaced(_ character: Character?) -> Bool {
            guard let scalar = character?.unicodeScalars.first?.value else { return false }
            return 0x3000...0x30FF ~= scalar || 0x3400...0x9FFF ~= scalar || 0xF900...0xFAFF ~= scalar || 0xFF00...0xFF65 ~= scalar
        }
        var all: [Spoken] = []
        for var words in passages where !words.isEmpty {
            if let last = all.last?.text.last, let first = words[0].text.first, !last.isWhitespace, !first.isWhitespace, !unspaced(last), !unspaced(first) {
                words[0].text = " " + words[0].text
            }
            all += words
        }
        return all
    }
}

/// Keeps the model ready and answers one request after another, until the app closes its side.
func dictate(folder: URL) throws {
    try say(Loading())
    let engine = try Engine(folder: folder)
    // The first one makes what the later ones have ready.
    _ = try engine.transcribe([Float](repeating: 0.001, count: Sound.rate), timestamps: true)
    try say(Ready())
    var requests = Requests { FileHandle.standardInput.availableData }
    // It may stay open for days, so what one request used goes before the next.
    while try autoreleasepool(invoking: {
        guard let (request, sound) = try requests.next() else { return false }
        do {
            var listener = Listener(read: reader(engine, language: request.language, mode: .clean), note: { _ in })
            try say(Heard(words: try listener.answer(request, sound)))
        } catch {
            // This one is lost, but the model still works for the next.
            try say(Problem(code: "engine", message: error.localizedDescription))
        }
        return true
    }) {}
}
