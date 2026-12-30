import CohereMetal
import Foundation

/// Turns a recording or a dictation into timed words with Cohere Transcribe Nano, on the GPU. It speaks as Helpers/Transcriber does:
/// the app sends the sound on standard input and reads a line of JSON for each thing that happened. Nothing is written to disk or
/// sent anywhere, and standard error never has any of the text.
let usage = """
goblin-transcriber-nano transcribe --model FOLDER [--language auto] [--words clean|verbatim]
    Read mono 32-bit float samples at 16 kHz from standard input until it ends, and print the words.
goblin-transcriber-nano dictate --model FOLDER
    Stay ready, and answer each request on standard input: a line {"samples":N,"language":"auto","whole":false}, then N such samples.
goblin-transcriber-nano prepare --model FOLDER
    Set the model up for this Mac and check that it writes what was said.
"""

/// The app sent something that is not sound, or this Mac doesn't write what was said.
struct Refused: Error { let code, message: String }

func say(_ line: some Encodable) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    try FileHandle.standardOutput.write(contentsOf: encoder.encode(line) + Data("\n".utf8))
}

func note(_ message: String) { FileHandle.standardError.write(Data((message + "\n").utf8)) }

/// The model's reading of up to 35 seconds.
func reader(_ engine: Engine, language: String, mode: Engine.Mode) -> ([Float]) throws -> Reading {
    { samples in
        try autoreleasepool {
            let heard = try engine.transcribe(samples, mode: mode, language: language, timestamps: true)
            let timed = heard.words.map { Spoken(text: $0.text, start: $0.start, end: $0.end) }
            return Reading(text: heard.text, timed: timed, ranOn: Reading.ranOn(heard.text, tokens: heard.timing.tokens, samples: samples.count))
        }
    }
}

func transcribe(folder: URL, language: String, mode: Engine.Mode) throws {
    try say(Loading())
    var listener = Listener(read: reader(try Engine(folder: folder), language: language, mode: mode), note: note)
    try say(Ready())
    var blocks = Blocks(), done = 0
    while let block = try blocks.next(read: { try FileHandle.standardInput.read(upToCount: 1 << 20) }) {
        let offset = Double(done) / Double(Sound.rate)
        for passage in try listener.hear(block, offset: offset, progress: { try say(Progress(seconds: offset + $0)) }) { try say(passage) }
        done += block.count
        try say(Progress(seconds: Double(done) / Double(Sound.rate)))
    }
    try say(Done(seconds: Double(done) / Double(Sound.rate), missing: listener.missing))
}

/// Whether nine in ten words of the clip are there, in order and in their time. Another chip may round its way to another word
/// now and then, while a GPU that doesn't work writes nonsense.
func isRight(_ heard: Reading) -> Bool {
    func plain(_ text: String) -> [String] { text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init) }
    let said = plain("Congress began funding the Obscenity Initiative in fiscal 2005 and specified that the FBI must devote 10 agents to adult pornography.")
    let changes = plain(heard.text).difference(from: said)
    guard max(changes.insertions.count, changes.removals.count) * 10 <= said.count, let first = heard.timed.first, let last = heard.timed.last else { return false }
    return abs(first.start - 0.47) < 0.3 && abs(last.end - 8.6) < 0.3
}

/// Checks this Mac with Cohere's own test clip, which comes with the model.
func prepare(folder: URL) throws {
    try say(Loading())
    let engine = try Engine(folder: folder)
    try say(Ready())
    guard let clip = try? AudioLoader.load16kMono(url: folder.appendingPathComponent("check.wav")) else {
        throw Refused(code: "model", message: "the clip to check with isn't there")
    }
    let read = reader(engine, language: "auto", mode: .clean)
    // The first one makes what the later ones have ready.
    _ = try read(clip)
    let start = Date(), heard = try read(clip)
    let speed = Double(clip.count) / Double(Sound.rate) / Date().timeIntervalSince(start)
    guard isRight(heard) else { throw Refused(code: "engine", message: "this Mac's GPU does not write what was said") }
    try say(Prepared(gpu_speed: speed))
}

/// Tells the app why nothing more comes, and people who read the log.
func giveUp(_ code: String, _ message: String) -> Never {
    note(message)
    try? say(Problem(code: code, message: message))
    exit(1)
}

var arguments = CommandLine.arguments.dropFirst(), options: [String: String] = [:]
let command = arguments.popFirst()
while let name = arguments.popFirst() {
    // The app gives back what `prepare` gave as settings. There are none here.
    guard ["--model", "--language", "--words", "--settings"].contains(name), let value = arguments.popFirst() else { note(usage); exit(2) }
    options[name] = value
}
guard let model = options["--model"], let mode = Engine.Mode(rawValue: options["--words"] ?? "clean") else { note(usage); exit(2) }
let folder = URL(filePath: model, directoryHint: .isDirectory)
do {
    switch command {
    case "transcribe": try transcribe(folder: folder, language: options["--language"] ?? "auto", mode: mode)
    case "dictate": try dictate(folder: folder)
    case "prepare": try prepare(folder: folder)
    default: note(usage); exit(2)
    }
} catch let error as Refused {
    giveUp(error.code, error.message)
} catch EngineError.missingModel(_) {
    giveUp("model", "the model isn't there")
} catch EngineError.badModel(let what) {
    giveUp("model", what)
} catch {
    giveUp("engine", error.localizedDescription)
}
