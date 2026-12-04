import AppKit
import GoblinMeetings
import SwiftUI

/// The meeting at a glance, in the bar under its page: play, the time, and one thin lane per voice in its colour with
/// the candle flags of the marks and a playhead. Under the voices, a screens lane: a band per share in the sharer's
/// colour and a tick per screen kept; hovering it shows that screen. Clicking anywhere plays from there; hovering a
/// stretch names it.
/// The voices' names, talk times and menus are the cast line at the top of the page, so the strip carries none.
struct MeetingPlayerStrip: View {
    let duration: Double
    let lanes: [MeetingLane]
    let marks: [MeetingMark]
    let colors: VoiceColors
    let player: MeetingPlayer
    var screens: MeetingScreensContext? = nil
    let audioDeleted: Bool
    /// The meeting came from another device, which kept the recording.
    var recordedElsewhere = false

    /// The screen under the pointer in the screens lane, and when that showing of it began.
    @State private var hoveredScreen: (screen: MeetingScreen, at: Double)?

    private static let laneHeight: CGFloat = 4
    private static let laneGap: CGFloat = 2
    private static let screensHeight: CGFloat = 10

    private var length: Double { max(duration, lanes.flatMap(\.stretches).map(\.end).max() ?? 0, marks.map(\.t).max() ?? 0, 1) }
    private var lanesHeight: CGFloat {
        max(16, CGFloat(lanes.count) * (Self.laneHeight + Self.laneGap) - Self.laneGap + 8)
    }
    /// Where the screens lane starts, under the voices.
    private var screensY: CGFloat { lanesHeight - 1 }
    private var stripHeight: CGFloat {
        screens == nil ? lanesHeight : screensY + Self.screensHeight
    }

    var body: some View {
        HStack(spacing: 10) {
            if audioDeleted || !player.hasAudio {
                Label(recordedElsewhere ? "Recorded on another device, so its audio isn't on this Mac. The transcript, names and marks are here."
                      : audioDeleted ? "Audio deleted. The transcript, names and marks stay." : "No audio for this meeting.",
                      systemImage: "speaker.slash")
                    .font(.status).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                Button { player.toggle() } label: {
                    Image(systemName: player.playing ? "pause.fill" : "play.fill")
                        .font(.meta.weight(.bold)).foregroundStyle(.white)
                        .offset(x: player.playing ? 0 : 1)
                        .frame(width: 24, height: 24).background(GoblinBrand.moss, in: Circle()).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.space, modifiers: .option)
                .help(player.playing ? "Pause (⌥Space)" : "Play (⌥Space)")
                .accessibilityLabel(player.playing ? "Pause" : "Play from \(MeetingTimeline.clock(player.time))")
                PlayerClock(length: length, player: player)
                strip
            }
        }
        .frame(minHeight: 24)
    }

    private var strip: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .topLeading) {
                ForEach(Array(lanes.enumerated()), id: \.element.id) { index, lane in
                    let y = 4 + CGFloat(index) * (Self.laneHeight + Self.laneGap)
                    Capsule().fill(.primary.opacity(0.07)).frame(width: width, height: Self.laneHeight).offset(y: y)
                        .accessibilityHidden(true)
                    ForEach(lane.stretches) { stretch in
                        let on = player.playingRange == stretch.start...max(stretch.start, stretch.end)
                        Capsule()
                            .fill((colors(lane.name) ?? GoblinBrand.moss).opacity(on || !player.playing ? 1 : 0.55))
                            .frame(width: max(3, x(stretch.end - stretch.start, width)), height: Self.laneHeight)
                            .offset(x: x(stretch.start, width), y: y)
                            .help("\(lane.name) · \(MeetingTimeline.clock(stretch.start))–\(MeetingTimeline.clock(stretch.end))")
                            .accessibilityHidden(true)
                    }
                }
                ForEach(Array(marks.enumerated()), id: \.offset) { _, mark in
                    Image(systemName: "flag.fill").font(.system(size: 8)).foregroundStyle(GoblinBrand.candle)
                        .offset(x: x(mark.t, width) - 1, y: -8)
                        .help("\(MeetingTimeline.clock(mark.t)) · \(mark.label ?? "Marked")")
                        .accessibilityHidden(true)
                }
                if let screens { screensLane(screens, width) }
                PlayerPlayhead(length: length, width: width, height: stripHeight, player: player)
            }
            .frame(width: width, height: stripHeight, alignment: .topLeading)
            .contentShape(Rectangle())
            // Clicking plays from that moment: on the clicked lane's own track when it was talking there, else both.
            .onContinuousHover { phase in
                guard let screens, case .active(let point) = phase, point.y >= screensY - 3 else { hoveredScreen = nil; return }
                hoveredScreen = nearest(screens, to: point.x, width)
            }
            .overlay(alignment: .topLeading) {
                if let screens, let hit = hoveredScreen { preview(hit.screen, at: hit.at, screens, width) }
            }
            .gesture(SpatialTapGesture().onEnded { tap in
                if let screens, tap.location.y >= screensY - 3, let hit = nearest(screens, to: tap.location.x, width) {
                    return screens.onPlay(hit.at)
                }
                let seconds = max(0, min(length, Double(tap.location.x / max(width, 1)) * length))
                let row = Int(((tap.location.y - 4) / (Self.laneHeight + Self.laneGap)).rounded(.down))
                let lane = lanes.indices.contains(row) ? lanes[row] : nil
                let stretch = lane?.stretches.first { $0.start <= seconds && seconds <= $0.end }
                player.play(seconds...(stretch?.end ?? seconds + 30), track: stretch?.track)
            })
        }
        .frame(height: stripHeight)
    }

    private func x(_ seconds: Double, _ width: CGFloat) -> CGFloat { CGFloat(seconds / length) * width }

    /// A band per share at low opacity in the sharer's colour, and a tick each time a screen showed.
    private func screensLane(_ screens: MeetingScreensContext, _ width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(screens.runs) { run in
                RoundedRectangle(cornerRadius: 3, style: .continuous).fill(screens.color(run.sharer).opacity(0.22))
                    .frame(width: max(4, x(run.end - run.start, width)), height: Self.screensHeight)
                    .offset(x: x(run.start, width))
            }
            ForEach(screens.screens) { screen in
                ForEach(screen.spans, id: \.start) { span in
                    RoundedRectangle(cornerRadius: 1).fill(screens.color(screen.sharer))
                        .frame(width: 2, height: Self.screensHeight)
                        .offset(x: x(span.start, width) - 1)
                }
            }
        }
        .offset(y: screensY)
        .accessibilityHidden(true)
    }

    /// The screen under the pointer and when that showing of it began: the nearest tick within a few points, or the
    /// showing there. A screen gone back to later plays from that later showing.
    private func nearest(_ screens: MeetingScreensContext, to pointX: CGFloat, _ width: CGFloat) -> (screen: MeetingScreen, at: Double)? {
        let seconds = Double(pointX / max(width, 1)) * length
        let ticks = screens.screens.flatMap { screen in screen.spans.map { (screen: screen, at: $0.start) } }
        if let closest = ticks.min(by: { abs(x($0.at, width) - pointX) < abs(x($1.at, width) - pointX) }), abs(x(closest.at, width) - pointX) <= 6 {
            return closest
        }
        guard let screen = screens.showing(at: seconds), let span = screen.spans.first(where: { $0.start <= seconds && seconds < $0.end }) else { return nil }
        return (screen, span.start)
    }

    /// The hovered screen over the strip: its picture, whose it is, and when.
    private func preview(_ screen: MeetingScreen, at: Double, _ screens: MeetingScreensContext, _ width: CGFloat) -> some View {
        let cardWidth: CGFloat = 228
        return VStack(alignment: .leading, spacing: 6) {
            ScreenThumbnail(url: screens.url(screen), pixels: 480, size: CGSize(width: screen.width, height: screen.height), aspect: 1.6, radius: 6)
            HStack(alignment: .firstTextBaseline) {
                Text(screens.whose(screen)).font(.status.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 6)
                Text(MeetingTimeline.clock(at)).font(.meta).monospacedDigit().foregroundStyle(GoblinBrand.mossText)
            }
            .padding(.horizontal, 2)
        }
        .padding(8)
        .frame(width: cardWidth)
        .background(GoblinBrand.plate, in: RoundedRectangle(cornerRadius: Radius.plate, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: Radius.plate, style: .continuous).strokeBorder(.primary.opacity(0.12), lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.16), radius: 14, y: 6)
        .alignmentGuide(.bottom) { $0[.bottom] }
        .offset(x: min(max(0, x(at, width) - cardWidth / 2), max(0, width - cardWidth)), y: -cardWidth / 1.6 - 50)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .transition(.opacity)
    }
}

/// The playhead clock; isolated so 20 Hz time ticks don't redraw the timeline's speaker stretches.
private struct PlayerClock: View {
    let length: Double
    let player: MeetingPlayer

    var body: some View {
        Text("\(MeetingTimeline.clock(player.time)) / \(MeetingTimeline.clock(length))")
            .font(.meta).foregroundStyle(.secondary).monospacedDigit().fixedSize()
    }
}

/// The moss playhead line and timeline accessibility element; isolated so 20 Hz time ticks only move this line.
private struct PlayerPlayhead: View {
    let length: Double
    let width: CGFloat
    let height: CGFloat
    let player: MeetingPlayer

    var body: some View {
        Color.clear
            .overlay(alignment: .topLeading) {
                if player.playing || player.time > 0 {
                    Rectangle().fill(GoblinBrand.mossText).frame(width: 1.5, height: height)
                        .offset(x: CGFloat(player.time / length) * width)
                }
            }
            .frame(width: width, height: height)
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityLabel("Meeting timeline")
            .accessibilityValue("\(MeetingTimeline.clock(player.time)) of \(MeetingTimeline.clock(length))")
            .accessibilityAdjustableAction { direction in
                let step = 15.0
                player.seek(max(0, min(length, player.time + (direction == .increment ? step : -step))))
            }
    }
}
