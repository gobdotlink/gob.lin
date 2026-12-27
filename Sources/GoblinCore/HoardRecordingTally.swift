import Foundation

/// Local, opaque source keys survive deletion; only the count and finds travel with Hoard sync.
public struct HoardRecordingTally: Codable, Sendable, Equatable {
    public var salt = UUID().uuidString
    public var started = false
    /// File metadata stamps only, so unchanged evidence is never decoded again.
    public var checked: [String: String] = [:]
    public private(set) var counted: Set<String> = []
    public private(set) var formats: [String: String] = [:]
    public private(set) var sources: Set<String> = []
    public private(set) var found: Set<HoardSecret> = []
    public var count: Int { counted.count }

    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        salt = try values.decodeIfPresent(String.self, forKey: .salt) ?? UUID().uuidString
        checked = try values.decodeIfPresent([String: String].self, forKey: .checked) ?? [:]
        started = try values.decodeIfPresent(Bool.self, forKey: .started) ?? false
        counted = try values.decodeIfPresent(Set<String>.self, forKey: .counted) ?? []
        formats = try values.decodeIfPresent([String: String].self, forKey: .formats) ?? [:]
        sources = try values.decodeIfPresent(Set<String>.self, forKey: .sources) ?? []
        found = HoardSecret.known(try values.decodeIfPresent([String].self, forKey: .found))
    }

    public mutating func add(key: String, usable: Bool, link: Bool, format: String?, silentText: Bool, keptPicture: Bool) {
        guard usable else { return }
        counted.insert(key)
        sources.insert(link ? "link" : "file")
        if sources.count == 2 { found.insert(.tapeWire) }
        if silentText { found.insert(.silentFilm) }
        if keptPicture { found.insert(.freezeFrame) }
        // Each source keeps its last qualifying format; an untagged duplicate cannot erase it.
        if let format, format != "other", !format.isEmpty, formats[key] != format {
            formats[key] = format
            if !found.contains(.cabinet), Set(formats.values).count >= 4 { found.insert(.cabinet) }
        }
    }
}
