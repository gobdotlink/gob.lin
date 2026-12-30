import AppKit
import GoblinMeetings
import SwiftUI
import UniformTypeIdentifiers

/// What someone is given: a PDF anyone can open, or a file that adds the meeting to another gob.lin.
enum MeetingShareChoice {
    case pdf(MeetingSharePart), meeting
}

/// What the Share menu holds: the system's share menu, or the same copies saved. A copy goes only where the person sends
/// it. A row's context menu leaves saving to the toolbar, as its submenus shouldn't have any of their own.
struct MeetingShareItems: View {
    let onShare: (MeetingShareChoice) -> Void
    var onSave: ((MeetingShareChoice) -> Void)?

    var body: some View {
        Section {
            Button("Share Notes…") { onShare(.pdf(.notes)) }
            Button("Share Transcript…") { onShare(.pdf(.transcript)) }
            Button("Share Notes and Transcript…") { onShare(.pdf(.notesAndTranscript)) }
            if let onSave {
                Menu("Save as PDF") {
                    Button("Notes…") { onSave(.pdf(.notes)) }
                    Button("Transcript…") { onSave(.pdf(.transcript)) }
                    Button("Notes and Transcript…") { onSave(.pdf(.notesAndTranscript)) }
                }
            }
        }
        Section("For Someone with gob.lin") {
            Button("Share Meeting…") { onShare(.meeting) }
            if let onSave { Button("Save Meeting…") { onSave(.meeting) } }
        }
    }
}

/// Opens the system's share menu under the toolbar's Share button.
@MainActor final class MeetingSharer {
    fileprivate(set) weak var anchor: NSView?
    /// Kept while its menu is open.
    private var picker: NSSharingServicePicker?

    /// The window to share from, asked for before the copy is made: another can be in front by the time it is.
    var window: NSWindow? { anchor?.window ?? NSApp.keyWindow }

    func share(_ file: URL, in window: NSWindow) {
        let picker = NSSharingServicePicker(items: [file])
        self.picker = picker
        if let anchor, anchor.window === window, !anchor.isHiddenOrHasHiddenAncestor, !anchor.visibleRect.isEmpty {
            picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        } else if let page = window.contentView {
            // The button is in the toolbar's overflow menu, or its page has gone: the window's top trailing corner is the
            // nearest place to it.
            let top = page.isFlipped ? page.safeAreaInsets.top : page.bounds.maxY - page.safeAreaInsets.top - 1
            picker.show(relativeTo: NSRect(x: page.bounds.maxX - 60, y: top, width: 1, height: 1), of: page, preferredEdge: .minY)
        }
    }

    /// Asks where to save the copy; nil when the person cancels.
    static func destination(named name: String) -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [name.hasSuffix(".pdf") ? .pdf : UTType(exportedAs: MeetingShareCopy.meetingType)]
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// Marks where the share menu opens from.
struct MeetingShareAnchor: NSViewRepresentable {
    let sharer: MeetingSharer

    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { sharer.anchor = view }
}
