import Combine
import Foundation
import GoblinCore
import GoblinMeetings

/// Sync Meetings on the Mac: the Settings switch and its status. The syncing itself runs through History's iCloud
/// engine, which `HistorySyncModel` owns; this says when meetings go with it, tells it when something changed here, and
/// refreshes Meetings and People when something arrives.
@MainActor
final class MeetingsSyncModel: ObservableObject {
    @Published private(set) var isOn = false
    @Published private(set) var status: HistorySyncStatus = .off
    /// Shown only in builds signed for gob.lin's iCloud container, like Sync History.
    var isAvailable: Bool { previewing || host.isAvailable }
    var onEnabledChanged: (@MainActor () -> Void)?
    private let sync: MeetingsSync
    private let host: HistorySyncModel
    private let meetings: MeetingsController
    private var subscriptions: Set<AnyCancellable> = []
    private var previewing = false

    init(meetings: MeetingsController, host: HistorySyncModel) {
        self.meetings = meetings
        self.host = host
        sync = MeetingsSync(store: meetings.library.store)
        host.library = { [weak self] in self.flatMap { $0.isOn ? $0.sync : nil } }
    }

    /// At launch, before History's engine starts: reads the switch, and listens for what changes here and in iCloud.
    func start() async {
        guard host.isAvailable else { return }
        isOn = await sync.isEnabled()
        status = await sync.status()
        Task { [weak self, updates = sync.updates] in
            for await update in updates {
                switch update {
                case .status(let status): self?.show(status)
                case .meetingsChanged, .peopleChanged:
                    // The list, People, and any open meeting's page.
                    self?.meetings.refreshList()
                    NotificationCenter.default.post(name: .meetingsEdited, object: nil)
                }
            }
        }
        // A meeting finished processing, or one was renamed, starred, deleted, given names, notes or corrections, or
        // People changed. What changed is found by looking, so a refresh after something arrived costs one look.
        Publishers.Merge4(meetings.$meetings.map { _ in () }, meetings.$people.map { _ in () },
                          NotificationCenter.default.publisher(for: .meetingsEdited).map { _ in () },
                          NotificationCenter.default.publisher(for: .meetingActionItemChanged).map { _ in () })
            .debounce(for: .seconds(2), scheduler: RunLoop.main)
            .sink { [weak self] in self?.host.libraryChanged() }
            .store(in: &subscriptions)
    }

    func hasICloudCopy(of meetingID: String) async -> Bool { await sync.hasICloudCopy(of: meetingID) }

    func setOn(_ on: Bool) async {
        guard host.isAvailable, on != isOn else { return }
        do { try await sync.setEnabled(on) } catch { return }
        isOn = on
        status = on ? .syncing : .off
        onEnabledChanged?()
        await host.restart()
    }

    /// For screenshots: shows `status` as a running sync would, without CloudKit.
    func preview(_ status: HistorySyncStatus) {
        previewing = true
        isOn = ![.off, .purged, .differentAccount].contains(status)
        self.status = status
    }

    private func show(_ status: HistorySyncStatus) {
        // The engine stopping for a restart or at quit isn't the switch going off.
        if status == .off, isOn { return }
        self.status = status
        // Sync turned itself off; the status row says why.
        if status == .purged || status == .differentAccount {
            isOn = false
            onEnabledChanged?()
        }
    }
}
