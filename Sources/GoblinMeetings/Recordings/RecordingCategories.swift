import Foundation

/// What kind of recording it is. One this version doesn't know reads as `other`, so the recording itself still opens.
public enum RecordingFormat: String, Codable, Sendable, CaseIterable {
    case podcast, interview, review, tutorial, talk, news, documentary, vlog, entertainment, music, meeting, voiceMemo, screenRecording, other

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
    }

    public var title: String {
        switch self {
        case .voiceMemo: "Voice Memo"
        case .screenRecording: "Screen Recording"
        default: rawValue.capitalized
        }
    }
}

/// What a recording is and what it's about, to find it by. The notes model fills these in with the summary; what the
/// person set themselves stays through every summary after it.
public struct RecordingCategories: Codable, Sendable, Equatable {
    public var format: RecordingFormat?
    /// Names as shown, the main one first.
    public var topics: [String]
    /// The person chose the format, or took it away.
    public var formatEdited: Bool
    /// The person changed the topics.
    public var topicsEdited: Bool

    public init(format: RecordingFormat? = nil, topics: [String] = [], formatEdited: Bool = false, topicsEdited: Bool = false) {
        self.format = format
        self.topics = topics
        self.formatEdited = formatEdited
        self.topicsEdited = topicsEdited
    }

    /// The topics the notes model picks from. A fixed list, or one recording would be Games and the next Gaming.
    public static let standardTopics = [
        "Art & Design", "Business", "Cars", "Education", "Fashion", "Film & TV", "Finance", "Food", "Gaming", "Health", "History", "Home & DIY",
        "Music", "Nature", "News & Politics", "Relationships", "Science", "Sports", "Technology", "Travel",
    ]
    /// Most topics the notes model gives one recording.
    static let suggested = 3

    public var all: [RecordingCategory] { (format.map { [.format($0)] } ?? []) + topics.map(RecordingCategory.topic) }
    /// As shown: "Podcast", "Cars".
    public var words: [String] { all.map(\.title) }

    /// A topic as typed, tidied up, in the spelling `known` already has for it; nil when nothing is left.
    static func topic(_ typed: String, known: [String]) -> String? {
        // Trimmed after the cut too, or a topic cut at a space is never found again to take off.
        let typed = typed.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(40).trimmingCharacters(in: .whitespaces)
        return typed.isEmpty ? nil : known.first { $0.caseInsensitiveCompare(typed) == .orderedSame } ?? typed
    }
}

extension Recording {
    /// Takes what the notes model made of it, except where the person said otherwise. An answer with neither changes nothing.
    mutating func categorize(format: RecordingFormat?, topics: [String]) {
        guard format != nil || !topics.isEmpty else { return }
        var categories = categories ?? RecordingCategories()
        if !categories.formatEdited { categories.format = format }
        if !categories.topicsEdited { categories.topics = topics }
        self.categories = categories
    }
}

/// A format or a topic, to filter by.
public enum RecordingCategory: Hashable, Sendable {
    case format(RecordingFormat), topic(String)

    public var title: String {
        switch self {
        case .format(let format): format.title
        case .topic(let topic): topic
        }
    }

    public var isFormat: Bool { if case .format = self { true } else { false } }
}

/// Which recordings to list by category. One without categories is never hidden, and never among the ones picked.
public struct RecordingCategoryFilter: Equatable, Sendable {
    /// Any of the formats in it, and any of the topics.
    public private(set) var only: Set<RecordingCategory> = []
    /// None of these.
    public private(set) var hidden: Set<RecordingCategory> = []

    public init() {}

    public var isEmpty: Bool { only.isEmpty && hidden.isEmpty }

    public func matches(_ recording: Recording) -> Bool {
        let own = Set(recording.categories?.all ?? []), formats = only.filter(\.isFormat), topics = only.subtracting(formats)
        return own.isDisjoint(with: hidden) && [formats, topics].allSatisfy { $0.isEmpty || !own.isDisjoint(with: $0) }
    }

    /// Picks a category or lets it go. One that's picked is no longer hidden.
    public mutating func pick(_ category: RecordingCategory, _ on: Bool) {
        if on { only.insert(category); hidden.remove(category) } else { only.remove(category) }
    }

    /// Hides a category or brings it back. One that's hidden is no longer picked.
    public mutating func hide(_ category: RecordingCategory, _ on: Bool) {
        if on { hidden.insert(category); only.remove(category) } else { hidden.remove(category) }
    }

    /// Widens the filter as far as it takes to list a recording that was just asked for; nil for one that's only coming in.
    public mutating func show(_ recording: Recording?) {
        only = []
        if let recording, !matches(recording) { hidden = [] }
    }
}

/// The person's yes to summarizing new recordings by itself: when, to which notes model, and what was being worked on at
/// that moment. Turned off and on again, it's another one.
public struct RecordingSummaryConsent: Equatable, Sendable {
    public var since: Date
    /// The tool and model they were shown.
    public var model: String?
    public var working: Set<UUID>
    /// When notes would have gone to another model, which ended it: what came in later was never part of it.
    public var until: Date?

    public init(since: Date, until: Date? = nil, model: String?, working: Set<UUID> = []) {
        self.since = since
        self.until = until
        self.model = model
        self.working = working
    }

    /// Never what was already done when they said yes.
    public func covers(_ recording: Recording) -> Bool {
        (recording.addedAt > since && until.map { recording.addedAt <= $0 } ?? true) || working.contains(recording.id)
    }

    /// It's ready and nobody has tried to summarize it, so it gets its one try.
    public func wants(_ recording: Recording) -> Bool {
        let stages = [recording.download, recording.transcript, recording.pictures]
        return covers(recording) && recording.summary.status == .none && !recording.isUnfinished && !stages.contains(where: \.canRetry)
            && (recording.transcript.status == .done || recording.pictures.status == .done)
    }
}
