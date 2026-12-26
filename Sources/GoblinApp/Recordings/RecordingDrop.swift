import AppKit
import GoblinMeetings
import SwiftUI
import UniformTypeIdentifiers

extension View {
    /// Files and links dropped anywhere on the window or the popover become recordings. `open` brings up their page, and
    /// `corner` is the popover's own, so the prompt stays inside it.
    func acceptsRecordings(_ recordings: RecordingsController, corner: CGFloat = 0, open: @escaping () -> Void) -> some View {
        modifier(RecordingDropArea(recordings: recordings, corner: corner, open: open))
    }
}

private struct RecordingDropArea: ViewModifier {
    let recordings: RecordingsController
    let corner: CGFloat
    let open: () -> Void
    @State private var targeted = false
    @State private var isLink = false

    func body(content: Content) -> some View {
        content
            .overlay { if targeted { RecordingDropPrompt(isLink: isLink, corner: corner).transition(.opacity) } }
            .animation(.easeOut(duration: 0.12), value: targeted)
            .onDrop(of: [.fileURL, .url], delegate: RecordingDrop(recordings: recordings, targeted: $targeted, isLink: $isLink, open: open))
    }
}

/// What's being dragged, read from the drag's own pasteboard. A drop's item providers can't say what kind of file
/// they hold until it lands, and a page that lights up for a PDF would promise something it can't do.
struct RecordingDrag {
    /// Every file, so one that isn't a recording is refused by name instead of skipped.
    var files: [URL]
    var link: String?
    var isWanted: Bool

    @MainActor static var pasteboard = NSPasteboard(name: .drag)

    @MainActor init(_ pasteboard: NSPasteboard = RecordingDrag.pasteboard) {
        func urls(_ options: [NSPasteboard.ReadingOptionKey: Any]) -> [URL] {
            pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
        }
        files = urls([.urlReadingFileURLsOnly: true])
        link = files.isEmpty ? urls([:]).map(\.absoluteString).first { (try? RecordingLink($0)) != nil } : nil
        isWanted = link != nil || !urls([.urlReadingFileURLsOnly: true, .urlReadingContentsConformToTypes: [UTType.audiovisualContent.identifier]]).isEmpty
    }
}

private struct RecordingDrop: DropDelegate {
    let recordings: RecordingsController
    @Binding var targeted: Bool
    @Binding var isLink: Bool
    let open: () -> Void

    func validateDrop(info: DropInfo) -> Bool { RecordingDrag().isWanted }
    func dropEntered(info: DropInfo) {
        isLink = RecordingDrag().link != nil
        targeted = true
    }
    func dropExited(info: DropInfo) { targeted = false }
    // The original stays where it is.
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }

    func performDrop(info: DropInfo) -> Bool {
        targeted = false
        let drag = RecordingDrag()
        guard drag.isWanted else { return false }
        open()
        if let link = drag.link {
            do { try recordings.add(link: link) } catch { recordings.problem = error.localizedDescription }
        } else { recordings.add(files: drag.files) }
        return true
    }
}

/// Over the whole window or popover while a recording hangs over it.
struct RecordingDropPrompt: View {
    var isLink = false
    var corner: CGFloat = 0

    var body: some View {
        let edge = RoundedRectangle(cornerRadius: Radius.module, style: .continuous)
        ZStack {
            GoblinBrand.caseBackground.opacity(0.8)
            VStack(spacing: 6) {
                Image(systemName: "square.and.arrow.down").font(.system(size: 28)).foregroundStyle(GoblinBrand.mossText)
                Text("Drop it and I'll transcribe it.").font(.cardTitle)
                Text(isLink ? "I'll fetch it first." : "Your file stays where it is.").font(.status).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 32).padding(.vertical, 24)
            .background(GoblinBrand.plate, in: RoundedRectangle(cornerRadius: Radius.plate, style: .continuous))
        }
        .overlay { edge.strokeBorder(GoblinBrand.moss, lineWidth: 3).padding(8) }
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
