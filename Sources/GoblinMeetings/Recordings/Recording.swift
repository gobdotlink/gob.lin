import Foundation

/// Something brought in to read, search and play back: a file someone dropped, or media fetched from a link. Kept in
/// a folder of its own under `RecordingStore.root`, away from meetings, so meeting sync, People and automatic meeting
/// notes never see it. Connected AI apps do only once the person lets them (`MCPLibraryAccess`).
public struct Recording: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    public var title: String
    public var addedAt: Date
    public var source: RecordingSource
    /// What the media holds, once it has been opened; nil before.
    public var media: RecordingMediaFacts?
    /// The source's own chapters, such as a video page's. Hints for the summary, never evidence.
    public var chapters: [RecordingChapter]?
    public var download: RecordingWork
    public var transcript: RecordingWork
    public var pictures: RecordingWork
    public var summary: RecordingWork
    /// The person typed the title, so nothing found later replaces it.
    public var titled: Bool
    /// Its format and topics; nil until a summary or the person gives it some.
    public var categories: RecordingCategories?

    public init(id: UUID = UUID(), title: String, addedAt: Date = Date(), source: RecordingSource) {
        self.id = id
        self.title = title
        self.addedAt = addedAt
        self.source = source
        download = RecordingWork(source.link == nil ? .done : .waiting)
        transcript = RecordingWork(.waiting)
        pictures = RecordingWork(.waiting)
        summary = RecordingWork(.none)
        titled = false
    }

    public subscript(_ stage: RecordingStage) -> RecordingWork {
        get {
            switch stage {
            case .download: download
            case .transcript: transcript
            case .pictures: pictures
            case .summary: summary
            }
        }
        set {
            switch stage {
            case .download: download = newValue
            case .transcript: transcript = newValue
            case .pictures: pictures = newValue
            case .summary: summary = newValue
            }
        }
    }

    /// Work the background worker still has to do. The summary is asked for separately.
    public var isUnfinished: Bool { [download, transcript, pictures].contains { $0.status == .waiting || $0.status == .running } }

    /// Adding its link again fetches it again when that failed. When someone stopped it, only a person's asking does. The
    /// later stages don't say who stopped them: a failed fetch cancels them too.
    public func fetchesAgain(askedByPerson: Bool) -> Bool { download.status == .failed || (askedByPerson && download.status == .cancelled) }

    /// Asks for `stages`, for one save. When a signed job is what fetches it again, its download limit is saved with that,
    /// and that `page` is all it takes, since the job's own link is gone after a quit.
    public mutating func wait(for stages: Set<RecordingStage>, link: RecordingLink? = nil) {
        for stage in stages { self[stage] = RecordingWork(.waiting) }
        if stages.contains(.download), let signed = link?.saved, signed.automatic == true {
            source.link?.automatic = true
            source.link?.needsFreshLink = signed.needsFreshLink
        }
    }
}

/// The work done on a recording, in the order it runs.
public enum RecordingStage: String, Codable, Sendable, CaseIterable {
    case download, transcript, pictures, summary
}

/// Machine-readable, privacy-safe failure classification for import requests and core recording stages.
/// Never carries raw URLs, file paths, titles or external tool output.
public enum RecordingFailureCode: String, Codable, Sendable, Equatable {
    case appNotRunning = "app_not_running"
    case appTimeout = "app_timeout"
    case importsDisabled = "imports_disabled"
    case invalidSignature = "invalid_signature"
    case invalidRequest = "invalid_request"
    case queueFull = "queue_full"
    case declined
    case notFound = "not_found"
    case cancelled
    case unusable
    case privateMedia = "private_media"
    case mediaUnavailable = "media_unavailable"
    case authRequired = "auth_required"
    case geoRestricted = "geo_restricted"
    case protectedMedia = "protected_media"
    case liveStream = "live_stream"
    case unsupportedMedia = "unsupported_media"
    case mediaTooLarge = "media_too_large"
    case exceedsLimit = "exceeds_limit"
    case freshLinkNeeded = "fresh_link_needed"
    case rateLimited = "rate_limited"
    case networkError = "network_error"
    case toolUnavailable = "tool_unavailable"
    case noSpace = "no_space"
    case downloadFailed = "download_failed"
    case damagedMedia = "damaged_media"
    case mediaMissing = "media_missing"
    case processingFailed = "processing_failed"
    case noContent = "no_content"

    public var isRetryable: Bool {
        switch self {
        case .appNotRunning, .appTimeout, .importsDisabled, .queueFull, .liveStream, .rateLimited, .networkError,
             .toolUnavailable, .noSpace, .downloadFailed, .processingFailed:
            true
        case .invalidSignature, .invalidRequest, .declined, .notFound, .cancelled, .unusable, .privateMedia,
             .mediaUnavailable, .authRequired, .geoRestricted, .protectedMedia, .unsupportedMedia, .mediaTooLarge,
             .exceedsLimit, .freshLinkNeeded, .damagedMedia, .mediaMissing, .noContent:
            false
        }
    }

    public static func classify(_ error: any Error, stage: RecordingStage) -> RecordingFailureCode {
        if let cocoa = error as? CocoaError, cocoa.code == .fileWriteOutOfSpace { return .noSpace }
        if let recording = error as? RecordingError { return recording.failureCode(for: stage) }
        return stage == .download ? .downloadFailed : .processingFailed
    }
}

/// Where one stage stands.
public struct RecordingWork: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable {
        /// Never asked for (a summary nobody wrote).
        case none
        case waiting, running, done
        /// Nothing to do: no sound to transcribe, or no picture to look at. `message` says which.
        case skipped
        case failed, cancelled
    }

    public var status: Status
    /// Why it was skipped or failed, as a sentence to show.
    public var message: String?
    /// Safe machine-readable cause when a core stage failed; nil for summaries and non-failure states.
    public var failureCode: RecordingFailureCode?

    public init(_ status: Status, message: String? = nil, failureCode: RecordingFailureCode? = nil) {
        self.status = status
        self.message = message
        self.failureCode = failureCode
    }

    /// Can be asked for again.
    public var canRetry: Bool { status == .failed || status == .cancelled }
}

public struct RecordingSource: Codable, Sendable, Equatable {
    /// The file's own name, or the link's site ("YouTube", "example.com").
    public var name: String
    /// The person's own file; nil for a link.
    public var file: File?
    /// Where fetched media came from; nil for a file.
    public var link: Link?

    public init(name: String, file: File? = nil, link: Link? = nil) {
        self.name = name
        self.file = file
        self.link = link
    }

    /// A reference to the person's file. gob.lin reads it where it is, and never moves, changes or deletes it.
    public struct File: Codable, Sendable, Equatable {
        public var bookmark: Data
        public var path: String
        public var bytes: Int
        public var modified: Date
        public var sampleDigest: Data?

        public init(bookmark: Data, path: String, bytes: Int, modified: Date) {
            self.bookmark = bookmark
            self.path = path
            self.bytes = bytes
            self.modified = modified
        }
    }

    public struct Link: Codable, Sendable, Equatable {
        /// Names the media wherever the link was copied from ("youtube:dQw4w9WgXcQ"), so one video is one recording.
        public var identity: String
        /// Safe to keep and open: a watch page, or a media address without its query.
        public var page: URL
        /// The address had a query, which can hold a secret, so it wasn't kept. Fetching again after a relaunch
        /// needs the link pasted again.
        public var needsFreshLink: Bool
        /// Added by a signed job, so its picture is limited each time it's fetched, also after a quit.
        public var automatic: Bool?
        /// Where the link asked playback to start, in seconds.
        public var startAt: Double?
        public var channel: String?
        /// The fetched media's file name inside the recording's folder; nil before it's fetched and after it's removed.
        public var mediaFile: String?
        /// Fetching the media again restarts its retention period.
        public var fetchedAt: Date?

        public init(identity: String, page: URL, needsFreshLink: Bool = false, startAt: Double? = nil, channel: String? = nil,
                    mediaFile: String? = nil) {
            self.identity = identity
            self.page = page
            self.needsFreshLink = needsFreshLink
            self.startAt = startAt
            self.channel = channel
            self.mediaFile = mediaFile
        }

        /// The page at a moment, for a site whose links take a time.
        public func page(at seconds: Double) -> URL {
            guard identity.hasPrefix("youtube:"), var parts = URLComponents(url: page, resolvingAgainstBaseURL: false) else { return page }
            parts.queryItems = (parts.queryItems ?? []).filter { $0.name != "t" } + [URLQueryItem(name: "t", value: "\(max(0, Int(seconds)))s")]
            return parts.url ?? page
        }
    }
}

/// What the media holds. Times everywhere are seconds from the start of playback.
public struct RecordingMediaFacts: Codable, Sendable, Equatable {
    public var duration: Double
    public var hasAudio: Bool
    public var hasVideo: Bool
    /// As shown, after the file's own rotation. 0 without a picture.
    public var width: Int
    public var height: Int

    public init(duration: Double, hasAudio: Bool, hasVideo: Bool, width: Int = 0, height: Int = 0) {
        self.duration = duration
        self.hasAudio = hasAudio
        self.hasVideo = hasVideo
        self.width = width
        self.height = height
    }
}

public struct RecordingChapter: Codable, Sendable, Equatable {
    public var title: String
    public var start: Double

    public init(title: String, start: Double) {
        self.title = title
        self.start = start
    }
}

/// What was said, on the media's own clock.
public struct RecordingTranscript: Codable, Sendable, Equatable {
    /// `label` is the voice as separated ("Speaker 1"); `speaker` is the same until the person names it. Turns hold no
    /// "You": nobody in an import is known to be the person who brought it in. `track` is always `.system`.
    public var turns: [TranscriptTurn]
    /// The speech engine's identifier.
    public var engine: String
    /// False when the engine gives no word times: a line's times are then its whole chunk's.
    public var hasWordTimes: Bool
    /// Why voices weren't told apart, as a sentence; nil when they were.
    public var speakersNote: String?
    /// Says that words are missing, as a sentence; nil when none are known to be.
    public var missingNote: String?
    public var createdAt: Date

    public init(turns: [TranscriptTurn], engine: String, hasWordTimes: Bool, speakersNote: String? = nil, createdAt: Date = Date()) {
        self.turns = turns
        self.engine = engine
        self.hasWordTimes = hasWordTimes
        self.speakersNote = speakersNote
        self.createdAt = createdAt
    }

    /// Voices in the order they first spoke.
    public var labels: [String] {
        turns.reduce(into: []) { labels, turn in
            let label = turn.label ?? turn.speaker
            if !labels.contains(label) { labels.append(label) }
        }
    }

    /// The voices someone can name: the ones told apart, even when that came to one. None when they couldn't be, since
    /// "Speaker 1" then stands for everyone.
    public var voices: [String] { speakersNote == nil ? labels : [] }

    /// What isn't a voice, as shown: neither a name nor one still waiting for a name.
    static func notVoice(_ shown: String) -> String { "\(shown) (not a voice)" }

    /// Whether text of it says who's talking: more than one voice, or one with a name.
    var showsSpeakers: Bool { labels.count > 1 || turns.contains { $0.speaker != $0.label ?? $0.speaker } }
}

/// A recording's transcript without its words' times, as `SpokenTurn` is a meeting's turn: it can't be encoded either. What
/// `RecordingTranscript` can't read, this can't, but for what is in the lists of words.
struct SpokenRecording: Decodable {
    var turns: [SpokenTurn]
    var engine: String
    var hasWordTimes: Bool
    var speakersNote: String?
    var missingNote: String?
    var createdAt: Date
}

/// A picture kept from a video, with every stretch it was showing.
public struct RecordingMoment: Codable, Sendable, Equatable, Hashable, Identifiable {
    /// 1, 2, 3… Never reused within a recording: summaries cite a picture by it.
    public var id: Int
    /// The image's name inside frames/.
    public var file: String
    /// The kept frame's own time, which can be later than the first span's start.
    public var at: Double
    /// Each time it was on screen, first showing first.
    public var spans: [MeetingScreen.Span]
    public var width: Int
    public var height: Int
    public var reason: Reason
    /// The text on it, read on this Mac; nil until read, "" when there is none.
    public var text: String?

    public enum Reason: String, Codable, Sendable {
        /// The picture after a cut or a new screen, once it settled.
        case scene
        /// On screen only briefly before the picture went back or moved on.
        case brief
        /// Part of an otherwise still screen changed.
        case change
        /// Kept so a long stretch isn't left without a picture.
        case coverage
        /// The person kept it from playback. Never pruned.
        case marked
        /// Looked up for a summary, between two moments already kept.
        case inspected
    }

    public init(id: Int, file: String, at: Double, spans: [MeetingScreen.Span], width: Int, height: Int, reason: Reason, text: String? = nil) {
        self.id = id
        self.file = file
        self.at = at
        self.spans = spans
        self.width = width
        self.height = height
        self.reason = reason
        self.text = text
    }

    public static func fileName(for id: Int) -> String { String(format: "%04d.heic", id) }
}

/// What a recording says and shows, written by the notes model the person chose. Every time in it was looked up from
/// a line or a picture gob.lin has; the model never writes a time itself.
public struct RecordingSummary: Codable, Sendable, Equatable {
    public var title: String?
    public var overview: String
    public var keyPoints: [Point]
    public var chapters: [Chapter]
    public var written: Provenance

    public init(title: String?, overview: String, keyPoints: [Point], chapters: [Chapter], written: Provenance) {
        self.title = title
        self.overview = overview
        self.keyPoints = keyPoints
        self.chapters = chapters
        self.written = written
    }

    public struct Point: Codable, Sendable, Equatable, Hashable {
        /// Can hold speaker tokens in brackets ("[S2]"); see `Provenance.speakers`.
        public var text: String
        /// Where to play from; nil when the model cited nothing that exists.
        public var at: Double?
        /// The picture it rests on, by `RecordingMoment.id`.
        public var moment: Int?

        public init(text: String, at: Double?, moment: Int? = nil) {
            self.text = text
            self.at = at
            self.moment = moment
        }
    }

    public struct Chapter: Codable, Sendable, Equatable, Hashable {
        public var title: String
        public var start: Double
        public var end: Double
        public var points: [Point]
        /// Pictures that illustrate it, by `RecordingMoment.id`, in the order to show them. The person can take one out.
        public var moments: [Int]

        public init(title: String, start: Double, end: Double, points: [Point], moments: [Int]) {
            self.title = title
            self.start = start
            self.end = end
            self.points = points
            self.moments = moments
        }
    }

    public struct Provenance: Codable, Sendable, Equatable {
        /// `NotesTool` raw value.
        public var tool: String
        public var model: String?
        public var effort: String?
        public var style: NotesStyle
        public var ask: String?
        public var createdAt: Date
        /// Of the run that wrote it, without an unfinished one before.
        public var seconds: Double
        /// Requests made and pictures sent, contact sheets counted once each, with those of answers used again.
        public var requests: Int
        public var images: Int
        /// `RecordingStore.evidenceRevision` when it was written; a different one now means the summary is out of date.
        public var evidence: String
        /// Token ("S2") → the voice's label.
        public var speakers: [String: String]
        /// Stretches no summary covers, because their part failed.
        public var gaps: [MeetingScreen.Span]
        public var promptVersion: Int

        public init(tool: String, model: String?, effort: String?, style: NotesStyle, ask: String?, createdAt: Date = Date(), seconds: Double,
                    requests: Int, images: Int, evidence: String, speakers: [String: String], gaps: [MeetingScreen.Span], promptVersion: Int) {
            self.tool = tool
            self.model = model
            self.effort = effort
            self.style = style
            self.ask = ask
            self.createdAt = createdAt
            self.seconds = seconds
            self.requests = requests
            self.images = images
            self.evidence = evidence
            self.speakers = speakers
            self.gaps = gaps
            self.promptVersion = promptVersion
        }
    }

    /// `[S2]` → the voice's current name.
    public func resolve(_ text: String, names: [String: String]) -> String {
        MeetingNotesPrompt.tokenPattern.matches(in: text).reversed().reduce(into: text) { result, match in
            guard let token = match.token, let label = written.speakers[token] else { return }
            result.replaceSubrange(match.range, with: names[label] ?? label)
        }
    }
}

/// How far a stage has got. A recording's transcript and pictures are worked on at the same time.
public struct RecordingProgress: Sendable, Equatable {
    public enum State: Sendable {
        /// Other recordings are at this stage.
        case waiting
        case running
        /// How it ended is saved.
        case ended
    }

    public var stage: RecordingStage
    /// Nil when the length isn't known.
    public var fraction: Double?
    /// What it's doing, when there's more to say than the stage ("Getting the speech model ready").
    public var detail: String?
    public var state: State

    public init(stage: RecordingStage, fraction: Double? = nil, detail: String? = nil, state: State = .running) {
        self.stage = stage
        self.fraction = fraction
        self.detail = detail
        self.state = state
    }
}

/// Asked between units of work, at most a second or so apart. Returns once the work may go on, so a dictation or a
/// meeting always goes first, and throws `CancellationError` once the job was cancelled.
public typealias RecordingPause = @Sendable () async throws -> Void

public enum RecordingError: Error, LocalizedError, Equatable {
    case notFound
    /// The original was moved, deleted or is on a disk that isn't connected.
    case mediaMissing(String)
    /// The file at that place is no longer the one that was transcribed.
    case mediaChanged(String)
    /// The file picked to reconnect isn't the same recording.
    case differentFile(String)
    case notAFile(String)
    case unreadable(String)
    case protected(String)
    /// The file name, and the kind of media it holds that this Mac can't play ("Ogg Vorbis audio").
    case unsupported(String, String?)
    case nothingToPlay(String)
    case damaged(String, at: Double?)
    case noSpace
    case noEvidence
    /// A voice no longer goes by the name it was recognized under, while a summary with that name was being written.
    case nameChanged
    case notALink
    case unsupportedLink(String, code: RecordingFailureCode? = nil)
    case freshLinkNeeded
    case downloaderMissing
    case download(String, code: RecordingFailureCode? = nil)
    case tooLarge(Int64)

    public func failureCode(for stage: RecordingStage) -> RecordingFailureCode {
        switch self {
        case .notFound: .notFound
        case .mediaMissing, .mediaChanged, .differentFile: .mediaMissing
        case .notAFile, .unreadable, .unsupported, .nothingToPlay: .unsupportedMedia
        case .protected: .protectedMedia
        case .damaged: .damagedMedia
        case .noSpace: .noSpace
        case .noEvidence: .noContent
        case .nameChanged: .cancelled
        case .notALink: .invalidRequest
        case .unsupportedLink(_, let code): code ?? .unsupportedMedia
        case .freshLinkNeeded: .freshLinkNeeded
        case .downloaderMissing: .toolUnavailable
        case .download(_, let code): code ?? (stage == .download ? .downloadFailed : .processingFailed)
        case .tooLarge: .mediaTooLarge
        }
    }

    public var errorDescription: String? {
        switch self {
        case .notFound: "That recording isn't here any more."
        case .mediaMissing(let name): "I can't find \(name). It was moved or deleted, or its disk isn't connected."
        case .mediaChanged(let name): "\(name) changed since I transcribed it. Add it again to use the new version."
        case .differentFile(let name): "\(name) isn't the same recording. Add it as a new one instead."
        case .notAFile(let name): "\(name) isn't a file I can open."
        case .unreadable(let name): "I couldn't open \(name)."
        case .protected(let name): "\(name) is copy-protected, so I can't read it."
        case .unsupported(let name, let kind): "I can't read \(name)" + (kind.map { ". It holds \($0), which macOS doesn't play." } ?? ". macOS doesn't play this kind of file.")
        case .nothingToPlay(let name): "\(name) has no sound or picture."
        case .damaged(let name, let at): "\(name) is damaged" + (at.map { " at \(WordAssembly.timestamp($0))." } ?? ".")
        case .noSpace: "There isn't enough free space on this Mac."
        case .noEvidence: "Nobody said anything I could make out, and there are no pictures, so there's nothing to summarize."
        case .nameChanged: "A speaker's name changed, so I stopped the summary before sending anything else."
        case .notALink: "That isn't a link I can open. Paste a web address that starts with https."
        case .unsupportedLink(let reason, _): reason
        case .freshLinkNeeded: "I didn't keep that link, because it can hold a password. Paste it again to fetch the recording."
        case .downloaderMissing: "I need yt-dlp to fetch videos from this site. Install it in Terminal with \(RecordingDownloader.installCommand), then try again."
        case .download(let reason, _): reason
        case .tooLarge(let limit): "That's over the \(ByteCountFormatter.string(fromByteCount: limit, countStyle: .file)) I fetch at once."
        }
    }
}
