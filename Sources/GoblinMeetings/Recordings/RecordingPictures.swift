import AVFoundation
import CoreGraphics
import Foundation
import os
import ImageIO
import UniformTypeIdentifiers

/// Finds the pictures worth keeping in a video, on this Mac.
public enum RecordingPictures {
    /// The long side of a kept picture, at most: enough to read a full-screen recording's small print.
    static let longSide = 1920

    /// The most pictures kept: a handful for a clip, three a minute, 180 for anything near an hour or longer. Only a
    /// busy video gets there. At half as many, a lecture with something new every few seconds lost a third of its slides.
    static func limit(_ duration: Double) -> Int { min(180, 12 + Int(duration / 60 * 3)) }

    /// Looks through the whole video and writes the pictures it keeps, with their text read, into `folder` under each
    /// moment's `file`. IDs are 1, 2, 3… in time order; the store gives them their final ones.
    public static func scan(_ url: URL, facts: RecordingMediaFacts, into folder: URL, pause: @escaping RecordingPause,
                            progress: @escaping @Sendable (Double?) -> Void, log: @escaping @Sendable (String) -> Void) async throws -> [RecordingMoment] {
        let asset = RecordingMedia.asset(url)
        let clock = ContinuousClock(), started = clock.now, memory = PeakMemory()
        let limit = limit(facts.duration)
        // Half as many again as are kept: reading them drops the ones that turn out to say the same.
        var selector = RecordingFrameSelector(duration: facts.duration, limit: limit + limit / 2)
        var reported = 0.0
        let read = try await look(through: asset, named: url.lastPathComponent, pause: pause) { signature, time in
            guard let signature else { return selector.interrupt(at: time) }
            selector.observe(signature, at: time)
            // The scan is most of the work; the pictures it chose are the rest. Not for every frame: hundreds a second.
            guard facts.duration > 0, time - reported >= facts.duration / 200 else { return }
            reported = time
            progress(min(1, time / facts.duration) * scanShare)
        }
        for gap in read.gaps { log("pictures: reading broke off at \(Int(gap)) s") }
        let picks = selector.finish(at: read.end)
        let scanned = clock.now

        // A few at once: getting one out of the video and saving it hardly slows the others down. As many as can have their
        // text read, so none is left waiting for that when `pause` begins.
        let next = OSAllocatedUnfairLock(initialState: 0), done = OSAllocatedUnfairLock(initialState: 0)
        let found = try await withThrowingTaskGroup(of: [(index: Int, picture: Found)].self) { group in
            for _ in 0..<(ScreenText.helperCount ?? min(6, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))) {
                group.addTask {
                    let generator = generator(asset, longSide: longSide)
                    var mine: [(index: Int, picture: Found)] = []
                    while true {
                        let index = next.withLock { index in defer { index += 1 }; return index }
                        guard index < picks.count else { return mine }
                        try await pause()
                        let pick = picks[index]
                        if let (image, at) = await picture(generator, at: pick.at, within: pick.within) {
                            let file = folder.appendingPathComponent(RecordingMoment.fileName(for: index + 1))
                            try write(image, to: file)
                            let text = try await text(of: file, log: log)
                            mine.append((index, Found(pick: pick, file: file, at: at, width: image.width, height: image.height, text: text)))
                        } else {
                            log("pictures: nothing readable at \(Int(pick.at)) s")
                        }
                        done.withLock { count in
                            count += 1
                            progress(scanShare + (1 - scanShare) * Double(count) / Double(picks.count))
                        }
                    }
                }
            }
            return try await group.reduce(into: []) { $0 += $1 }.sorted { $0.index < $1.index }.map(\.picture)
        }

        let told = distinct(found)
        let kept = joined(RecordingFrameSelector.trim(told.map(\.pick), over: facts.duration, limit: limit).compactMap { pick in
            told.first { $0.pick.id == pick.id }.map { var picture = $0; picture.pick = pick; return picture }
        }, gaps: read.gaps)
        let files = Set(kept.map(\.file))
        for picture in found where !files.contains(picture.file) { try? FileManager.default.removeItem(at: picture.file) }
        log(String(format: "pictures: %d frames, %d looked at closely, %d kept; decoding %.1f s, comparing %.1f s, pictures and text %.1f s, "
                       + "peak memory %.0f MB",
                   read.frames, found.count, kept.count, seconds(scanned - started - read.comparing), seconds(read.comparing), seconds(clock.now - scanned),
                   memory.megabytes))
        return try kept.enumerated().map { index, picture in
            // In order, and never past the number it was written under, so nothing is in the way.
            let name = RecordingMoment.fileName(for: index + 1), file = folder.appendingPathComponent(name)
            if file != picture.file { try FileManager.default.moveItem(at: picture.file, to: file) }
            return RecordingMoment(id: index + 1, file: name, at: picture.at, spans: picture.pick.spans, width: picture.width, height: picture.height,
                                   reason: picture.pick.isBrief(in: facts.duration) ? .brief : picture.pick.reason, text: picture.text)
        }
    }

    /// The picture at one time, such as one the person asks to keep, written into `folder` with its text read.
    public static func capture(_ url: URL, at seconds: Double, reason: RecordingMoment.Reason, into folder: URL) async throws -> RecordingMoment {
        guard let (image, at) = await picture(generator(RecordingMedia.asset(url), longSide: longSide), at: max(0, seconds), within: nil) else {
            try Task.checkCancellation()
            throw RecordingError.unreadable(url.lastPathComponent)
        }
        // A name of its own: another capture can be on its way into the same folder.
        let file = folder.appendingPathComponent("\(UUID().uuidString).heic")
        try write(image, to: file)
        let text: String?
        do { text = try await Self.text(of: file) } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        return RecordingMoment(id: 1, file: file.lastPathComponent, at: at, spans: [MeetingScreen.Span(start: at, end: at)],
                               width: image.width, height: image.height, reason: reason, text: text)
    }

    /// Pictures at the given times, at most `longSide` pixels across, each with the time it's really from. Times
    /// nothing could be read at are left out.
    public static func frames(_ url: URL, at times: [Double], longSide: Int) async throws -> [(at: Double, image: CGImage)] {
        let generator = generator(RecordingMedia.asset(url), longSide: longSide)
        var frames: [(at: Double, image: CGImage)] = []
        for time in times {
            try Task.checkCancellation()
            if let (image, at) = await picture(generator, at: time, within: nil) { frames.append((at, image)) }
        }
        return frames
    }

    // MARK: Looking through it

    private static let scanShare = 0.8

    /// Sample on the playback clock so a half-second warning gets several looks even at high frame rates.
    private static func look(through asset: AVURLAsset, named name: String, pause: RecordingPause,
                             _ each: (ScreenSignature?, Double) -> Void) async throws -> (frames: Int, end: Double, comparing: Duration, gaps: [Double]) {
        guard let track = try await RecordingMedia.videoTrack(in: asset.loadTracks(withMediaType: .video)) else { throw RecordingError.unreadable(name) }

        let signatures = ScreenSignatureReader(), clock = ContinuousClock()
        var frames = 0, last = -Double.infinity, comparing = Duration.zero, paused = clock.now
        var start = CMTime.zero, end = CMTime.zero, gaps: [Double] = []
        // Resizing every frame costs more than comparing just the samples at native size.
        let (size, range) = try await track.load(.naturalSize, .timeRange)
        var pixels: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        if size.width < CGFloat(2 * ScreenSignature.columns) || size.height < CGFloat(2 * ScreenSignature.rows) {
            pixels[kCVPixelBufferWidthKey as String] = 640
            pixels[kCVPixelBufferHeightKey as String] = 360
        }
        // A damaged stretch, or a decoder the system took away, ends a reader. Another one goes on from there, or a second
        // further when that gets nowhere.
        for _ in 0..<20 {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: pixels)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw RecordingError.unreadable(name) }
            reader.add(output)
            reader.timeRange = CMTimeRange(start: start, duration: .positiveInfinity)
            defer { reader.cancelReading() }
            let before = frames
            var more = reader.startReading()
            while more {
                if clock.now - paused > .milliseconds(500) {
                    try await pause()
                    paused = clock.now
                }
                try Task.checkCancellation()
                more = autoreleasepool {
                    guard let sample = output.copyNextSampleBuffer() else { return false }
                    let at = sample.presentationTimeStamp, duration = sample.duration, time = at.seconds
                    guard let buffer = sample.imageBuffer, at.isNumeric, at >= start else { return true }
                    end = max(end, at + (duration.isNumeric && duration > .zero ? duration : CMTime(value: 1, timescale: 1000)))
                    // A sparse recording can hold a frame for seconds even if it starts just after the last sample.
                    guard floor(time * 10) > floor(last * 10) || duration.seconds >= 0.1 else { return true }
                    let began = clock.now
                    if let signature = signature(of: buffer, with: signatures) { each(signature, time) }
                    comparing += clock.now - began
                    frames += 1
                    last = time
                    return true
                }
            }
            if reader.status == .completed, frames > before { return (frames, max(end.seconds, range.end.seconds), comparing, gaps) }
            guard reader.status == .failed else { break }
            if gaps.last != end.seconds {
                each(nil, end.seconds)
                gaps.append(end.seconds)
                last = -.infinity
            }
            start = end > start ? end : start + CMTime(value: 1, timescale: 1)
        }
        throw RecordingError.damaged(name, at: frames > 0 ? end.seconds : nil)
    }

    private static func signature(of buffer: CVPixelBuffer, with reader: ScreenSignatureReader) -> ScreenSignature? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        return reader.read(luma: luma, lumaRowBytes: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0),
                           chroma: chroma, chromaRowBytes: CVPixelBufferGetBytesPerRowOfPlane(buffer, 1),
                           width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
    }

    // MARK: Taking pictures

    private static func generator(_ asset: AVURLAsset, longSide: Int) -> AVAssetImageGenerator {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        // Only ever scales down.
        generator.maximumSize = CGSize(width: longSide, height: longSide)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return generator
    }

    /// The frame showing at `seconds`, and when it's from. With `within`, only a frame from in there will do. Without,
    /// a time past the last frame gives the last one.
    private static func picture(_ generator: AVAssetImageGenerator, at seconds: Double, within: MeetingScreen.Span?) async -> (CGImage, Double)? {
        // A little past the frame's own time: rounding down would give the frame before it, which can be another screen.
        for nudge in [0.001, 0.01, 0.03] {
            guard let (image, time) = try? await generator.image(at: CMTime(seconds: seconds + nudge, preferredTimescale: 90_000)) else { continue }
            guard let within else { return (image, time.seconds) }
            if time.seconds >= within.start - 0.002, time.seconds < within.end { return (image, time.seconds) }
        }
        guard within == nil, !Task.isCancelled else { return nil }
        // Past the last frame. With room to choose, the generator would take whichever earlier one is quickest to get at,
        // so that's only for a file whose own end can't be read.
        let track = try? await RecordingMedia.videoTrack(in: generator.asset.loadTracks(withMediaType: .video))
        let end = try? await track?.load(.timeRange).end.seconds
        let last = CMTime(seconds: max(0, min(seconds, (end ?? seconds) - 0.001)), preferredTimescale: 90_000)
        for tolerance in [CMTime.zero, .positiveInfinity] {
            generator.requestedTimeToleranceBefore = tolerance
            defer { generator.requestedTimeToleranceBefore = .zero }
            if let (image, time) = try? await generator.image(at: last) { return (image, time.seconds) }
        }
        return nil
    }

    private static func write(_ image: CGImage, to url: URL) throws {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        try (data as Data).write(to: url, options: .atomic)
    }

    /// Its text; nil when it couldn't be read, which never costs the picture.
    private static func text(of file: URL, log: (String) -> Void = { _ in }) async throws -> String? {
        do {
            let text = try await ScreenText.recognize(file)
            try Task.checkCancellation()
            return text
        } catch {
            try Task.checkCancellation()
            log("pictures: couldn't read a picture's text: \(type(of: error))")
            return nil
        }
    }

    private static func seconds(_ duration: Duration) -> Double { duration / .seconds(1) }

    // MARK: Telling twins apart

    struct Found: Sendable {
        var pick: RecordingFrameSelector.Pick
        var file: URL
        var at: Double
        var width: Int
        var height: Int
        var text: String?
    }

    /// Without the ones that repeat an earlier picture, whose spans go to it. Pictures that look alike are one when
    /// they say the same, so a pointer that moved adds nothing and a number that changed does. Pictures that don't
    /// look alike are one only when they share nearly every word: a window moved, a page nudged. Nor the ones that only
    /// led up to a fuller one.
    static func distinct(_ found: [Found]) -> [Found] {
        var kept: [(picture: Found, words: [Word], numbers: [String])] = []
        for picture in found {
            let words = words(picture.text ?? ""), numbers = words.filter(\.hasNumber).map(\.text).sorted()
            let twin = kept.firstIndex { other in
                guard picture.text != nil, other.picture.text != nil else { return false }
                let a = other.picture.pick, b = picture.pick
                if RecordingFrameSelector.differingBlocks(a.look, b.look) <= RecordingFrameSelector.alike {
                    guard difference(words, other.words, upTo: 0) == 0 else { return false }
                    // A drawing can change without a single word changing.
                    if RecordingFrameSelector.differing(a.look, b.look, in: a.still, and: b.still) < 3 * RecordingFrameSelector.pointer { return true }
                    return words.isEmpty && (a.moving || b.moving) && RecordingFrameSelector.sameShot(a, b)
                }
                // OCR can miss a letter, but a changed value is a different screen.
                guard min(words.count, other.words.count) >= 8, numbers == other.numbers else { return false }
                let most = (words.count + other.words.count) / 20
                return difference(words, other.words, upTo: most) <= most
            }
            if let twin {
                for span in picture.pick.spans { RecordingFrameSelector.add(span, to: &kept[twin].picture.pick.spans) }
            } else {
                kept.append((picture, words, numbers))
            }
        }
        // A step on the way to a fuller screen, gone in seconds: that one says it all.
        return kept.indices.filter { index in
            let (step, words, _) = kept[index]
            guard step.pick.addedTo, !words.isEmpty, let span = step.pick.spans.first, step.pick.spans.count == 1,
                  span.end - span.start < RecordingFrameSelector.coverage else { return true }
            return !kept[(index + 1)...].contains { fuller in
                let more = fuller.words.count - words.count
                return more > 0 && difference(words, fuller.words, upTo: more) == more
            }
        }.map { kept[$0].picture }
    }

    /// Makes visits one when they're moments apart with nothing kept from between: someone moved, or a menu opened and
    /// closed, and the screen was there all along.
    static func joined(_ found: [Found], gaps: [Double] = []) -> [Found] {
        let all = found.flatMap(\.pick.spans)
        return found.map { picture in
            var picture = picture
            picture.pick.spans = picture.pick.spans.reduce(into: []) { spans, span in
                if let last = spans.last, span.start - last.end < RecordingFrameSelector.gap,
                   !gaps.contains(where: { last.end <= $0 && $0 < span.start }),
                   !all.contains(where: { $0.start < span.start && $0.end > last.end }) {
                    spans[spans.count - 1].end = span.end
                } else {
                    spans.append(span)
                }
            }
            return picture
        }
    }

    /// The words of a screen, without times of day and counters, which change by themselves.
    static func words(_ text: String) -> [Word] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber && !".:,%$€£+-".contains($0) }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".:,-")) }
            .filter { !$0.isEmpty && $0.wholeMatch(of: /\d{1,2}(:\d{2}){1,2}/) == nil }
            .map(Word.init)
    }

    /// How many words are in one and not in the other. Words a letter or so apart are the same one read twice; a
    /// number is only the same when every digit is. Past `limit` it stops counting and says one more than that: an hour
    /// of full screens is tens of thousands of pairs, nearly all of them nothing like each other.
    static func difference(_ a: [Word], _ b: [Word], upTo limit: Int = .max - 1) -> Int {
        guard abs(a.count - b.count) <= limit else { return limit + 1 }
        var left = b.reduce(into: [String: Int]()) { $0[$1.text, default: 0] += 1 }, same: [String: Int] = [:]
        let missing = a.filter { word in
            guard let count = left[word.text], count > 0 else { return true }
            left[word.text] = count - 1
            same[word.text, default: 0] += 1
            return false
        }
        var extra = b.filter { word in
            guard let count = same[word.text], count > 0 else { return true }
            same[word.text] = count - 1
            return false
        }
        var unmatched = 0
        for word in missing {
            if let index = extra.firstIndex(where: word.isSame) { extra.remove(at: index) } else { unmatched += 1 }
            if unmatched > limit { return limit + 1 }
        }
        return min(unmatched + extra.count, limit + 1)
    }

    struct Word {
        let text: String
        private let letters: [Character]
        /// Which letters are in it, one bit each. Rules out nearly every pair without comparing them.
        private let set: UInt64
        let hasNumber: Bool

        init(_ text: String) {
            self.text = text
            letters = Array(text)
            set = letters.reduce(0) { $0 | 1 << UInt64($1.unicodeScalars.first!.value % 64) }
            hasNumber = letters.contains(where: \.isNumber)
        }

        /// Whether they're one word read twice: a letter or so apart, or one cut short.
        func isSame(_ other: Word) -> Bool {
            let part = set & ~other.set == 0 || other.set & ~set == 0
            guard part || (set ^ other.set).nonzeroBitCount <= 2 else { return false }
            guard !hasNumber, !other.hasNumber, min(letters.count, other.letters.count) >= 3 else { return false }
            if part, text.hasPrefix(other.text) || other.text.hasPrefix(text) || text.hasSuffix(other.text) || other.text.hasSuffix(text) { return true }
            guard abs(letters.count - other.letters.count) <= 2 else { return false }
            return letters.difference(from: other.letters).count <= 2
        }
    }
}
