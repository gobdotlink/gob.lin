import AppKit
import GoblinMeetings
import SwiftUI

/// Paste a link: one field, and one line on what happens with it. Nothing is asked of the site until Add. The field
/// fills only when the person pastes; opening the sheet never reads the clipboard.
struct RecordingLinkSheet: View {
    let recordings: RecordingsController
    let request: RecordingsController.LinkRequest
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    /// Nil until it has been looked for.
    @State private var canFetchPages: Bool?
    @State private var copied = false
    @FocusState private var focused: Bool

    init(recordings: RecordingsController, request: RecordingsController.LinkRequest, text: String = "", canFetchPages: Bool? = nil) {
        self.recordings = recordings
        self.request = request
        _text = State(initialValue: text)
        _canFetchPages = State(initialValue: canFetchPages)
    }

    var body: some View {
        let link = Result { try checked() }
        let ready = (try? link.get()).map { $0.kind == .media || canFetchPages == true || isKnown($0) } ?? false
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.cardTitle)
            TextField("Link", text: $text, prompt: Text(verbatim: "https://"))
                .textFieldStyle(.roundedBorder).controlSize(.large).font(.system(.body, design: .monospaced))
                .focused($focused)
                .labelsHidden().accessibilityLabel("Link")
                .padding(.top, 14)
            if needsTool(link) { install.padding(.top, 12) }
            else if !isEmpty, case .failure = link { StatusRow(.waiting, Text(line(link))).padding(.top, 8) }
            else { Text(line(link)).font(.status).foregroundStyle(GoblinBrand.plateDetail).fixedSize(horizontal: false, vertical: true).padding(.top, 8) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") {
                    do { try recordings.add(link: text) } catch { recordings.problem = error.localizedDescription }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction).prominent().disabled(!ready)
            }
            .closingActions().padding(.top, 20)
        }
        .padding(GoblinBrand.pagePadding)
        .frame(width: 460)
        .onAppear { focused = true }
        .task { await look() }
        // Back from installing it in Terminal.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await look() } }
    }

    private var title: String {
        if case .again(let recording) = request { "Paste the link to “\(recording.title)” again" } else { "Paste a link" }
    }

    private var isEmpty: Bool { text.allSatisfy(\.isWhitespace) }

    /// The link, when Add can use it: for one recording, only the link it came from.
    private func checked() throws -> RecordingLink {
        let link = try RecordingLink(text)
        if case .again(let recording) = request, recording.source.link?.identity != link.saved.identity {
            throw RecordingError.unsupportedLink("That isn't the link I fetched this from. To add it as a new recording, use Paste Link instead.")
        }
        return link
    }

    /// What Add will do, or why it can't.
    private func line(_ link: Result<RecordingLink, any Error>) -> String {
        guard !isEmpty else {
            if case .again = request { return "I didn't keep it, because it can hold a password." }
            return "The page of a video, or the address of an audio or video file."
        }
        switch link {
        case .failure(let error): return error.localizedDescription
        case .success(let link):
            if isKnown(link) { return "That one's already here. I'll show it to you." }
            return "I'll fetch it from \(link.site), then transcribe it on this Mac."
        }
    }

    /// Already here with nothing to fetch, so adding it only shows it.
    private func isKnown(_ link: RecordingLink) -> Bool {
        guard let here = recordings.existing(link), here.id != request.id else { return false }
        return !here.download.canRetry
    }

    private func needsTool(_ link: Result<RecordingLink, any Error>) -> Bool {
        guard canFetchPages == false, case .success(let link) = link else { return false }
        return link.kind == .page && !isKnown(link)
    }

    private var install: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                StatusLight(state: .waiting)
                Text("I need yt-dlp to fetch it, and that isn't on this Mac. Install it in Terminal, then come back here.")
                    .font(.status).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            HStack {
                Text(verbatim: RecordingDownloader.installCommand).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                Spacer()
                Button(copied ? "Copied" : "Copy Command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(RecordingDownloader.installCommand, forType: .string)
                    copied = true
                }
            }
            .padding(.leading, 17)
        }
        .padding(12)
        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: Radius.plate, style: .continuous))
    }

    private func look() async {
        guard recordings.canLookForTools else { return }
        canFetchPages = await RecordingDownloader.canFetchPages()
    }
}
