import AppKit
import GoblinMeetings
import SwiftUI

/// Settings → People: everyone gob.lin knows by voice, and the meetings and recordings each voice came from. A voice is
/// learned when someone is named in one (or a 1:1 names them), and names them in the next calls and conversations.
struct PeopleSettingsView: View {
    @ObservedObject var meetings: MeetingsController
    /// Not observed: progress would redraw the page. Its list is read as it's drawn, for titles.
    let recordings: RecordingsController
    /// Sync Meetings is on, so the voiceprints are in iCloud too.
    var syncs = false
    /// Opens a meeting on the Meetings page.
    let openMeeting: (String) -> Void
    /// Opens a recording on the Recordings page.
    let openRecording: (UUID) -> Void

    @State private var player = MeetingPlayer()
    @State private var playing: UUID?
    @State private var renaming: Person?
    @State private var newName = ""
    @State private var forgetting: Person?
    @State private var confirmingForget = false

    private var me: Person? { meetings.people.first(where: \.isMe) }
    private var others: [Person] { meetings.people.filter { !$0.isMe } }

    var body: some View {
        Group {
            Section {
                voicesStatus
                    // On a row, not the page: a section's modifiers reach its small-caps header too.
                    .alert("Rename \(renaming?.name ?? "")", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                        TextField("Name", text: $newName)
                        Button("Rename") {
                            if let person = renaming { meetings.editPeople { try $0.rename(person.id, to: newName) } }
                            renaming = nil
                        }
                        .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button("Cancel", role: .cancel) { renaming = nil }
                    } message: {
                        Text("I'll use the new name from now on and update it where I recognized this voice automatically in recordings. Names you chose in meetings and recordings stay the same.")
                    }
                    .confirmationDialog(forgetting.map { $0.isMe ? "Forget your voice?" : "Forget \($0.name)?" } ?? "",
                                        isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } })) {
                        Button("Forget", role: .destructive) {
                            if let person = forgetting {
                                stopPlaying(any: person.samples)
                                Task {
                                    try? await recordings.store.leaveOut(person)
                                    meetings.editPeople { try $0.remove(person.id) }
                                }
                            }
                            forgetting = nil
                        }
                        Button("Cancel", role: .cancel) { forgetting = nil }
                    } message: {
                        Text("I'll delete all samples of this voice and remove the name where I added it automatically in recordings. Names you chose in meetings and recordings stay the same.")
                    }
                    .onAppear { meetings.refreshPeople() }
                    .onDisappear { player.stop() }
                if meetings.rememberVoices { RecordingVoicesRow(recordings: recordings, people: meetings.people.count) }
            } header: { CapsHeader("Voices") } footer: {
                Text("A voiceprint is a short list of numbers made from a few seconds of someone's voice, enough to recognise it again. I make one for each voice you name in a meeting, in calls and in the room, and "
                     + (syncs ? "keep it on this Mac and, with Sync Meetings, in your iCloud. Deleting a meeting forgets what it taught me; turning Remember voices off forgets everyone on this Mac, while the copies in iCloud and on your other devices stay."
                        : "keep it on this Mac while Sync Meetings is off. Deleting a meeting forgets what it taught me; turning Remember voices off forgets everyone on this Mac, while any copies Sync Meetings sent before stay in iCloud and on your other devices."))
            }

            if let me {
                Section {
                    PersonRow(person: me, title: "\(me.name) (you)", others: [], player: player, playing: $playing,
                              onRename: { start(rename: me) }, onMerge: { _ in }, onForget: { forgetting = me },
                              onRemoveSample: { sample in remove(sample, from: me) }, openMeeting: openMeeting, openRecording: openRecording,
                              root: root, recordings: recordings)
                } header: { CapsHeader("You") }
            }

            if !others.isEmpty {
                Section {
                    ForEach(others) { person in
                        // You're a merge destination too: a voice named after you in the room before People knew it was you.
                        PersonRow(person: person, title: person.name,
                                  others: (me.map { [$0] } ?? []) + others.filter { $0.id != person.id }, player: player,
                                  playing: $playing, onRename: { start(rename: person) },
                                  onMerge: { target in meetings.editPeople { try $0.merge(person.id, into: target.id) } },
                                  onForget: { forgetting = person }, onRemoveSample: { sample in remove(sample, from: person) },
                                  openMeeting: openMeeting, openRecording: openRecording, root: root, recordings: recordings)
                    }
                } header: { CapsHeader("People") }
            }
        }
    }

    @ViewBuilder private var voicesStatus: some View {
        if let failure = meetings.peopleEditFailure {
            StatusRow(.problem, Text("That change didn't save. \(failure)")) {
                Button("OK") { meetings.peopleEditFailure = nil }
            }
        } else if !meetings.rememberVoices, let failure = meetings.voiceCleanupFailure {
            StatusRow(.problem, Text("I couldn't delete every voiceprint. \(failure)")) {
                Button("Try Again") {
                    player.stop()
                    playing = nil
                    Task { await meetings.forgetVoices() }
                }
            }
        } else if !meetings.rememberVoices {
            StatusRow(.off, Text("Remember voices is off, so I don't keep anyone's voice.")) {
                Button("Turn On") { meetings.setRememberVoices(true) }
            }
        } else {
            // The same switch as Meeting Recording's, which is hidden while only Sync Meetings shows this page.
            StatusRow(meetings.learningVoices ? .waiting : .ready, Text(summary)) {
                Button("Turn Off…") { confirmingForget = true }
                    .confirmationDialog("Forget every voice?", isPresented: $confirmingForget) {
                        Button("Turn Off and Forget", role: .destructive) {
                            player.stop()
                            playing = nil
                            meetings.setRememberVoices(false)
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("I'll delete the voiceprints of everyone in People on this Mac. Names already given stay.")
                    }
            }
        }
    }

    private var root: URL { meetings.library.store.root }

    private var summary: String {
        if meetings.learningVoices { return "Learning voices from the meetings you've already named…" }
        if meetings.people.isEmpty { return "I don't know anyone's voice yet. Name a voice in a meeting and I'll remember it." }
        let count = others.count
        return count == 0 ? "I only know your voice so far." : "I know \(count) \(count == 1 ? "person" : "people") by voice."
    }

    private func start(rename person: Person) {
        newName = person.name
        renaming = person
    }

    private func remove(_ sample: VoiceSample, from person: Person) {
        stopPlaying(any: [sample])
        meetings.editPeople { try $0.removeSample(sample.id, from: person.id) }
    }

    /// Playback of a sample that's about to go stops with it, rather than outliving its row.
    private func stopPlaying(any samples: [VoiceSample]) {
        guard let current = playing, samples.contains(where: { $0.id == current }) else { return }
        player.stop()
        playing = nil
    }
}

/// Whether voices in recordings are remembered too, once there are recordings: what a recording's Who's This? asks once.
private struct RecordingVoicesRow: View {
    @ObservedObject var recordings: RecordingsController
    /// How many I know: forgetting someone keeps out recordings that name them.
    let people: Int
    /// Recordings with names I haven't learned from, which a yes from before I asked about them isn't for.
    @State private var leftOut = 0

    var body: some View {
        let asOpened = recordings.remembersVoices == true && recordings.coversNamed != true
        if recordings.remembersVoices != nil || !recordings.recordings.isEmpty {
            Toggle(isOn: Binding(get: { recordings.remembersVoices == true }, set: { recordings.setRemembersVoices($0) })) {
                Text("Remember voices in recordings")
                Text("I make voiceprints from recordings \(asOpened ? "" : "where you've already named voices, and from others ")as you add or open them, to name voices I know and ask when I'm not sure. They stay on this Mac, even with Sync Meetings on.").rowDetail()
                Text("Deleting a recording forgets what it taught me. Turning this off deletes every recording's voiceprints. Names you gave stay.")
            }
            .task(id: [asOpened ? 1 : 0, recordings.voicesRevision, people]) { leftOut = asOpened ? await recordings.store.unlearned().count : 0 }
            if asOpened, leftOut > 0 {
                StatusRow(.off, Text("Voices you named in \(leftOut == 1 ? "1 earlier recording" : "\(leftOut) earlier recordings") aren't included.")) {
                    Button("Include Them") { recordings.setCoversNamed(true) }
                }
            }
            if recordings.remembersVoices != true, let failure = recordings.voicesFailure {
                StatusRow(.problem, Text("I couldn't delete every voiceprint. \(failure)")) {
                    Button("Try Again") { Task { try? await recordings.forgetVoices() } }
                }
            }
        }
    }
}

/// A person: name and how often they were heard, opening to the meetings and recordings their voice came from.
private struct PersonRow: View {
    let person: Person
    let title: String
    let others: [Person]
    let player: MeetingPlayer
    @Binding var playing: UUID?
    let onRename: () -> Void
    let onMerge: (Person) -> Void
    let onForget: () -> Void
    let onRemoveSample: (VoiceSample) -> Void
    let openMeeting: (String) -> Void
    let openRecording: (UUID) -> Void
    let root: URL
    let recordings: RecordingsController

    @State private var expanded = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            DisclosureGroup(isExpanded: $expanded) {
                VStack(spacing: 0) {
                    ForEach(person.samples.sorted { $0.heardAt > $1.heardAt }) { sample in
                        SampleRow(sample: sample, root: root, recordings: recordings, player: player, playing: $playing,
                                  onRemove: { onRemoveSample(sample) },
                                  onOpen: { if let id = sample.recordingID { openRecording(id) } else { openMeeting(sample.meetingID) } })
                    }
                }
                .padding(.leading, 16).padding(.top, 6)
            } label: {
                HStack(spacing: 10) {
                    Initials(name: person.name, size: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                        Text(caption).font(.meta).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                .accessibilityElement(children: .combine)
            }
            Menu {
                Button("Rename…", action: onRename)
                if !others.isEmpty {
                    Section("Merge Into") { ForEach(others) { other in Button(other.name) { onMerge(other) } } }
                }
                Divider()
                Button(person.isMe ? "Forget My Voice…" : "Forget \(SpeakerSuggestions.firstName(person.name))…", role: .destructive, action: onForget)
            } label: { IconButtonLabel(symbol: "ellipsis") }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Options for \(person.name)")
        }
    }

    private var caption: String {
        let meetings = person.meetingIDs.count, recordings = person.recordingIDs.count
        var parts = recordings > 0 && meetings == 0 ? [] : ["\(meetings) \(meetings == 1 ? "meeting" : "meetings")"]
        if recordings > 0 { parts.append("\(recordings) \(recordings == 1 ? "recording" : "recordings")") }
        parts.append(MeetingTimeline.length(person.secondsHeard) + " heard")
        if let last = person.lastHeard { parts.append("last heard " + last.formatted(.dateTime.day().month())) }
        return parts.joined(separator: " · ")
    }
}

/// One meeting's or recording's sample of a voice: play it while the audio is there, open where it was heard, or remove it.
private struct SampleRow: View {
    let sample: VoiceSample
    let root: URL
    let recordings: RecordingsController
    let player: MeetingPlayer
    @Binding var playing: UUID?
    let onRemove: () -> Void
    let onOpen: () -> Void
    @State private var hovering = false
    /// A recording's media wasn't there when it was asked for.
    @State private var mediaIsGone = false

    /// The recording it's from.
    private var recording: Recording? { sample.recordingID.flatMap { recordings[$0] } }
    private var title: String { recording?.title ?? sample.meetingTitle }
    private var audio: URL { root.appendingPathComponent(sample.meetingID).appendingPathComponent(MeetingStorage.audioFile(sample.track)) }
    /// A recording's own file is only looked for once it's asked for: it can be on a disk that takes a while to answer.
    private var hasAudio: Bool { sample.recordingID == nil ? FileManager.default.fileExists(atPath: audio.path) : recording != nil && !mediaIsGone }
    private var whyNoAudio: String {
        if sample.recordingID != nil { return "This recording's file isn't where it was; the voiceprint stays." }
        return MeetingStore.wasRecordedHere(audio.deletingLastPathComponent())
            ? "This meeting's audio is gone; the voiceprint stays."
            : "This voice was heard on another device. Its audio isn't on this Mac; the voiceprint is here."
    }
    private var isPlaying: Bool { playing == sample.id && player.playingRange != nil }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: toggle) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background(hasAudio ? AnyShapeStyle(GoblinBrand.moss) : AnyShapeStyle(Color.secondary.opacity(0.4)), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!hasAudio)
            .help(hasAudio ? "Play this voice" : whyNoAudio)
            .accessibilityLabel(isPlaying ? "Stop" : "Play \(title)")
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.status).lineLimit(1)
                    Text([sample.heardAt.formatted(.dateTime.weekday(.abbreviated).day().month().hour().minute()),
                          MeetingTimeline.length(sample.seconds), sample.recordingID != nil ? "recording" : sample.inPerson ? "in person" : nil].compactMap { $0 }.joined(separator: " · "))
                        .font(.meta).foregroundStyle(.secondary).monospacedDigit()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(sample.recordingID == nil ? "Open this meeting" : "Open this recording")
            Button(action: onRemove) { Image(systemName: "trash").font(.system(size: 11)) }
                .buttonStyle(.borderless)
                .opacity(hovering ? 1 : 0)
                .accessibilityLabel("Remove the sample from \(title)")
        }
        .padding(.vertical, 5)
        .onHover { hovering = $0 }
        // The trash button only shows on hover, which VoiceOver never does.
        .accessibilityAction(named: "Remove Sample", onRemove)
        .contextMenu {
            Button(sample.recordingID == nil ? "Open Meeting" : "Open Recording", action: onOpen)
            Button("Remove Sample", role: .destructive, action: onRemove)
        }
    }

    private func toggle() {
        if isPlaying { player.stop(); playing = nil; return }
        guard let recording else { return play(audio) }
        Task {
            guard let media = try? await recordings.store.mediaURL(recording.id) else { mediaIsGone = true; return }
            play(media)
        }
    }

    private func play(_ audio: URL) {
        player.load(microphone: sample.track == .microphone ? audio : nil, system: sample.track == .system ? audio : nil)
        player.play(sample.clipStart...max(sample.clipStart, sample.clipEnd), track: sample.track)
        playing = sample.id
    }
}
