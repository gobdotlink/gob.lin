import GoblinCore
import GoblinEngines
import GoblinMeetings
import SwiftUI

/// The Record pull-down, in the popover header beside ⋯ and in the Meetings toolbar. Idle, it offers the call on the mic,
/// a conversation in the room and the mic meetings record; while recording, Stop, Mark This, the Sidekick and, in person,
/// the mic. Every choice goes through `MeetingsController`, so it's held back exactly when the right-click menu's is.
struct MeetingRecordMenu: View {
    enum Placement { case popover, toolbar }

    @ObservedObject var meetings: MeetingsController
    @ObservedObject var microphones: MicrophonesModel
    let placement: Placement

    static let toggle = KeyboardShortcut("r", modifiers: [.control, .option])
    private static let markKey = KeyboardShortcut("m", modifiers: [.control, .option])

    var body: some View {
        if meetings.enabled {
            switch placement {
            case .popover:
                Menu { items } label: { popoverLabel }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(accessibilityLabel)
                    .help(help)
            case .toolbar:
                Menu { items } label: { toolbarLabel }
                    .accessibilityLabel(accessibilityLabel)
                    .help(help)
            }
        }
    }

    private var accessibilityLabel: String { meetings.recording.map { "Recording \($0.title)" } ?? "Record…" }

    private var help: String {
        meetings.isRecording ? "Stop, mark this moment, or show the Sidekick. \(MeetingHotkey.Shortcut.record.title) stops recording."
            : "Record a call or a conversation in the room (\(MeetingHotkey.Shortcut.record.title)). \(MeetingsController.consentLine)"
    }

    // MARK: Labels

    /// The size of ⋯ beside it: a record glyph and the pull-down chevron, or the reel while recording. The time stays in
    /// the recording module just below, so the header keeps its width.
    private var popoverLabel: some View {
        HStack(spacing: 4) {
            if meetings.isRecording {
                Reel().frame(width: 14, height: 14)
            } else {
                Image(systemName: "record.circle").font(.system(size: 14)).foregroundStyle(GoblinBrand.mossText)
            }
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
        }
        .padding(.leading, 7).padding(.trailing, 7)
        .frame(height: 28)
        .background(meetings.isRecording ? AnyShapeStyle(GoblinBrand.selection) : AnyShapeStyle(.quaternary), in: Capsule())
        .contentShape(Capsule())
    }

    /// A toolbar glyph on glass with the system's pull-down indicator; the time beside it while recording.
    @ViewBuilder private var toolbarLabel: some View {
        if let recording = meetings.recording {
            Label { Elapsed(start: recording.startedAt) } icon: { Image(systemName: "record.circle.fill") }
                .labelStyle(.titleAndIcon)
        } else {
            Label("Record…", systemImage: "record.circle")
        }
    }

    // MARK: Items

    @ViewBuilder private var items: some View {
        if let recording = meetings.recording {
            Button("Stop Recording") { meetings.stop() }.keyboardShortcut(Self.toggle)
            Button("Mark This") { meetings.mark() }.keyboardShortcut(Self.markKey)
            Button(meetings.sidekickVisible ? "Hide Sidekick" : "Show Sidekick") { meetings.setSidekickVisible(!meetings.sidekickVisible) }
            // A call's mic follows the call app unless one is picked; that's changed in the Sidekick.
            if recording.inPerson {
                Divider()
                microphoneMenu
            }
        } else {
            let call = meetings.callToRecord
            if let call {
                Button {
                    meetings.start(call)
                } label: {
                    Text("Record \(call.app.name) Call")
                    if let title = call.meetingTitle.map(MeetingDetector.cleanTitle) { Text(title) }
                }
                .keyboardShortcut(Self.toggle)
                .disabled(!meetings.canStart)
            }
            Button {
                meetings.startConversation()
            } label: {
                Text("Record Conversation")
                Text("In the room · \(roomMicrophone)")
            }
            .keyboardShortcut(call == nil ? Self.toggle : nil)
            .disabled(!meetings.canStart)
            Divider()
            microphoneMenu
        }
    }

    /// The Sidekick's mic choice, one preference for calls and the room: Same as the call (dictation's mic in person),
    /// then every mic.
    private var microphoneMenu: some View {
        let choices = MeetingMicrophoneChoices(preference: meetings.meetingMicrophone, devices: microphones.devices,
                                               same: sameTitle, sameSubtitle: sameSubtitle)
        return Menu {
            ForEach(Array(choices.rows.enumerated()), id: \.element.id) { index, row in
                Toggle(isOn: Binding(get: { row.checked }, set: { _ in meetings.meetingMicrophone = row.preference })) {
                    Text(row.title)
                    if let subtitle = row.subtitle { Text(subtitle) }
                }
                .disabled(!row.enabled)
                if index == 0 { Divider() }
            }
        } label: {
            Text("Microphone")
            Text(choices.current)
        }
    }

    /// "Same as Zoom" while a call is on the mic or recording, else "Same as Dictation".
    private var sameTitle: String {
        if let recording = meetings.recording { return recording.inPerson ? "Same as Dictation" : "Same as \(recording.app)" }
        return meetings.callToRecord.map { "Same as \($0.app.name)" } ?? "Same as Dictation"
    }

    /// The mic Same as… would use, when it's known: the recording's, or dictation's in the room.
    private var sameSubtitle: String? {
        if let recording = meetings.recording { return recording.microphone?.device.name }
        return meetings.callToRecord == nil ? microphones.inUse?.name : nil
    }

    /// What a conversation would record from: the picked mic while it's connected, else dictation's.
    private var roomMicrophone: String {
        // A mic the closed lid silences isn't recorded from, so it isn't named.
        if case .device(let entry) = meetings.meetingMicrophone,
           let device = MeetingMicrophone.match(entry, in: microphones.devices.filter { !$0.silencedByLid }) {
            return device.name
        }
        return microphones.inUse?.name ?? "your mic"
    }
}

/// A ring with a dot: recording, as the Sidekick's header shows it. Moss here, on the popover's light glass.
private struct Reel: View {
    var body: some View {
        Circle().strokeBorder(GoblinBrand.mossText, lineWidth: 1.5)
            .overlay(Circle().fill(GoblinBrand.mossText).frame(width: 3, height: 3))
            .frame(width: 9, height: 9)
            .accessibilityHidden(true)
    }
}

/// The rows of a meeting's mic menu, for the Sidekick and the Record menus: Same as the call (dictation's ranking in
/// person), a picked mic that's away, then every mic. One preference covers calls and the room.
struct MeetingMicrophoneChoices {
    struct Row: Identifiable {
        let id: String
        let title: String
        let subtitle: String?
        let checked: Bool
        let enabled: Bool
        /// What choosing it sets.
        let preference: MeetingMicrophonePreference
    }

    /// Same as… first, then the rest.
    let rows: [Row]
    /// The choice in a few words: the picked mic's name, else Same as….
    let current: String

    init(preference: MeetingMicrophonePreference, devices: [AudioInputDevice], same: String, sameSubtitle: String?) {
        var rows = [Row(id: "same", title: same, subtitle: preference == .sameAsCall ? sameSubtitle : nil,
                        checked: preference == .sameAsCall, enabled: true, preference: .sameAsCall)]
        let picked: MicrophoneRanking.Entry? = if case .device(let entry) = preference { entry } else { nil }
        let pickedDevice = picked.flatMap { MeetingMicrophone.match($0, in: devices) }
        // A picked mic that's away is still the choice, and wins again when it's back.
        if let picked, pickedDevice == nil {
            let lookalikes = devices.contains { picked.model != nil && $0.model == picked.model && $0.name == picked.name }
            rows.append(Row(id: "away-" + picked.uid, title: picked.name,
                            subtitle: lookalikes ? "More than one is connected. Pick one." : "Not connected",
                            checked: true, enabled: false, preference: .device(picked)))
        }
        for device in devices {
            rows.append(Row(id: device.uid, title: device.name, subtitle: device.silencedByLid ? "Silenced by the closed lid" : nil,
                            checked: pickedDevice?.uid == device.uid, enabled: !device.silencedByLid,
                            preference: .device(MicrophoneRanking.Entry(uid: device.uid, name: device.name, model: device.model, kind: device.kind))))
        }
        self.rows = rows
        current = picked?.name ?? same
    }
}
