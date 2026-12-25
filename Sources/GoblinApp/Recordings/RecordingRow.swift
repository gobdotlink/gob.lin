import GoblinMeetings
import SwiftUI

/// Where a recording stands, as its row and its page say it: one light and a few words.
struct RecordingStatus: Equatable {
    var light: LightState
    var text: String
    /// Why, as a sentence.
    var reason: String?
}

extension RecordingsController {
    /// Nil once there's nothing to say: everything it could do is done.
    func status(_ recording: Recording) -> RecordingStatus? {
        if stopping.contains(recording.id) { return RecordingStatus(light: .waiting, text: "Stopping…") }
        if let progress = progress[recording.id], progress.state == .running {
            if yielding.contains(recording.id), progress.stage != .summary {
                return RecordingStatus(light: .waiting, text: meetingIsRecording() ? "Waiting for your meeting to finish" : "Waiting while you dictate")
            }
            return RecordingStatus(light: .waiting, text: Self.words(progress))
        }
        if recording.isUnfinished { return RecordingStatus(light: .waiting, text: "Waiting its turn") }
        if let failed = RecordingStage.allCases.first(where: { recording[$0].status == .failed }) {
            return RecordingStatus(light: .problem, text: Self.couldNot(failed), reason: recording[failed].message)
        }
        if let stopped = [RecordingStage.download, .transcript, .pictures].first(where: { recording[$0].status == .cancelled }) {
            return RecordingStatus(light: .off, text: "Stopped", reason: recording[stopped].message)
        }
        return nil
    }

    /// There's work to stop: queued, running, or a summary being written.
    func canCancel(_ recording: Recording) -> Bool {
        !stopping.contains(recording.id) && (recording.isUnfinished || progress[recording.id]?.stage == .summary)
    }

    func canRetry(_ recording: Recording) -> Bool {
        !stopping.contains(recording.id) && !recording.isUnfinished && progress[recording.id] == nil && RecordingStage.allCases.contains { recording[$0].canRetry }
    }

    /// Stops whatever is being done with it.
    func stopWork(_ recording: Recording) {
        if recording.isUnfinished { cancel(recording.id) }
        cancelSummary(recording.id)
    }

    static func words(_ progress: RecordingProgress) -> String {
        let doing = progress.detail ?? doing(progress.stage)
        return progress.fraction.map { "\(doing) · \(Int($0 * 100))%" } ?? doing
    }

    private static func doing(_ stage: RecordingStage) -> String {
        switch stage {
        case .download: "Fetching"
        case .transcript: "Transcribing"
        case .pictures: "Finding key pictures"
        case .summary: "Writing the summary"
        }
    }

    private static func couldNot(_ stage: RecordingStage) -> String {
        switch stage {
        case .download: "Couldn't fetch it"
        case .transcript: "Couldn't transcribe it"
        case .pictures: "Couldn't find the key pictures"
        case .summary: "Couldn't finish the summary"
        }
    }
}

/// A picture or a glyph, the title, the time it was added, its length and source, and where it stands.
struct RecordingRow: View {
    let recording: Recording
    let status: RecordingStatus?
    let store: RecordingStore
    var revision = 0
    var selected = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            RecordingThumbnail(recording: recording, store: store, revision: revision).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(recording.title).font(.status.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 6)
                    Text(recording.addedAt, format: .dateTime.hour().minute()).font(.status).foregroundStyle(.secondary).monospacedDigit()
                }
                Text(facts).font(.meta).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).truncationMode(.middle)
                if let status {
                    HStack(spacing: 5) { StatusLight(state: status.light); Text(status.text).monospacedDigit() }
                        .font(.meta).lineLimit(1).padding(.top, 1)
                        .help(status.reason ?? "")
                }
            }
        }
        .padding(.vertical, 9).padding(.horizontal, 12)
        .background(selected ? AnyShapeStyle(GoblinBrand.selection) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : [.isButton])
    }

    /// "42 min · YouTube · Studio Sessions". A file still called what its title says is only its kind, "M4A".
    private var facts: String {
        let file = recording.source.name as NSString
        let repeats = recording.source.file != nil && file.deletingPathExtension == recording.title && !file.pathExtension.isEmpty
        return [recording.media.map { MeetingTimeline.length($0.duration) }, repeats ? file.pathExtension.uppercased() : recording.source.name,
                recording.source.link?.channel].compactMap { $0 }.joined(separator: " · ")
    }
}

/// The first picture kept from a video, an upright one whole, or a glyph for what it is.
struct RecordingThumbnail: View {
    let recording: Recording
    let store: RecordingStore
    let revision: Int
    /// Another picture than the first, by its ID.
    var showing: Int?
    var width: CGFloat = 44
    @State private var picture: RecordingMoment?

    var body: some View {
        let shape = picture.map { CGFloat(max(1, $0.width)) / CGFloat(max(1, $0.height)) } ?? 0
        RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(.quaternary)
            .overlay {
                if let picture {
                    ScreenThumbnail(url: store.imageURL(picture, of: recording.id), pixels: Int(width * 2.2), size: .zero, aspect: shape < 1 ? shape : 44.0 / 30,
                                    radius: shape < 1 ? 3 : Radius.control)
                } else {
                    Image(systemName: recording.symbol).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                }
            }
        .frame(width: width, height: (width * 30 / 44).rounded())
        .accessibilityHidden(true)
        .task(id: [revision, showing ?? 0]) { picture = await store.moments(recording.id).first { showing == nil || $0.id == showing } }
    }
}

extension Recording {
    /// Video, sound, or a link that hasn't been fetched yet.
    var symbol: String {
        guard let media else { return source.link == nil ? "waveform" : "link" }
        return media.hasVideo ? "film" : "waveform"
    }
}
