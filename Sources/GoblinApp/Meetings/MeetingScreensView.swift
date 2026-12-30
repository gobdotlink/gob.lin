import AppKit
import GoblinMeetings
import ImageIO
import Quartz
import SwiftUI
import UniformTypeIdentifiers

/// A meeting's shared screens as its page draws them: the screens, the notes' captions, whose colour each share is
/// in, and what a click or the context menu does. Built by the meeting page and handed to the notes, the transcript
/// and the player strip.
struct MeetingScreensContext {
    let directory: URL
    /// Every screen kept, in the order kept.
    let screens: [MeetingScreen]
    let colors: VoiceColors
    /// Shown names that mean this Mac's person.
    let you: Set<String>
    let preview: ScreenPreview
    /// The meeting has audio to play from a screen's time.
    var hasAudio = true
    /// The notes' caption for each screen they saw.
    var captions: [Int: String] = [:]
    /// Screens the notes placed under a section.
    var placed: Set<Int> = []
    /// Play from a moment and show it in the transcript, like every time in the notes.
    var onMoment: (Double) -> Void = { _ in }
    var onPlay: (Double) -> Void = { _ in }
    var onShowInTranscript: (MeetingScreen) -> Void = { _ in }
    var onRemoveFromNotes: (MeetingScreen) -> Void = { _ in }
    var onDelete: (MeetingScreen) -> Void = { _ in }

    func screen(_ id: Int) -> MeetingScreen? { screens.first { $0.id == id } }
    func url(_ screen: MeetingScreen) -> URL { MeetingScreens.imageURL(screen, in: directory) }

    func isYou(_ sharer: String?) -> Bool { sharer.map { $0 == "You" || you.contains($0) } ?? false }

    /// The sharer's voice colour when they're a voice in this meeting, moss for you, otherwise secondary.
    func color(_ sharer: String?) -> Color {
        if isYou(sharer) { return GoblinBrand.mossText }
        return sharer.flatMap { colors($0) } ?? .secondary
    }

    /// "Sam Okafor's screen", "Your screen", or "A shared screen" when the call app didn't say whose.
    func whose(_ screen: MeetingScreen) -> String {
        if isYou(screen.sharer) { return "Your screen" }
        return screen.sharer.map { "\($0)'s screen" } ?? "A shared screen"
    }

    /// "Sam Okafor's screen at 8.40": Quick Look's title and the name Save As offers.
    func title(_ screen: MeetingScreen) -> String {
        "\(whose(screen)) at \(MeetingTimeline.clock(screen.at).replacingOccurrences(of: ":", with: "."))"
    }

    /// What VoiceOver reads: the caption, whose screen it is, and when.
    func label(_ screen: MeetingScreen) -> String {
        [captions[screen.id], "\(whose(screen)) at \(MeetingTimeline.clock(screen.at))"].compactMap { $0 }.joined(separator: ". ")
    }

    /// The screen on show at `time`: the latest one whose span holds it.
    func showing(at time: Double) -> MeetingScreen? {
        screens.filter { $0.spans.contains { $0.start <= time && time < $0.end } }.max { $0.at < $1.at }
    }

    /// One share: screens kept one after another from the same person through the same app.
    struct Run: Identifiable {
        var screens: [MeetingScreen]
        var id: Int { screens[0].id }
        var sharer: String? { screens[0].sharer }
        var source: String? { screens[0].source }
        var start: Double { screens[0].at }
        var end: Double { screens.map { $0.spans.first?.end ?? $0.at }.max() ?? start }
    }

    var runs: [Run] {
        // ponytail: a share is consecutive screens with the same sharer and app; a share id from capture would be exact.
        screens.sorted { $0.at < $1.at }.reduce(into: []) { runs, screen in
            if let last = runs.last?.screens.last, last.sharer == screen.sharer, last.source == screen.source {
                runs[runs.count - 1].screens.append(screen)
            } else {
                runs.append(Run(screens: [screen]))
            }
        }
    }

    /// Opens Quick Look on `screen`, stepping through every screen of this meeting.
    @MainActor func open(_ screen: MeetingScreen) {
        preview.items = screens.map { ScreenPreview.Item(id: $0.id, url: url($0), title: title($0)) }
        preview.open(screen.id)
    }
}

// MARK: - Images

/// Screen images drawn at the size they're shown: read off the main thread and downsampled with ImageIO, since a
/// meeting can have dozens of screens at full resolution.
enum ScreenImages {
    /// Aims for 128 MB, about what the longest recording's page draws; NSCache decides when to let go of pictures and
    /// which. Without a limit, every recording and meeting opened kept its pictures until the app quit. A view holds on
    /// to the one it shows.
    // NSCache is safe to use from any thread.
    nonisolated(unsafe) private static let cache = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 128 << 20
        return cache
    }()

    @MainActor static func cached(_ url: URL, pixels: Int, revision: Int = 0) -> CGImage? {
        cache.object(forKey: key(url, pixels, revision))
    }

    static func load(_ url: URL, pixels: Int, revision: Int = 0) async -> CGImage? {
        let key = key(url, pixels, revision)
        if let hit = cache.object(forKey: key) { return hit }
        let image = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: pixels, kCGImageSourceShouldCacheImmediately: true]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value
        if let image { cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height) }
        return image
    }

    /// `revision` goes up when the file is written again: a screen still showing in a call has its image replaced by a
    /// better one. A kept meeting's images don't change, so they stay at 0.
    static func key(_ url: URL, _ pixels: Int, _ revision: Int) -> NSString { "\(url.path)#\(pixels)#\(revision)" as NSString }
}

/// A screen's picture: content, not a box, so no plate, radius 8 and a 0.5 pt hairline. `aspect` crops it to a
/// shape (a grid of thumbnails); nil shows the whole picture.
struct ScreenThumbnail: View {
    let url: URL
    /// The longest side to decode, in pixels: about twice the points it's drawn at.
    let pixels: Int
    let size: CGSize
    var aspect: CGFloat? = nil
    var radius: CGFloat = Radius.row
    /// Bump it when the file is written again, to draw the new image.
    var revision = 0

    @State private var image: CGImage?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Color.primary.opacity(0.05)
            .aspectRatio(aspect ?? (size.height > 0 ? size.width / size.height : 1.6), contentMode: .fit)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                }
            }
            .clipShape(shape)
            .overlay { shape.strokeBorder(.primary.opacity(0.14), lineWidth: 0.5) }
            .task(id: ScreenImages.key(url, pixels, revision)) {
                image = ScreenImages.cached(url, pixels: pixels, revision: revision)
                guard image == nil else { return }
                // A reused view moves on to the next screen before this one decodes: the old picture never lands on it.
                let loaded = await ScreenImages.load(url, pixels: pixels, revision: revision)
                if !Task.isCancelled { image = loaded }
            }
    }
}

// MARK: - A screen you can click

/// A screen's picture as a button: a click opens Quick Look, Space does too while it's hovered, and its context menu
/// has everything else. Hovering darkens its hairline and, on a figure, shows the open-larger glyph; the moss ring is
/// kept for the screen on show at the playhead.
struct ScreenButton: View {
    let screen: MeetingScreen
    let context: MeetingScreensContext
    let pixels: Int
    var aspect: CGFloat? = nil
    var radius: CGFloat = Radius.row
    /// Drawn with the moss ring: the screen on show at the playhead.
    var current = false

    @State private var hovering = false

    var body: some View {
        Button { context.open(screen) } label: {
            ScreenThumbnail(url: context.url(screen), pixels: pixels, size: CGSize(width: screen.width, height: screen.height),
                            aspect: aspect, radius: radius)
                .overlay {
                    let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
                    if current { shape.strokeBorder(GoblinBrand.moss, lineWidth: 2) }
                    else if hovering { shape.strokeBorder(.primary.opacity(0.3), lineWidth: 1) }
                }
                .overlay(alignment: .topTrailing) {
                    if hovering, pixels >= 600 {
                        Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
                            .frame(width: 22, height: 22).background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .padding(6).accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hovering = inside
            if inside { context.preview.hovered = screen.id } else if context.preview.hovered == screen.id { context.preview.hovered = nil }
        }
        .help(context.title(screen))
        .accessibilityLabel(context.label(screen))
        .accessibilityHint("Opens it in Quick Look")
        .contextMenu { ScreenMenu(screen: screen, context: context) }
    }
}

/// What a screen's context menu offers, wherever it is: the notes, Shared Screens or the transcript.
struct ScreenMenu: View {
    let screen: MeetingScreen
    let context: MeetingScreensContext

    var body: some View {
        if context.hasAudio { Button("Play From \(MeetingTimeline.clock(screen.at))") { context.onPlay(screen.at) } }
        Button("Show in Transcript") { context.onShowInTranscript(screen) }
        Button("Open in Quick Look") { context.open(screen) }
        Divider()
        Button("Copy Image") { copyImage() }
        Button("Copy Text") { copy(screen.text ?? "") }.disabled(screen.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        Button("Save As…") { saveAs() }
        Divider()
        if context.placed.contains(screen.id) { Button("Remove From Notes") { context.onRemoveFromNotes(screen) } }
        Button("Delete Screen…") { context.onDelete(screen) }
    }

    private func copyImage() {
        guard let image = NSImage(contentsOf: context.url(screen)) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func saveAs() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = context.title(screen)
        panel.allowedContentTypes = [.heic]
        panel.canCreateDirectories = true
        let source = context.url(screen)
        guard panel.runModal() == .OK, let target = panel.url else { return }
        // Read first and write atomically: a file already there is only replaced by a whole copy.
        do { try Data(contentsOf: source).write(to: target, options: .atomic) } catch { NSAlert(error: error).runModal() }
    }
}

/// A time in moss that plays from there and shows it in the transcript, like every time in the notes. Without audio
/// it only shows the moment in the transcript, and in the transcript itself it's plain text, since there's nothing to do.
struct ScreenTime: View {
    let at: Double
    var hasAudio = true
    var inTranscript = false
    let action: (Double) -> Void

    var body: some View {
        let clock = MeetingTimeline.clock(at)
        if inTranscript, !hasAudio {
            Text(clock).font(.meta).monospacedDigit().foregroundStyle(.secondary)
        } else {
            Button { action(at) } label: {
                Text(clock).font(.meta).monospacedDigit().foregroundStyle(GoblinBrand.mossText).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(hasAudio ? "Play from here and show it in the transcript" : "Show in Transcript")
            .accessibilityLabel(hasAudio ? "Play from \(clock)" : "Show \(clock) in Transcript")
        }
    }
}

// MARK: - In the notes

/// The screens the notes placed under a section, as figures: one is two-thirds wide, two sit side by side, three or
/// more go in thirds. Each has the notes' caption and its time.
struct ScreenFigures: View {
    let ids: [Int]
    let context: MeetingScreensContext

    var body: some View {
        let shown = ids.compactMap(context.screen)
        if !shown.isEmpty {
            ScreenGrid(columns: shown.count == 2 ? 2 : 3, span: shown.count == 1 ? 2 : 1, spacing: 14, rowSpacing: 14) {
                ForEach(shown) { screen in
                    VStack(alignment: .leading, spacing: 6) {
                        ScreenButton(screen: screen, context: context, pixels: shown.count == 1 ? 1_000 : 700)
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(context.captions[screen.id] ?? context.whose(screen)).font(.status).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                            ScreenTime(at: screen.at, hasAudio: context.hasAudio, action: context.onMoment)
                        }
                    }
                }
            }
            .padding(.leading, 24).padding(.top, 8).padding(.bottom, 4)
        }
    }
}

/// Every screen kept, grouped by share under the sharer's colour, name, app and when, six to a row. Near the end of
/// the page, so it's there with or without notes, and for screens the notes left out.
struct SharedScreensSection: View {
    let context: MeetingScreensContext

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                CapsHeader("Shared screens")
                Spacer(minLength: 8)
                Text(context.screens.count == 1 ? "1 screen" : "\(context.screens.count) screens").font(.meta).foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .padding(.bottom, 4)
            ForEach(context.runs) { run in
                HStack(spacing: 7) {
                    Circle().fill(context.color(run.sharer)).frame(width: 8, height: 8).accessibilityHidden(true)
                    Text(context.isYou(run.sharer) ? "You" : run.sharer ?? "Shared screen").font(.status.weight(.semibold))
                    Text(([run.source].compactMap { $0 } + ["\(MeetingTimeline.clock(run.start))–\(MeetingTimeline.clock(run.end))"])
                        .map { "· " + $0 }.joined(separator: " "))
                        .font(.status).foregroundStyle(.secondary).monospacedDigit()
                }
                .lineLimit(1)
                .padding(.top, 14).padding(.bottom, 8)
                .accessibilityElement(children: .combine)
                ScreenGrid(columns: 6, spacing: 10, rowSpacing: 10) {
                    ForEach(run.screens) { screen in
                        VStack(alignment: .leading, spacing: 4) {
                            ScreenButton(screen: screen, context: context, pixels: 280, aspect: 1.6)
                            ScreenTime(at: screen.at, hasAudio: context.hasAudio, action: context.onMoment)
                        }
                    }
                }
            }
        }
    }
}

/// Lays pictures out in equal columns, each `span` columns wide, wrapping onto new rows.
struct ScreenGrid: Layout {
    var columns: Int
    var span = 1
    var spacing: CGFloat
    var rowSpacing: CGFloat

    private func cell(_ width: CGFloat) -> CGFloat {
        let column = (width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        return column * CGFloat(span) + spacing * CGFloat(span - 1)
    }

    private var perRow: Int { max(1, columns / span) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 600
        let cell = cell(width)
        let heights = stride(from: 0, to: subviews.count, by: perRow).map { start in
            subviews[start..<min(start + perRow, subviews.count)].map { $0.sizeThatFits(ProposedViewSize(width: cell, height: nil)).height }.max() ?? 0
        }
        return CGSize(width: width, height: heights.reduce(0, +) + rowSpacing * CGFloat(max(0, heights.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let cell = cell(bounds.width)
        var y = bounds.minY
        for start in stride(from: 0, to: subviews.count, by: perRow) {
            let row = subviews[start..<min(start + perRow, subviews.count)]
            var height: CGFloat = 0
            for (offset, subview) in row.enumerated() {
                let size = subview.sizeThatFits(ProposedViewSize(width: cell, height: nil))
                subview.place(at: CGPoint(x: bounds.minX + CGFloat(offset) * (cell + spacing), y: y), proposal: ProposedViewSize(width: cell, height: size.height))
                height = max(height, size.height)
            }
            y += height + rowSpacing
        }
    }
}

// MARK: - In the transcript

/// A screen between the transcript's lines at the time it was kept: the time in the gutter, which plays from there,
/// a thumbnail and the caption. While playing, the screen on show gets the moss ring.
struct TranscriptScreenRow: View {
    let screen: MeetingScreen
    let context: MeetingScreensContext
    var current = false

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            ScreenTime(at: screen.at, hasAudio: context.hasAudio, inTranscript: true, action: context.onPlay).frame(width: 38, alignment: .leading)
            ScreenButton(screen: screen, context: context, pixels: 240, aspect: 1.6, radius: 6, current: current).frame(width: 112)
            Text(context.captions[screen.id] ?? context.whose(screen)).font(.status).foregroundStyle(.secondary).lineLimit(4)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 6).padding(.vertical, 6)
    }
}

// MARK: - Quick Look

/// Quick Look for a meeting's screens. The panel takes its items from whatever in the responder chain controls it, so
/// `QuickLookAnchor` puts a view in the page's chain that does; Space opens the hovered screen, or the one last
/// clicked while nothing else has the keyboard, like Finder.
@MainActor final class ScreenPreview: NSObject, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    final class Item: NSObject, QLPreviewItem {
        let id: Int
        let previewItemURL: URL?
        let previewItemTitle: String?

        init(id: Int, url: URL, title: String) {
            self.id = id
            previewItemURL = url
            previewItemTitle = title
        }
    }

    var items: [Item] = []
    var hovered: Int?
    var selected: Int?
    fileprivate weak var anchor: NSView?
    private var controlling = false

    func open(_ id: Int) {
        selected = id
        guard let anchor, let window = anchor.window, let index = items.firstIndex(where: { $0.id == id }) else { return }
        window.makeFirstResponder(anchor)
        guard let panel = QLPreviewPanel.shared() else { return }
        if controlling {
            panel.reloadData()
            panel.currentPreviewItemIndex = index
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    fileprivate func begin(_ panel: QLPreviewPanel) {
        controlling = true
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        if let index = items.firstIndex(where: { $0.id == selected }) { panel.currentPreviewItemIndex = index }
    }

    fileprivate func end(_ panel: QLPreviewPanel) {
        controlling = false
        panel.dataSource = nil
        panel.delegate = nil
    }

    /// Space over a screen, or on the last one clicked, opens Quick Look; Space again while it's open closes it.
    fileprivate func space(in window: NSWindow) -> Bool {
        // Typing a space in a field stays a space.
        if let text = window.firstResponder as? NSTextView, text.isEditable { return false }
        if controlling, let panel = QLPreviewPanel.shared(), panel.isVisible {
            panel.orderOut(nil)
            return true
        }
        guard let id = hovered ?? (window.firstResponder === anchor ? selected : nil) else { return false }
        open(id)
        return true
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { items.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        items.indices.contains(index) ? items[index] : nil
    }
}

/// The view that puts `ScreenPreview` in the page's responder chain and listens for Space.
struct QuickLookAnchor: NSViewRepresentable {
    let preview: ScreenPreview
    /// The page's screens, so Space over one opens Quick Look on the whole set.
    let items: [ScreenPreview.Item]

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.preview = preview
        preview.anchor = view
        preview.items = items
        return view
    }

    func updateNSView(_ view: AnchorView, context: Context) {
        view.preview = preview
        preview.anchor = view
        preview.items = items
    }

    final class AnchorView: NSView {
        var preview: ScreenPreview?
        private var monitor: Any?

        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 49, event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock).isEmpty
                else { return event }
                let number = event.windowNumber
                let handled = MainActor.assumeIsolated {
                    guard let self, let window = self.window, window.windowNumber == number else { return false }
                    return self.preview?.space(in: window) == true
                }
                return handled ? nil : event
            }
        }

        override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { preview != nil }
        override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { preview?.begin(panel) }
        override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { preview?.end(panel) }
    }
}
