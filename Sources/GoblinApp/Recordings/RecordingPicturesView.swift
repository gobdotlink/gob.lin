import AppKit
import GoblinMeetings
import SwiftUI

/// Every picture kept, in time order, each with the times it was on screen. A long video shows the first rows until asked
/// for the rest, so the transcript under them stays in reach.
struct RecordingPicturesSection: View {
    let page: RecordingPage
    /// Fewer, larger pictures where the page is narrow.
    var narrow = false
    @State private var showsAll = false

    var body: some View {
        let upright = page.shape < 1, columns = upright ? (narrow ? 5 : 8) : (narrow ? 3 : 5)
        let limit = columns * 2, count = page.moments.count
        let shown = showsAll || count <= limit + 2 ? page.moments : Array(page.moments.prefix(limit))
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                CapsHeader("Pictures").accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Text(count == 1 ? "1 picture" : "\(count) pictures").font(.meta).foregroundStyle(.secondary).monospacedDigit()
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: columns), alignment: .leading, spacing: 12) {
                ForEach(shown) { moment in
                    VStack(alignment: .leading, spacing: 3) {
                        RecordingPictureButton(moment: moment, page: page, pixels: 320, aspect: page.shape)
                        RecordingVisits(moment: moment, page: page, room: upright ? 1 : 2)
                    }
                }
            }
            if shown.count < count || showsAll {
                Button(showsAll ? "Show Fewer" : "Show All \(count) Pictures") { showsAll.toggle() }
                    .buttonStyle(.plain).font(.status).foregroundStyle(GoblinBrand.mossText)
            }
        }
    }
}

/// When a picture was on screen: each visit's time plays from there. More than fit go in a menu.
struct RecordingVisits: View {
    let moment: RecordingMoment
    let page: RecordingPage
    /// How many times fit in a row.
    var room = 2
    /// Only the visits after the first, whose time is already beside it.
    var again = false

    var body: some View {
        let starts = moment.spans.dropFirst(again ? 1 : 0).map(\.start), shown = starts.count <= room ? starts : Array(starts.prefix(max(1, room - 1)))
        HStack(spacing: 7) {
            if again { Text("Again").font(.meta).foregroundStyle(.secondary) }
            if moment.reason == .marked {
                Image(systemName: "flag.fill").font(.system(size: 9)).foregroundStyle(GoblinBrand.candle).help("You kept this one").accessibilityHidden(true)
            }
            ForEach(shown, id: \.self) { RecordingTime(at: $0, page: page) }
            if shown.count < starts.count {
                Menu("+\(starts.count - shown.count)") {
                    Section("On screen \(moment.spans.count) times") {
                        ForEach(starts, id: \.self) { at in Button(page.canPlay ? page.playTitle(at) : MeetingTimeline.clock(at)) { page.play(from: at) } }
                    }
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.visible).fixedSize()
                .font(.meta).foregroundStyle(GoblinBrand.mossText)
                .help("On screen \(moment.spans.count) times").accessibilityLabel("\(starts.count - shown.count) more times on screen")
            }
        }
        .lineLimit(1)
    }
}

/// A picture as a button: a click opens it large in Quick Look, Space does while the pointer is over it, and its menu has
/// the rest. The one on show at the playhead has a moss ring.
struct RecordingPictureButton: View {
    let moment: RecordingMoment
    let page: RecordingPage
    /// The longest side to decode, about twice the points it's drawn at.
    let pixels: Int
    var aspect: CGFloat?
    var radius: CGFloat = Radius.row
    /// The chapter it illustrates, for taking it out.
    var chapter: Int?
    @State private var hovering = false

    var body: some View {
        Button { page.open(moment) } label: {
            ScreenThumbnail(url: page.imageURL(moment), pixels: pixels, size: CGSize(width: moment.width, height: moment.height),
                            aspect: aspect, radius: radius)
                .overlay {
                    let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
                    if page.player.picture == moment.id { shape.strokeBorder(GoblinBrand.moss, lineWidth: 2) }
                    else if hovering { shape.strokeBorder(.primary.opacity(0.3), lineWidth: 1) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hovering = inside
            if inside { page.preview.hovered = moment.id } else if page.preview.hovered == moment.id { page.preview.hovered = nil }
        }
        .help("\(MeetingTimeline.clock(moment.at)) · \(moment.reason.words)")
        .accessibilityLabel(label).accessibilityHint("Opens it large")
        .contextMenu { menu }
    }

    /// "Picture at 4:02, only on screen briefly, shown 3 times: Folder unavailable".
    private var label: String {
        let text = (moment.text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return "Picture at \(MeetingTimeline.clock(moment.at)), \(moment.reason.words.lowercased())"
            + (moment.spans.count > 1 ? ", shown \(moment.spans.count) times" : "") + (text.isEmpty ? "" : ": \(text.prefix(160))")
    }

    @ViewBuilder private var menu: some View {
        if page.canPlay {
            ForEach(moment.spans.map(\.start), id: \.self) { at in Button(page.playTitle(at)) { page.play(from: at) } }
        }
        Button("Open in Quick Look") { page.open(moment) }
        Divider()
        Button("Copy Image") {
            guard let image = NSImage(contentsOf: page.imageURL(moment)) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([image])
        }
        Button("Copy Text") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(moment.text ?? "", forType: .string)
        }
        .disabled((moment.text ?? "").isEmpty)
        if let chapter {
            Divider()
            Button("Remove From Summary") { page.remove(moment, fromChapter: chapter) }
        }
    }
}

extension RecordingMoment.Reason {
    /// Why it was kept, in words.
    var words: String {
        switch self {
        case .scene: "A new scene"
        case .brief: "On screen only briefly"
        case .change: "Part of the screen changed"
        case .coverage: "Kept along a long stretch"
        case .marked: "You kept this one"
        case .inspected: "Looked up for the summary"
        }
    }
}
