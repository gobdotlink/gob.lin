import AVFoundation
import Foundation

/// Opens someone's media with AVFoundation and reads its sound.
public enum RecordingMedia {
    /// What the file holds, from its tracks rather than its name. Throws a `RecordingError` that says why it can't be used.
    ///
    /// `hasAudio` is true for a sound track this Mac can't decode beside a picture it can show, so transcribing says
    /// which kind it is rather than that there's no sound.
    public static func inspect(_ url: URL) async throws -> RecordingMediaFacts {
        let name = url.lastPathComponent
        let header = try header(of: url)
        let asset = asset(url), duration: CMTime, tracks: [AVAssetTrack], isProtected: Bool
        do {
            (duration, tracks, isProtected) = try await asset.load(.duration, .tracks, .hasProtectedContent)
        } catch where error is CancellationError || Task.isCancelled {
            throw CancellationError()
        } catch let error as AVError where [.contentIsProtected, .contentIsNotAuthorized, .applicationIsNotAuthorized].contains(error.code) {
            throw RecordingError.protected(name)
        } catch {
            // AVFoundation calls a text file and a cut-off movie the same thing, "damaged"; how the file starts tells them apart.
            let format = Format(header)
            throw format?.mime == nil ? RecordingError.unsupported(name, format?.kind) : RecordingError.damaged(name, at: nil)
        }
        guard !isProtected else { throw RecordingError.protected(name) }

        let audio = try await audioTracks(of: asset).first, video = try await videoTrack(in: tracks)
        let hears = try await audio?.load(.isDecodable) ?? false, sees = try await video?.load(.isDecodable) ?? false
        guard hears || sees else {
            guard let track = video ?? audio else { throw RecordingError.nothingToPlay(name) }
            throw RecordingError.unsupported(name, await kind(of: track))
        }
        var seconds = duration.isNumeric ? duration.seconds : 0
        if seconds <= 0 { for track in tracks { seconds = max(seconds, try await track.load(.timeRange).end.seconds) } }
        guard seconds.isFinite, seconds > 0 else { throw RecordingError.nothingToPlay(name) }
        var facts = RecordingMediaFacts(duration: seconds, hasAudio: audio != nil, hasVideo: sees)
        if sees, let video {
            let (size, transform) = try await video.load(.naturalSize, .preferredTransform)
            let shown = CGRect(origin: .zero, size: size).applying(transform)
            facts.width = Int(shown.width.rounded())
            facts.height = Int(shown.height.rounded())
        }
        return facts
    }

    /// The file as AVFoundation should open it, for reading and for playback alike: with exact times, which a variable
    /// bit rate MP3 needs for its words to line up, and by what it holds when its name says something else, since
    /// AVFoundation goes by the extension and refuses an MP3 called .m4a.
    public static func asset(_ url: URL) -> AVURLAsset {
        var options: [String: Any] = [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        if let format = (try? header(of: url)).flatMap(Format.init), let mime = format.mime,
           !format.extensions.contains(url.pathExtension.lowercased()) {
            options[AVURLAssetOverrideMIMETypeKey] = mime
        }
        return AVURLAsset(url: url, options: options)
    }

    /// The sound to transcribe: what plays by default. Commentary and other languages sit beside it switched off, or as
    /// alternatives of which one plays. Several that play together are all heard: a screen recording can keep the
    /// microphone apart from the Mac's own sound.
    static func audioTracks(of asset: AVAsset) async throws -> [AVAssetTrack] {
        let audio = try await asset.loadTracks(withMediaType: .audio)
        var playing: [AVAssetTrack] = []
        for track in audio where try await track.load(.isEnabled) { playing.append(track) }
        guard playing.count > 1 else { return Array((playing.isEmpty ? audio : playing).prefix(1)) }
        guard try await asset.loadMediaSelectionGroup(for: .audible) == nil else { return Array(playing.prefix(1)) }
        var heard: [AVAssetTrack] = []
        for track in playing where try await track.load(.isDecodable) { heard.append(track) }
        return heard.isEmpty ? Array(playing.prefix(1)) : heard
    }

    /// The picture that shows by default. Chapter images are switched off, and a cover is one JPEG or PNG: neither is a video.
    static func videoTrack(in tracks: [AVAssetTrack]) async throws -> AVAssetTrack? {
        for track in tracks where track.mediaType == .video {
            let (isEnabled, formats, rate, range) = try await track.load(.isEnabled, .formatDescriptions, .nominalFrameRate, .timeRange)
            let isStill = formats.allSatisfy { ["jpeg", "png"].contains(codec($0)) } && Double(rate) * range.duration.seconds < 1.5
            if isEnabled, !isStill { return track }
        }
        return nil
    }

    /// What a track is encoded as, to say why it can't be played: "VP9 video".
    static func kind(of track: AVAssetTrack) async -> String? {
        guard let codec = try? await track.load(.formatDescriptions).first.map(codec), !codec.isEmpty else { return nil }
        let names = ["vp08": "VP8", "vp09": "VP9", "av01": "AV1", "dtsc": "DTS", "apac": "Apple spatial"]
        return "\(names[codec] ?? codec) \(track.mediaType == .video ? "video" : "audio")"
    }

    /// A format's four letters, or "" when they aren't letters.
    private static func codec(_ format: CMFormatDescription) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: format.mediaSubType.rawValue >> $0) }
        guard bytes.allSatisfy({ (0x20..<0x7F).contains($0) }) else { return "" }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    /// How the file starts. Throws when it isn't a file with something in it.
    private static func header(of url: URL) throws -> Data {
        let name = url.lastPathComponent
        guard FileManager.default.fileExists(atPath: url.path) else { throw RecordingError.mediaMissing(name) }
        let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey])
        guard values?.isRegularFile == true else { throw RecordingError.notAFile(name) }
        guard let file = try? FileHandle(forReadingFrom: url), let start = try? file.read(upToCount: 256) ?? Data() else {
            throw RecordingError.unreadable(name)
        }
        guard !start.isEmpty else { throw RecordingError.nothingToPlay(name) }
        return start
    }

    /// A container, known by a file's first bytes.
    private struct Format {
        /// What to tell AVFoundation it is; nil when AVFoundation can't open it at all.
        var mime: String?
        /// What to call one that can't be opened.
        var kind: String?
        /// Names AVFoundation already opens it by.
        var extensions: Set<String> = []

        init?(_ header: Data) {
            let bytes = [UInt8](header)
            func has(_ text: String, at offset: Int = 0) -> Bool { bytes.dropFirst(offset).starts(with: text.utf8) }
            if has("ftyp", at: 4) || ["moov", "mdat", "wide", "free", "skip"].contains(where: { has($0, at: 4) }) {
                mime = has("ftyp", at: 4) && !has("qt  ", at: 8) ? "video/mp4" : "video/quicktime"
                extensions = ["mp4", "m4a", "m4b", "m4p", "m4r", "m4v", "mov", "qt", "3gp", "3g2"]
            } else if ["RIFF", "RF64", "BW64"].contains(where: { has($0) }), has("WAVE", at: 8) {
                (mime, extensions) = ("audio/vnd.wave", ["wav", "wave", "bwf"])
            } else if has("FORM"), has("AIF", at: 8) {
                (mime, extensions) = ("audio/aiff", ["aif", "aiff", "aifc"])
            } else if has("caff") {
                (mime, extensions) = ("audio/x-caf", ["caf"])
            } else if has("fLaC") {
                (mime, extensions) = ("audio/flac", ["flac"])
            } else if has("OggS") {
                (mime, extensions) = ("audio/ogg", ["ogg", "oga", "opus"])
            } else if has("#!AMR") {
                (mime, extensions) = ("audio/AMR", ["amr"])
            } else if bytes.count > 188, bytes[0] == 0x47, bytes[188] == 0x47 {
                (mime, extensions) = ("video/mp2t", ["ts", "mts", "m2ts"])
            } else if bytes.count > 1, bytes[0] == 0xFF, bytes[1] & 0xF6 == 0xF0 {
                (mime, extensions) = ("audio/aac", ["aac"])
            } else if has("ID3") || bytes.count > 1 && bytes[0] == 0xFF && bytes[1] & 0xE0 == 0xE0 {
                (mime, extensions) = ("audio/mpeg", ["mp3", "mp2", "mpga"])
            } else if bytes.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) {
                kind = String(decoding: bytes, as: UTF8.self).contains("webm") ? "WebM media" : "Matroska media"
            } else if has("RIFF"), has("AVI ", at: 8) {
                kind = "AVI media"
            } else if bytes.starts(with: [0x30, 0x26, 0xB2, 0x75]) {
                kind = "Windows Media"
            } else if has("FLV") {
                kind = "Flash media"
            } else {
                return nil
            }
        }
    }
}
