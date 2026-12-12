import CryptoKit
import Foundation

/// Local to this Mac. Only the field names and delivery status are kept unless the person also chose to save the text.
/// Separate from HistoryEntry because its entire JSON, including keys older builds don't know, syncs to iCloud.
public struct HistoryScreenContext: Codable, Sendable, Equatable {
    public enum Delivery: String, Codable, Sendable {
        case local, attempted, sent
    }

    public let fields: [DictationContext.Field]
    public let delivery: Delivery
    public let provider: String?
    private var saved: [String: String]?
    private var endpoint: Data?

    public init?(_ context: DictationContext?, settings: RewriteSettings, delivery: Delivery = .local) {
        guard let values = context?.promptFields, !values.isEmpty else { return nil }
        fields = DictationContext.Field.allCases.filter { values[$0.rawValue] != nil }
        self.delivery = delivery
        provider = delivery == .local ? nil : settings.deliveryName
        endpoint = delivery == .sent ? Self.recipient(settings) : nil
        saved = endpoint == nil ? nil : values
    }

    /// Recheck the global switches separately from the profile's cleanup level at capture time.
    public func authorizedForStorage(_ current: RewriteSettings) -> Self {
        guard isSaved else { return self }
        if current.enabled, current.keepsScreenContext, endpoint != nil, endpoint == Self.address(current) { return self }
        var metadata = self
        metadata.saved = nil
        metadata.endpoint = nil
        return metadata
    }

    public var isSaved: Bool { saved != nil }
    public func value(for field: DictationContext.Field) -> String? { saved?[field.rawValue] }

    /// Consent for another provider or a new custom server never carries an earlier dictation's context there.
    public func replay(for settings: RewriteSettings) -> DictationContext? {
        guard let saved, let endpoint, endpoint == Self.recipient(settings) else { return nil }
        return DictationContext(promptFields: saved)
    }

    private static func recipient(_ settings: RewriteSettings) -> Data? {
        guard settings.enabled, settings.cleanup != .none, settings.keepsScreenContext else { return nil }
        return address(settings)
    }

    private static func address(_ settings: RewriteSettings) -> Data? {
        guard let url = try? settings.endpoint() else { return nil }
        return Data(SHA256.hash(data: Data(url.absoluteString.utf8)))
    }
}

public struct DictationTimings: Codable, Sendable, Equatable {
    public var captureMilliseconds: Double
    public var trimMilliseconds: Double
    public var asrMilliseconds: Double
    public var rewriteMilliseconds: Double
    public var insertionMilliseconds: Double

    public init(captureMilliseconds: Double = 0, trimMilliseconds: Double = 0,
                asrMilliseconds: Double = 0, rewriteMilliseconds: Double = 0,
                insertionMilliseconds: Double = 0) {
        self.captureMilliseconds = captureMilliseconds
        self.trimMilliseconds = trimMilliseconds
        self.asrMilliseconds = asrMilliseconds
        self.rewriteMilliseconds = rewriteMilliseconds
        self.insertionMilliseconds = insertionMilliseconds
    }

    public var processingMilliseconds: Double {
        trimMilliseconds + asrMilliseconds + rewriteMilliseconds + insertionMilliseconds
    }
}

public struct HistoryEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var rawText: String
    public var finalText: String
    public var tone: String
    public var polished: Bool
    public var targetBundleIdentifier: String?
    public var targetApplicationName: String?
    /// The app frontmost when dictation started, whose dictionary scope applied; "" when none (gob.lin itself).
    /// It can differ from the target when text is delivered to the field focused at the end.
    public var dictionaryBundleIdentifier: String?
    /// The project detected where dictation started, for project-scoped terms; nil when none was found.
    public var dictionaryProject: String?
    public var createdAt: Date
    public var completedAt: Date
    public var audioDuration: Double
    public var wordCount: Int
    public var model: String
    public var latencies: DictationTimings
    public var starred: Bool
    public var processingWarning: String?
    /// The name of the cleanup profile it was written with, as shown; nil before profiles, or from a device without them.
    public var profile: String?
    /// That profile's ID: names can repeat, so reprocessing finds the profile by this.
    public var profileID: String?
    /// Post-paste edit observation, filled in after insertion when the target could be watched.
    public var editOutcome: EditOutcome?
    public var editDistance: Int?
    public var maximumEditDistance: Int?
    /// The pasted span's final text. Stored only when the outcome is `edited`:
    /// beyond the edit threshold the field may hold unrelated typing.
    public var editedText: String?
    /// The ID of the device that made this entry. Nil means it was made here, before devices were recorded,
    /// so every reader treats nil as this device.
    public var device: String?
    /// True when the device had no network connection as the take was made. Nil when it had one, or when the build
    /// that made the entry doesn't say.
    public var offline: Bool?
    public internal(set) var audioFilename: String?

    public init(id: UUID = UUID(), rawText: String, finalText: String, tone: String = "formal",
                polished: Bool = false, targetBundleIdentifier: String? = nil,
                targetApplicationName: String? = nil, dictionaryBundleIdentifier: String? = nil, dictionaryProject: String? = nil, createdAt: Date = Date(),
                completedAt: Date = Date(), audioDuration: Double = 0, model: String = "",
                latencies: DictationTimings = DictationTimings(), starred: Bool = false, processingWarning: String? = nil,
                profile: String? = nil, profileID: String? = nil, offline: Bool? = nil) {
        self.id = id
        self.rawText = rawText
        self.finalText = finalText
        self.tone = tone
        self.polished = polished
        self.targetBundleIdentifier = targetBundleIdentifier
        self.targetApplicationName = targetApplicationName
        self.dictionaryBundleIdentifier = dictionaryBundleIdentifier
        self.dictionaryProject = dictionaryProject
        self.createdAt = createdAt
        self.completedAt = completedAt
        self.audioDuration = audioDuration
        self.wordCount = finalText.split(whereSeparator: { $0.isWhitespace }).count
        self.model = model
        self.latencies = latencies
        self.starred = starred
        self.processingWarning = processingWarning
        self.profile = profile
        self.profileID = profileID
        self.offline = offline
        self.audioFilename = nil
    }
}

extension HistoryEntry {
    /// The app whose dictionary terms reprocessing should use. Entries saved before scopes fall back to the target.
    public var dictionaryScope: String? { dictionaryBundleIdentifier ?? targetBundleIdentifier }

    /// The app and project whose dictionary terms reprocessing should use.
    public var dictionaryContext: DictionaryScope { DictionaryScope(application: dictionaryScope, project: dictionaryProject) }
}

public struct HistoryRetention: Codable, Sendable, Equatable {
    public var maximumUnstarredCount: Int?
    public var maximumAgeDays: Int?

    public init(maximumUnstarredCount: Int? = nil, maximumAgeDays: Int? = nil) {
        self.maximumUnstarredCount = maximumUnstarredCount
        self.maximumAgeDays = maximumAgeDays
    }

    /// Whether this keeps something `other` trims: a limit raised or lifted. A synced History then fetches everything
    /// again, see `HistorySyncEngine.fetchAll()`.
    public func keepsMore(than other: HistoryRetention) -> Bool {
        func looser(_ new: Int?, _ old: Int?) -> Bool { old.map { old in new.map { $0 > old } ?? true } ?? false }
        return looser(maximumUnstarredCount, other.maximumUnstarredCount) || looser(maximumAgeDays, other.maximumAgeDays)
    }
}

public enum HistoryError: Error, LocalizedError, Sendable {
    case database(String)
    case unsupportedSchema(Int)
    case unsafeAudioPath
    case invalidRetention
    case entryNotFound
    case invalidAudioFile

    public var errorDescription: String? {
        switch self {
        case .database(let message): "History database: \(message)"
        case .unsupportedSchema(let version): "History was created by a newer gob.lin (schema \(version)). Update the app; your history has been left untouched."
        case .unsafeAudioPath: "History refused an audio path outside its data folder."
        case .invalidRetention: "Retention count must be zero or greater, and age must be at least one day."
        case .entryNotFound: "This dictation is no longer in History."
        case .invalidAudioFile: "The original capture must be a regular local file."
        }
    }
}
