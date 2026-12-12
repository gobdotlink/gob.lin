import Foundation
import GoblinMeetings

/// The UserDefaults the review and settings surfaces share with the recording side. Kept apart from
/// `MeetingsController.swift` so the two can change independently.
extension MeetingsController {
    /// The one-time setup sheet has been through, so turning Meetings on again doesn't show it.
    static let setupFinishedKey = "meetings.setupFinished"

    typealias CallPolicy = AppPolicy

    /// One row of "When a call starts": a native call app, or every browser at once.
    struct CallAppRow: Identifiable, Hashable {
        let name: String
        let bundleIDs: [String]
        var detail: String?
        var id: String { name }
        /// The bundle to draw the icon from.
        var iconBundleID: String { bundleIDs[0] }
    }

    static var callAppRows: [CallAppRow] {
        let native = CallApp.known.filter { $0.kind == .native }.map { CallAppRow(name: $0.name, bundleIDs: $0.bundleIDs) }
        let browsers = CallApp.known.filter { $0.kind == .browser }.flatMap(\.bundleIDs)
        return native + [CallAppRow(name: "Meetings in a browser", bundleIDs: browsers,
                                    detail: "Chrome, Safari, Arc and others, when the tab looks like a meeting.")]
    }

    /// Settings and the empty library show the same rules, including automatic recording.
    var recordingPolicySummary: String {
        let rows = Self.callAppRows
        let automatic = rows.filter { policy(for: $0) == .always }
        let ignored = rows.filter { policy(for: $0) == .never }
        let mixed = rows.filter { policy(for: $0) == nil }
        if automatic.isEmpty && ignored.isEmpty && mixed.isEmpty { return "Ask before recording every call." }
        var rules = [String]()
        if !automatic.isEmpty { rules.append("Record automatically in \(automatic.map(\.name).formatted(.list(type: .and))).") }
        if !ignored.isEmpty { rules.append("Never record in \(ignored.map(\.name).formatted(.list(type: .and))).") }
        for row in mixed {
            let records = row.bundleIDs.contains { policy(for: $0) == .always }
            rules.append("Mixed rules for \(row.name)." + (records ? " Some apps record automatically." : ""))
        }
        if rows.contains(where: { policy(for: $0) == .ask }) { rules.append("Ask in other apps.") }
        return rules.joined(separator: " ")
    }

    var initialSetupChoices: SystemAudioAccess.SetupChoices {
        .init(writeNotes: notes.consented && notes.afterEachCall, rememberVoices: rememberVoices)
    }

    var setupFinished: Bool {
        get { defaults.bool(forKey: Self.setupFinishedKey) }
        set { objectWillChange.send(); defaults.set(newValue, forKey: Self.setupFinishedKey) }
    }

    /// Settings › Meeting Recording › Keep shared screens: off until turned on, since it needs Screen Recording.
    static let keepScreensKey = "meetings.keepScreens"
    /// Settings › Meeting Recording › Include my own shares: on unless turned off.
    static let includeOwnSharesKey = "meetings.includeOwnShares"

    /// Keep shared screens was turned on before Screen Recording was allowed: it goes on once access is confirmed,
    /// on the launch after a reopen too.
    static let keepScreensPendingKey = "meetings.keepScreensPending"

    var keepScreens: Bool {
        get { defaults.bool(forKey: Self.keepScreensKey) }
        set { objectWillChange.send(); defaults.set(newValue, forKey: Self.keepScreensKey) }
    }

    var keepScreensPending: Bool {
        get { defaults.bool(forKey: Self.keepScreensPendingKey) }
        set { objectWillChange.send(); defaults.set(newValue, forKey: Self.keepScreensPendingKey) }
    }

    /// The switch: on only with Screen Recording allowed.
    var keepsScreensNow: Bool { keepScreens && ScreenRecordingAccess.shared.granted }

    /// Settings' switch. Turned on without Screen Recording it saves nothing yet: it starts the walk through System
    /// Settings, and the setting goes on once access is confirmed.
    func setKeepScreens(_ on: Bool) {
        let access = ScreenRecordingAccess.shared
        access.refresh()
        if on, !access.granted {
            keepScreensPending = true
            access.list()
            return
        }
        keepScreens = on
        keepScreensPending = false
        if !on { access.reset() }
    }

    /// Reads Screen Recording again (gob.lin came forward, a window became key, a recording started); a turn-on that
    /// was waiting for it goes through.
    func checkScreenRecording(cameForward: Bool = false) {
        let access = ScreenRecordingAccess.shared
        if cameForward { access.cameForward() } else { access.refresh() }
        if access.granted, keepScreensPending {
            keepScreens = true
            keepScreensPending = false
        }
    }

    /// Your own shares are found in the system log (`ShareLog`), which only an administrator account can read: the
    /// admin group, gid 80, among this process's groups. Read once; an account's admin rights change only at login.
    static let canReadShareLog: Bool = {
        let count = getgroups(0, nil)
        var groups = [gid_t](repeating: 0, count: Int(max(count, 0)))
        return getgroups(count, &groups) >= 0 && groups.contains(80)
    }()

    /// Kept only where the system log can be read; the setting itself is left as it was.
    var includeOwnShares: Bool {
        get { (defaults.object(forKey: Self.includeOwnSharesKey) as? Bool ?? true) && Self.canReadShareLog }
        set { objectWillChange.send(); defaults.set(newValue, forKey: Self.includeOwnSharesKey) }
    }

    /// An individual app can have its own rule from an earlier setup or a declined offer.
    func policy(for row: CallAppRow) -> CallPolicy? {
        let first = policy(for: row.bundleIDs[0])
        return row.bundleIDs.dropFirst().allSatisfy { policy(for: $0) == first } ? first : nil
    }

    func setPolicy(_ policy: CallPolicy, for row: CallAppRow) {
        objectWillChange.send()
        for bundleID in row.bundleIDs { setPolicy(policy, for: bundleID) }
    }
}

extension MeetingsController.AppPolicy {
    var title: String {
        switch self {
        case .ask: "Ask"
        case .always: "Always"
        case .never: "Never"
        }
    }
}

extension Notification.Name {
    /// A meeting's names, audio or existence changed from the Meetings page, so counts elsewhere refresh.
    static let meetingsEdited = Notification.Name("app.goblin.meetings.edited")
    /// A checkbox changed the notes to sync, but no meeting summary or badge changed.
    static let meetingActionItemChanged = Notification.Name("app.goblin.meetings.actionItemChanged")
}
