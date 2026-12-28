import Foundation

/// What a connected AI app may use. Meetings follow Record meetings, or an explicit opt-in while Sync Meetings is on;
/// reading synced meetings, reading recordings and adding them each take their own yes, so an app connected earlier
/// gains nothing by itself.
public enum MCPLibraryAccess {
    /// Stored in the app's `UserDefaults.standard`, off until someone turns them on.
    public static let syncedMeetingsKey = "mcpSyncedMeetingsEnabled"
    public static let recordingsKey = "mcpRecordingsEnabled"
    /// Counts only while recordings can be read too.
    public static let importsKey = "mcpImportsEnabled"

    public enum Source: CaseIterable, Sendable { case meetings, recordings, imports }

    /// Why a source can't be used right now, for the model to pass on; nil when it can. Asked again for every request.
    public typealias Refusal = @Sendable (Source) -> String?

    /// Whether meetings are currently readable by connected AI apps and local export.
    public static func meetingsReadable(recordMeetings: Bool, syncMeetings: Bool, syncedMeetingsShared: Bool) -> Bool {
        recordMeetings || (syncMeetings && syncedMeetingsShared)
    }

    /// The app's answer, from its switches as they are now.
    public static func refusal(_ source: Source, meetings: Bool, recordings: Bool, imports: Bool, syncMeetings: Bool = false) -> String? {
        switch source {
        case .meetings:
            if meetings { return nil }
            if syncMeetings {
                return "Meetings aren't shared with AI apps. Turn on Let AI apps read meetings in gob.lin's Settings → Meeting Recording → AI apps, or turn on Record meetings."
            }
            return "Meetings is off in gob.lin, so I can't read meetings. Turn on Record meetings in gob.lin's Settings → Meeting Recording."
        case .recordings:
            return recordings ? nil : "Recordings aren't shared with AI apps. Turn on Let AI apps read recordings in gob.lin's Settings → Meeting Recording → AI apps."
        case .imports:
            return imports ? nil : "AI apps can't add recordings. Turn on Let AI apps add recordings in gob.lin's Settings → Meeting Recording → AI apps."
        }
    }
}

/// What the recording and search tools work with. The closures are asked, never remembered: a switch can go off mid-session.
struct MCPLibraryContext: Sendable {
    let recordings: RecordingStore
    let search: LibrarySearch
    let meetingsEnabled: @Sendable () -> Bool
    let recordingsEnabled: @Sendable () -> Bool
    let importsEnabled: @Sendable () -> Bool
    /// Why a source that's off is off, as this server says it: the app names its switches, the CLI its options.
    var refusal: MCPLibraryAccess.Refusal = { MCPLibraryAccess.refusal($0, meetings: false, recordings: false, imports: false) }
}
