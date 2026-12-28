import AVKit
import GoblinMeetings
import SwiftUI

/// The video with AVKit's own controls: scrubbing, volume, speed, Picture in Picture, full screen, and Live Text on a
/// paused frame.
struct RecordingVideo: NSViewRepresentable {
    let player: RecordingPlayer
    /// False while the small video in the corner shows it instead: a player draws in one view at a time.
    var attached = true
    /// The small one is only a picture; the bar under the page has the controls.
    var small = false

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = small ? .none : .inline
        view.videoGravity = .resizeAspect
        view.showsFullScreenToggleButton = !small
        view.allowsPictureInPicturePlayback = !small
        view.allowsVideoFrameAnalysis = !small
        view.updatesNowPlayingInfoCenter = !small
        view.pictureInPictureDelegate = small ? nil : context.coordinator
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        let wanted = attached ? player.av : nil
        if view.player !== wanted { view.player = wanted }
    }

    func makeCoordinator() -> Coordinator { Coordinator(player: player) }

    @MainActor final class Coordinator: NSObject, @preconcurrency AVPlayerViewPictureInPictureDelegate {
        private let player: RecordingPlayer
        init(player: RecordingPlayer) { self.player = player }

        func playerViewDidStartPicture(inPicture playerView: AVPlayerView) { player.inPictureInPicture = true }
        func playerViewDidStopPicture(inPicture playerView: AVPlayerView) { player.inPictureInPicture = false }
        // The page stays where it is, so what's being checked stays in view beside the picture.
        func playerViewShouldAutomaticallyDismissAtPicture(inPictureStart playerView: AVPlayerView) -> Bool { false }
    }
}

/// The video in the page, under the title.
struct RecordingInlineVideo: View {
    let page: RecordingPage

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
        RecordingVideo(player: page.player, attached: !page.isDocked)
            // An upright phone video would fill the window and squeeze AVKit's controls, so it stands in a wide frame.
            .aspectRatio(max(page.shape, 1.4), contentMode: .fit)
            .clipShape(shape)
            .overlay { shape.strokeBorder(.primary.opacity(0.14), lineWidth: 0.5).allowsHitTesting(false) }
            .onScrollVisibilityChange(threshold: 0.25) { page.videoInView = $0 }
            .accessibilityLabel("Video")
    }
}

/// A saved picture until someone chooses playback, and again if embedding fails.
struct RecordingLinkVideo: View {
    let page: RecordingPage
    @Environment(\.pixelLength) private var pixelLength

    var body: some View {
        if let playback = page.player.youTube {
            Color.black.aspectRatio(16 / 9, contentMode: .fit)
                .frame(minWidth: 200, minHeight: 200)
                .overlay { RecordingYouTubeView(playback: playback).id(ObjectIdentifier(playback)) }
        } else {
            let title = page.playsYouTube ? "Play in gob.lin" : page.playTitle(page.player.time)
            let symbol = page.playsYouTube ? "play.fill" : "arrow.up.right"
            Group {
                if let frame = page.moments.first {
                    let shape = RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
                    Button(action: page.playPreview) {
                        Color.black.aspectRatio(max(page.shape, 1.4), contentMode: .fit)
                            .overlay {
                                ScreenThumbnail(url: page.imageURL(frame), pixels: 1440, size: CGSize(width: frame.width, height: frame.height), radius: 0)
                            }
                            .clipShape(shape)
                            .overlay { shape.strokeBorder(.primary.opacity(0.14), lineWidth: 0.5).allowsHitTesting(false) }
                            .overlay(alignment: .bottomLeading) {
                                Label(title, systemImage: symbol).font(.row.weight(.semibold)).foregroundStyle(.white)
                                    .padding(.horizontal, 16).padding(.vertical, 10).background(.black.opacity(0.8), in: Capsule())
                                    // Its edge has to show over a black side bar and a bright picture alike. Half a point
                                    // loses part of it on a display that isn't Retina.
                                    .overlay { Capsule().strokeBorder(.white.opacity(0.22), lineWidth: pixelLength) }
                                    .padding(12)
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PictureButtonStyle())
                } else {
                    Button(title, systemImage: symbol, action: page.playPreview).buttonStyle(.bordered)
                }
            }
            .accessibilityLabel(title)
            .help(page.playsYouTube ? "Load the YouTube player in gob.lin" : "Open in your browser")
        }
    }
}

/// A whole picture that's a button: it dims and gives a little while pressed.
private struct PictureButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.85 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.99 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// The video while its place on the page is scrolled away: small, in the corner, so a point far down can still be
/// checked by eye. Clicking it goes back up.
struct RecordingDockedVideo: View {
    let page: RecordingPage
    let onShow: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
        ZStack {
            if page.isDocked {
                RecordingVideo(player: page.player, small: true)
                    .aspectRatio(page.shape, contentMode: .fit)
                    .frame(width: page.shape < 1 ? 110 : 220)
                    .overlay { Button(action: onShow) { Color.clear.contentShape(Rectangle()) }.buttonStyle(.plain)
                        .help("Go to the video").accessibilityLabel("Go to the video") }
                    .clipShape(shape)
                    .overlay { shape.strokeBorder(.primary.opacity(0.2), lineWidth: 0.5).allowsHitTesting(false) }
                    .overlay(alignment: .topTrailing) {
                        Button { page.dockClosed = true } label: {
                            Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                                .frame(width: 20, height: 20).background(.black.opacity(0.6), in: Circle()).contentShape(Circle())
                        }
                        .buttonStyle(.plain).padding(5)
                        .help("Hide the small video").accessibilityLabel("Hide the small video")
                    }
                    .shadow(color: .black.opacity(0.22), radius: 12, y: 4)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: page.isDocked)
    }
}

/// Under the page: play, the time, and the whole recording at a glance, with a thin lane per voice and a tick per
/// picture. When there's nothing to play here, it says what times do instead.
struct RecordingPlayerBar: View {
    let page: RecordingPage
    var narrow = false

    var body: some View {
        HStack(spacing: 10) {
            if page.original == .here || page.player.youTube != nil {
                PlayButton(page: page)
                Clock(page: page)
                RecordingStrip(page: page)
                if page.original == .here, page.hasVideo { KeepPictureButton(page: page, narrow: narrow) }
            } else if case .page = page.original {
                Group {
                    if page.player.youTubeFailed {
                        Text("I couldn’t play this here. Timestamps open YouTube in your browser.")
                    } else if page.playsYouTube {
                        Text("The local copy is gone. Timestamps play here via YouTube.")
                    } else {
                        Text("The local copy is gone. Timestamps open \(page.recording.source.name) in your browser.")
                    }
                }
                .font(.status).foregroundStyle(GoblinBrand.plateDetail).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
            }
            if case .page = page.original, page.recording.download.status == .done {
                Button("Fetch Again") { page.controller.redo(page.id, .download) }.font(.status)
            }
        }
        .frame(minHeight: 24)
    }
}

private struct PlayButton: View {
    let page: RecordingPage

    var body: some View {
        let playing = page.player.playing
        Button { page.togglePlay() } label: {
            Image(systemName: playing ? "pause.fill" : "play.fill")
                .font(.meta.weight(.bold)).foregroundStyle(.white)
                .offset(x: playing ? 0 : 1)
                .frame(width: 24, height: 24).background(GoblinBrand.moss, in: Circle()).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.space, modifiers: .option)
        .help(playing ? "Pause (⌥Space)" : "Play (⌥Space)")
        .accessibilityLabel(playing ? "Pause" : "Play")
        // The arrow shortcuts move the playhead from anywhere on the page, including while typing in a field.
        .background {
            Group {
                Button("Back 5 Seconds") { page.player.skip(-5) }.keyboardShortcut(.leftArrow, modifiers: [.option, .command])
                Button("Forward 5 Seconds") { page.player.skip(5) }.keyboardShortcut(.rightArrow, modifiers: [.option, .command])
            }
            .opacity(0).accessibilityHidden(true)
        }
    }
}

/// The time, in a view of its own so its ten ticks a second redraw nothing else.
private struct Clock: View {
    let page: RecordingPage

    var body: some View {
        Text("\(MeetingTimeline.clock(page.player.time)) / \(MeetingTimeline.clock(page.length))")
            .font(.meta).foregroundStyle(.secondary).monospacedDigit().fixedSize()
            .accessibilityHidden(true)
    }
}

private struct KeepPictureButton: View {
    let page: RecordingPage
    let narrow: Bool

    var body: some View {
        Button { page.keepPicture() } label: {
            let label = Label("Keep This Picture", systemImage: page.keptPicture ? "checkmark" : "camera")
            if narrow { label.labelStyle(.iconOnly) } else { label }
        }
        .controlSize(.small).font(.status).fixedSize()
        .help("Keep the picture showing now, for the page and the summary")
        .accessibilityLabel(page.keptPicture ? "Kept the picture" : "Keep This Picture")
    }
}

/// The recording from end to end. A click plays from there, a drag scrubs, and the pointer shows the picture kept nearest
/// to it.
struct RecordingStrip: View {
    let page: RecordingPage
    @State private var hover: CGFloat?
    @State private var scrubbing = false

    private static let lane: CGFloat = 4, gap: CGFloat = 2

    private var hasPictures: Bool { !page.moments.isEmpty }
    /// None for a silent video, whose pictures take the whole height; one empty track while nothing is known.
    private var lanes: Int { max(hasPictures ? 0 : 1, page.voices.count) }
    private var talkHeight: CGFloat { CGFloat(lanes) * (Self.lane + Self.gap) - Self.gap }
    private var lanesHeight: CGFloat { lanes == 0 ? 0 : max(16, talkHeight + 8) }
    private var ticks: CGFloat { !hasPictures ? 0 : lanes == 0 ? 16 : 10 }
    private var height: CGFloat { lanesHeight + ticks }

    var body: some View {
        let length = page.length
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            // One drawing however many stretches: three hours of talk has thousands.
            Canvas { context, _ in draw(&context, width: width, length: length) }
                .accessibilityHidden(true)
                .overlay(alignment: .topLeading) { Playhead(page: page, width: width, height: height) }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active(let point) = phase { hover = point.x } else { hover = nil }
                }
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        guard scrubbing || abs(drag.translation.width) > 3 else { return }
                        scrubbing = true
                        hover = nil
                        page.player.seek(seconds(drag.location.x, width, length), exact: false)
                    }
                    .onEnded { drag in
                        let at = seconds(drag.location.x, width, length)
                        if scrubbing {
                            if page.player.youTube != nil {
                                if !page.transcriptBeside { page.following = false }
                                page.goesToVideo = true
                            }
                            page.player.seek(at)
                        } else { page.play(from: tick(near: drag.location.x, width, length)?.at ?? at, lead: 0) }
                        scrubbing = false
                    })
                .overlay(alignment: .topLeading) {
                    if let hover, !scrubbing, page.player.youTube == nil { preview(hover, width, length) }
                }
        }
        .frame(height: height)
    }

    private func seconds(_ x: CGFloat, _ width: CGFloat, _ length: Double) -> Double { max(0, min(length, Double(x / width) * length)) }

    private func draw(_ context: inout GraphicsContext, width: CGFloat, length: Double) {
        func x(_ at: Double) -> CGFloat { CGFloat(at / length) * width }
        func bar(_ from: CGFloat, _ wide: CGFloat, _ y: CGFloat) -> Path {
            Path(roundedRect: CGRect(x: from, y: y, width: wide, height: Self.lane), cornerRadius: Self.lane / 2)
        }
        for index in 0..<lanes {
            let y = (lanesHeight - talkHeight) / 2 + CGFloat(index) * (Self.lane + Self.gap)
            context.fill(bar(0, width, y), with: .color(.primary.opacity(0.08)))
            guard page.voices.indices.contains(index) else { continue }
            let voice = page.voices[index]
            // One voice needs no colour to tell it apart.
            let color = lanes == 1 ? Color.secondary : page.colors(voice.name) ?? .secondary
            var talk = Path()
            for stretch in voice.stretches { talk.addPath(bar(x(stretch.start), max(2, x(stretch.end - stretch.start)), y)) }
            context.fill(talk, with: .color(color))
        }
        guard hasPictures else { return }
        let y = lanesHeight
        context.fill(Path(roundedRect: CGRect(x: 0, y: y, width: width, height: ticks), cornerRadius: 3), with: .color(.primary.opacity(0.06)))
        for moment in page.moments {
            var marks = Path()
            for span in moment.spans { marks.addRect(CGRect(x: x(span.start), y: y, width: 2, height: ticks)) }
            context.fill(marks, with: .color(moment.reason == .marked ? GoblinBrand.candle : .secondary))
        }
    }

    /// The picture whose visit starts within a few points of the pointer.
    private func tick(near x: CGFloat, _ width: CGFloat, _ length: Double) -> (moment: RecordingMoment, at: Double)? {
        let starts = page.moments.flatMap { moment in moment.spans.map { (moment: moment, at: $0.start) } }
        guard let nearest = starts.min(by: { abs(CGFloat($0.at / length) * width - x) < abs(CGFloat($1.at / length) * width - x) }),
              abs(CGFloat(nearest.at / length) * width - x) <= 5 else { return nil }
        return nearest
    }

    /// The time under the pointer, with the picture showing then.
    private func preview(_ x: CGFloat, _ width: CGFloat, _ length: Double) -> some View {
        let near = tick(near: x, width, length), at = near?.at ?? seconds(x, width, length)
        let moment = near?.moment ?? page.moments.first { $0.spans.contains { $0.start <= at && at < $0.end } }
        let card: CGFloat = moment == nil ? 64 : 200
        return VStack(spacing: 4) {
            if let moment {
                ScreenThumbnail(url: page.imageURL(moment), pixels: 480, size: CGSize(width: moment.width, height: moment.height), aspect: 1.6, radius: 6)
            }
            Text(MeetingTimeline.clock(at)).font(.meta).monospacedDigit()
        }
        .padding(6).frame(width: card)
        .background(GoblinBrand.plate, in: RoundedRectangle(cornerRadius: Radius.plate, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: Radius.plate, style: .continuous).strokeBorder(.primary.opacity(0.12), lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.16), radius: 14, y: 6)
        .fixedSize(horizontal: false, vertical: true)
        .alignmentGuide(.top) { $0[.bottom] + 8 }
        .alignmentGuide(.leading) { _ in -min(max(0, x - card / 2), max(0, width - card)) }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// The playhead line, alone so only it moves ten times a second. It stands in for the whole strip to VoiceOver.
private struct Playhead: View {
    let page: RecordingPage
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        let time = page.player.time
        Color.clear
            .overlay(alignment: .topLeading) {
                Rectangle().fill(GoblinBrand.mossText).frame(width: 2, height: height)
                    .offset(x: min(CGFloat(time / page.length), 1) * (width - 2))
                    .opacity(page.player.started ? 1 : 0)
            }
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityLabel("Playback position")
            .accessibilityValue("\(MeetingTimeline.clock(time)) of \(MeetingTimeline.clock(page.length))")
            .accessibilityAdjustableAction { page.player.skip($0 == .increment ? 15 : -15) }
    }
}
