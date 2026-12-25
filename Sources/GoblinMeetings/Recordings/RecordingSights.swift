import Foundation
import ImageIO
import Vision

/// Words for the things on a recording's key pictures ("car", "plant"), so search can find what nobody said and no text
/// shows. They come from the list of about 1,300 labels built into macOS, in English, and they're guesses: something
/// that looks like a car, never a fact about the video.
///
/// Colours aren't among them. A blue car before a red wall has a car in it and is mostly red, so a picture's colours say
/// nothing about the things on it.
public enum RecordingSights {
    /// Kept apart from `RecordingStore.momentsFile`: a word added there would mark every summary out of date. Deleting it
    /// loses nothing that can't be looked at again.
    static let file = "sights.json"

    /// The words found so far on the pictures given, by `RecordingMoment.id`. One nobody has looked at yet isn't there.
    public static func load(_ moments: [RecordingMoment], in directory: URL) -> [Int: [String]] {
        let known = known(in: directory)
        return moments.reduce(into: [:]) { $0[$1.id] = known[$1.file] }
    }

    /// Looks at the pictures nobody has looked at yet, about 30 ms each, and saves what's on them. A picture that can't be
    /// read is left for the next time.
    public static func fill(_ moments: [RecordingMoment], in directory: URL, pause: RecordingPause = { try Task.checkCancellation() },
                            log: @Sendable (String) -> Void = { _ in }) async throws {
        let before = known(in: directory), frames = directory.appendingPathComponent(RecordingStore.framesFolder, isDirectory: true)
        // By file and not by ID: a new scan's pictures always get new files.
        var words = before.filter { known in moments.contains { $0.file == known.key } }
        for moment in moments where words[moment.file] == nil {
            try await pause()
            do {
                words[moment.file] = try await read(frames.appendingPathComponent(moment.file))
            } catch {
                try Task.checkCancellation()
                log("sights: couldn't look at a picture: \(type(of: error))")
            }
        }
        guard words != before else { return }
        try JSONEncoder().encode(words).write(to: directory.appendingPathComponent(file), options: .atomic)
    }

    /// What's on one picture, the surest first; empty when nothing is sure enough.
    static func read(_ image: URL) async throws -> [String] {
        // Smaller is no faster, since most of the time goes to opening the picture, and well under this it finds less.
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 960] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(image as CFURL, nil), let picture = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // Nine in ten right, by Vision's own measure. At eight, three times as many loudspeakers were tableware; at seven,
        // a man on a sofa was a dog.
        return try await ClassifyImageRequest().perform(on: picture).filter { $0.hasMinimumRecall(0.01, forPrecision: 0.9) }
            .sorted { ($1.confidence, $0.identifier) < ($0.confidence, $1.identifier) }
            .map(\.identifier).filter { !vague.contains($0) }.map { usual[$0] ?? $0.replacingOccurrences(of: "_", with: " ") }
    }

    private static func known(in directory: URL) -> [String: [String]] {
        (try? Data(contentsOf: directory.appendingPathComponent(file))).flatMap { try? JSONDecoder().decode([String: [String]].self, from: $0) } ?? [:]
    }

    /// Labels that are on nearly everything, or that nobody would look for.
    private static let vague: Set = ["adult", "conveyance", "document", "machine", "material", "portal", "screenshot", "structure", "wood_processed"]
    /// What people call it. "car" itself is seldom sure: of 19 pictures of one, 2 said so and all 19 said "automobile".
    private static let usual = ["automobile": "car", "gamepad": "controller", "people": "person"]
}
