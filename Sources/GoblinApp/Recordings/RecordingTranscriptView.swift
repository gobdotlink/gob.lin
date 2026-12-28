import AppKit
import GoblinMeetings
import SwiftUI

/// What was said, a paragraph at a time, with the pictures between; for a silent video, the text read off its pictures.
/// It sits beside the page where there's room and the video is worth keeping in view, and closes the page otherwise.
/// Its find field looks through both what was said and what was on screen.
struct RecordingTranscriptPanel: View {
    static let width: CGFloat = 320
    let page: RecordingPage

    var body: some View {
        VStack(spacing: 0) {
            RecordingTranscriptHeader(page: page).padding(.horizontal, 14).padding(.top, 10)
                .overlay(alignment: .bottom) { Hairline() }
            // Isolates the lazy stack from the size queries around it, as the meeting's transcript does.
            GeometryReader { geometry in
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) { RecordingTranscriptRows(page: page, beside: true) }
                            .padding(.horizontal, 8).padding(.vertical, 8)
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .scrollEdgeEffectStyle(.hard, for: .top)
                    .onScrollPhaseChange { _, phase in if phase == .interacting || phase == .tracking { page.following = false } }
                    .background { RecordingScroller(page: page, proxy: proxy) }
                }
            }
            .overlay(alignment: .bottom) { ShowCurrentLineButton(page: page).padding(.bottom, 10) }
        }
        .frame(width: Self.width)
        .background(GoblinBrand.plate)
        .overlay(alignment: .leading) { Rectangle().fill(.primary.opacity(0.1)).frame(width: 0.5) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Transcript")
    }
}

/// Scrolls to the line being said while the transcript is followed, and to a row asked for. A view of its own, so a new
/// line redraws only this.
struct RecordingScroller: View {
    let page: RecordingPage
    let proxy: ScrollViewProxy
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Color.clear
            .onChange(of: page.player.line) { _, line in
                if let line, page.following, page.player.playing || page.player.youTube != nil, page.query.isEmpty { show(.line(line)) }
            }
            .onChange(of: page.reveal, initial: true) { _, row in
                guard let row else { return }
                page.reveal = nil
                // Find has just closed; the rows come back first.
                DispatchQueue.main.async { proxy.scrollTo(row, anchor: .center) }
            }
            .onChange(of: page.match) { _, match in if let match { proxy.scrollTo(match) } }
            .onChange(of: page.goesToTranscript) { _, goes in
                guard goes else { return }
                page.goesToTranscript = false
                page.following = false
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { proxy.scrollTo(RecordingTranscriptHeader.place, anchor: .top) }
            }
    }

    private func show(_ row: RecordingPage.Row.ID) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { proxy.scrollTo(row, anchor: .center) }
    }
}

/// Offered while it plays and the transcript was scrolled elsewhere.
struct ShowCurrentLineButton: View {
    let page: RecordingPage

    var body: some View {
        if page.player.playing, !page.following, let line = page.player.line, page.query.isEmpty {
            Button("Show Current Line", systemImage: "text.line.first.and.arrowtriangle.forward") {
                page.following = true
                page.reveal = .line(line)
            }
            .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small).font(.status)
            .background(GoblinBrand.plate, in: Capsule())
            .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
        }
    }
}

/// The title, how much there is, Copy, and the find field with its count and its next and previous.
struct RecordingTranscriptHeader: View {
    /// Where it starts when it closes the page.
    static let place = "transcript"
    let page: RecordingPage
    @FocusState private var finding: Bool

    private var title: String { page.turns.isEmpty ? "On screen" : "Transcript" }

    private var count: String {
        if page.turns.isEmpty { return "text from \(page.moments.count == 1 ? "1 picture" : "\(page.moments.count) pictures")" }
        return page.turns.count == 1 ? "1 paragraph" : "\(page.turns.count.formatted()) paragraphs"
    }

    var body: some View {
        @Bindable var page = page
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                CapsHeader(title).accessibilityAddTraits(.isHeader)
                Text(count).font(.meta).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                if !page.turns.isEmpty { CopyIconButton(title: "Copy Transcript") { await page.text(.words) } }
            }
            SearchField(prompt: "Find in this recording", text: $page.query)
                .focused($finding)
                .onSubmit { page.step(1) }
                .onExitCommand { page.query = "" }
                .onChange(of: page.startsFind, initial: true) { _, starts in
                    guard starts else { return }
                    page.startsFind = false
                    // The field may only just have come into being.
                    DispatchQueue.main.async { finding = true }
                }
            if !page.query.trimmingCharacters(in: .whitespaces).isEmpty { found }
            else if let note { Text(note).font(.meta).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(.bottom, 8)
    }

    /// What the times and names can't tell, said once above them.
    private var note: String? {
        guard let transcript = page.transcript, !transcript.turns.isEmpty else {
            if let warning = page.transcript?.missingNote { return warning + " This is the text I read on screen." }
            guard page.recording.transcript.status == .skipped, let why = page.recording.transcript.message else { return nil }
            return "\(why.hasSuffix(".") ? String(why.dropLast()) : why), so this is the text I read on screen."
        }
        let untimed = "Times are approximate: each one marks where a passage starts."
        let notes = [transcript.missingNote, transcript.hasWordTimes ? nil : untimed, transcript.speakersNote]
        return notes.contains { $0 != nil } ? notes.compactMap { $0 }.joined(separator: " ") : nil
    }

    private var found: some View {
        let shown = page.matches.filter { if case .shown = $0.place { true } else { false } }.count, said = page.matches.count - shown
        let kinds = [said > 0 ? "\(said) said" : nil, shown > 0 ? "\(shown) on screen" : nil].compactMap { $0 }.joined(separator: ", ")
        return HStack(spacing: 4) {
            Text(page.matches.isEmpty ? "Not said or shown anywhere" : (page.match.map { "\($0 + 1) of \(page.matches.count) · " } ?? "") + kinds)
                .font(.meta).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            Spacer(minLength: 4)
            Group {
                Button { page.step(-1) } label: { IconButtonLabel(symbol: "chevron.up") }
                    .keyboardShortcut("g", modifiers: [.command, .shift]).help("Previous Match (⇧⌘G)").accessibilityLabel("Previous Match")
                Button { page.step(1) } label: { IconButtonLabel(symbol: "chevron.down") }
                    .keyboardShortcut("g").help("Next Match (⌘G)").accessibilityLabel("Next Match")
            }
            .buttonStyle(.plain).disabled(page.matches.isEmpty)
        }
    }
}

/// The rows themselves, for a lazy stack: paragraphs and pictures, or the matches while finding.
struct RecordingTranscriptRows: View {
    let page: RecordingPage
    /// In the narrow panel beside the page, rather than across the page.
    let beside: Bool

    /// Room for "1:04:02" once the recording runs past an hour.
    private var gutter: CGFloat { page.length >= 3_600 ? 48 : 38 }

    var body: some View {
        if page.query.trimmingCharacters(in: .whitespaces).isEmpty {
            ForEach(page.rows) { row in RecordingTranscriptRow(row: row, page: page, gutter: gutter, beside: beside) }
        } else {
            ForEach(page.matches) { match in RecordingMatchRow(match: match, page: page, gutter: gutter) }
        }
    }
}

/// Wrapping the switch in a view of its own keeps the lazy stack's `ForEach` flat.
private struct RecordingTranscriptRow: View {
    let row: RecordingPage.Row
    let page: RecordingPage
    let gutter: CGFloat
    let beside: Bool

    var body: some View {
        switch row {
        case .line(let turn, let showsName): RecordingLineRow(turn: turn, showsName: showsName, page: page, gutter: gutter, beside: beside)
        case .picture(let moment): RecordingPictureRow(moment: moment, page: page, gutter: gutter)
        }
    }
}

private struct RecordingLineRow: View {
    let turn: TranscriptTurn
    let showsName: Bool
    let page: RecordingPage
    let gutter: CGFloat
    let beside: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if showsName {
                VoiceNameButton(voice: turn.speaker, label: turn.label, page: page) {
                    Text(turn.speaker).font(.meta.weight(.semibold))
                        .foregroundStyle(page.colors(turn.speaker).map { AnyShapeStyle($0) } ?? AnyShapeStyle(GoblinBrand.plateDetail))
                        .underline(MeetingTimeline.isUnnamed(turn.speaker), pattern: .dash)
                }
                .padding(.leading, gutter + 8)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                RecordingTime(at: turn.start, page: page, lead: 0, inScript: true).frame(width: gutter, alignment: .leading)
                Text(turn.text).font(beside ? .row : .transcript).lineSpacing(beside ? 2 : 3)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    // A click on the words plays from them, through `RecordingInput`: selectable text keeps taps from the row.
                    .background { RecordingLineMark(start: turn.start) }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, showsName ? 6 : 4)
        .background { LineHighlight(id: turn.id, page: page) }
        .contentShape(Rectangle())
        .contextMenu {
            if page.canPlay { Button(page.playTitle(turn.start), action: play) }
            Button("Copy Paragraph") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(turn.text, forType: .string)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: page.playTitle(turn.start)) { play() }
    }

    private func play() { page.play(from: turn.start, lead: 0, inScript: true) }
}

/// The tint behind the line at the playhead; only this redraws when the line changes.
private struct LineHighlight: View {
    let id: UUID
    let page: RecordingPage

    var body: some View {
        RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
            .fill(page.player.line == id ? AnyShapeStyle(GoblinBrand.selection) : AnyShapeStyle(.clear))
    }
}

/// A picture between the lines, where it first showed, with the start of the text on it.
private struct RecordingPictureRow: View {
    let moment: RecordingMoment
    let page: RecordingPage
    let gutter: CGFloat

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            RecordingTime(at: moment.spans.first?.start ?? moment.at, page: page, inScript: true).frame(width: gutter, alignment: .leading)
            RecordingPictureButton(moment: moment, page: page, pixels: 240, aspect: page.shape, radius: 6).frame(width: page.shape < 1 ? 56 : 112)
            VStack(alignment: .leading, spacing: 4) {
                let text = (moment.text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
                Text(text.isEmpty ? moment.reason.words : text).font(.status).foregroundStyle(GoblinBrand.plateDetail)
                    .lineLimit(4).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                if moment.spans.count > 1 { RecordingVisits(moment: moment, page: page, again: true) }
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 6)
    }
}

/// One match: when, the words around it, and whether it was said or on screen.
private struct RecordingMatchRow: View {
    let match: RecordingFind.Match
    let page: RecordingPage
    let gutter: CGFloat

    var body: some View {
        Button { page.play(match) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(MeetingTimeline.clock(match.at)).font(.meta).monospacedDigit().foregroundStyle(GoblinBrand.mossText)
                    .frame(width: gutter, alignment: .leading)
                VStack(alignment: .leading, spacing: 3) {
                    Text(words).font(.row).lineSpacing(2).lineLimit(3)
                    Label(place, systemImage: isShown ? "photo" : "quote.opening").font(.meta).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 6).padding(.vertical, 7)
            .background(page.match == match.id ? AnyShapeStyle(GoblinBrand.selection) : AnyShapeStyle(.clear),
                        in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!page.canPlay)
        .contextMenu {
            if page.canPlay { Button(page.playTitle(match.at)) { page.play(match) } }
            Button("Show in Transcript") { page.showInTranscript(match) }
            if case .shown(let id, _, _) = match.place, let moment = page.moment(id) { Button("Open Picture") { page.open(moment) } }
        }
        .accessibilityLabel("\(place) at \(MeetingTimeline.clock(match.at)): \(match.before)\(match.hit)\(match.after)")
        .accessibilityHint(page.playTitle(match.at))
        .accessibilityAddTraits(page.match == match.id ? .isSelected : [])
    }

    private var isShown: Bool { if case .shown = match.place { true } else { false } }

    private var place: String {
        switch match.place {
        case .said(let turn):
            guard page.voices.count > 1, let speaker = page.turns.first(where: { $0.id == turn })?.speaker else { return "Said" }
            return "Said by \(speaker)"
        case .shown(_, let visit, let of): return of > 1 ? "On screen, \(visit) of \(of) times" : "On screen"
        }
    }

    private var words: AttributedString {
        var hit = AttributedString(match.hit)
        hit.inlinePresentationIntent = .stronglyEmphasized
        hit.backgroundColor = GoblinBrand.selection
        return AttributedString(match.before) + hit + AttributedString(match.after)
    }
}

// MARK: - Times

/// A time in moss that plays from there, or opens the original site. Plain when neither can.
struct RecordingTime: View {
    let at: Double
    let page: RecordingPage
    var lead = RecordingPlayer.lead
    var inScript = false

    var body: some View {
        let clock = Text(MeetingTimeline.clock(at)).font(.meta).monospacedDigit()
        if page.canPlay {
            Button { page.play(from: at, lead: lead, inScript: inScript) } label: {
                clock.foregroundStyle(GoblinBrand.mossText).padding(.vertical, 2).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(page.playTitle(at)).accessibilityLabel(page.playTitle(at))
        } else {
            clock.foregroundStyle(.secondary)
        }
    }
}

// MARK: - Voices

/// Who talks, one name each with its colour and how long. A name is a button that names it. A voice without one says so, or
/// asks about whoever in People it sounds very like.
struct RecordingVoices: View {
    let page: RecordingPage

    var body: some View {
        if page.hasVoices {
            FlowRows(spacing: 4) {
                ForEach(page.voices) { voice in
                    VoiceNameButton(voice: voice.name, page: page) {
                        HStack(spacing: 5) {
                            let color = page.colors(voice.name) ?? .secondary
                            Circle().strokeBorder(color, style: StrokeStyle(lineWidth: voice.needsName ? 1.5 : 4.5, dash: voice.needsName ? [2, 1.5] : []))
                                .frame(width: 9, height: 9)
                            Text(voice.name).font(.status.weight(.medium)).lineLimit(1)
                                .foregroundStyle(page.notVoices.contains(voice.name) ? AnyShapeStyle(GoblinBrand.plateDetail) : AnyShapeStyle(.primary))
                            Text(MeetingTimeline.length(voice.talkSeconds)).font(.meta).foregroundStyle(.secondary).monospacedDigit()
                            if voice.needsName {
                                Text(page.hints.likely[voice.name].map { "\($0)?" } ?? "Who's This?")
                                    .font(.meta.weight(.medium)).foregroundStyle(GoblinBrand.mossText).lineLimit(1)
                            }
                        }
                        .padding(.trailing, 10).frame(height: 24)
                    }
                }
            }
        }
    }
}

/// A voice's name; a click opens Who's This? for it.
struct VoiceNameButton<Face: View>: View {
    let voice: String
    /// The voice of the line it's on, when several share the name.
    var label: String? = nil
    let page: RecordingPage
    @ViewBuilder let face: Face

    @State private var naming = false

    var body: some View {
        Button {
            page.listen()
            naming = true
        } label: { face.contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .help(notVoice ? "Change this back to a voice" : reason ?? "Name this voice").accessibilityLabel(voice).accessibilityHint(hint)
            .popover(isPresented: $naming, arrowEdge: .bottom) { RecordingWhoIsThis(voice: voice, label: label, page: page) { naming = false } }
    }

    private var notVoice: Bool { page.notVoices.contains(voice) }
    private var reason: String? { page.reason(voice, label.map { [$0] }) }
    private var hint: String {
        notVoice ? "Changes this back to a voice" : page.hints.likely[voice].map { "Sounds like \($0). Names this voice" }
            ?? reason.map { "\($0) Renames this voice" } ?? "Names this voice"
    }
}

/// Who's This? for a recording's voice.
struct RecordingWhoIsThis: View {
    let voice: String
    var label: String? = nil
    let page: RecordingPage
    let onClose: () -> Void

    @State private var picked: String?

    var body: some View {
        // The voice it opened for, until the person picks another: never a different one because names changed meanwhile.
        let heard = page.heard(voice), chosen = picked ?? label
        if let one = heard.first(where: { one in chosen.map { one.labels.contains($0) } ?? page.isGuess(voice, one.labels) }) ?? (chosen == nil ? heard.first : nil) {
            VStack(alignment: .leading, spacing: 0) {
                if heard.count > 1 { which(heard, one) }
                // A view for each, so what was typed or playing for one isn't taken for another.
                who(one, turns: page.turns.filter { $0.speaker != voice || one.labels.contains($0.label ?? $0.speaker) }).id(one.id)
            }
            .onChange(of: one.id, initial: true) {
                picked = one.id
                page.asking = .init(voice: voice, labels: one.labels)
            }
            .onDisappear { if page.asking?.labels == one.labels { page.asking = nil } }
        } else {
            Color.clear.frame(width: 1, height: 1).onAppear(perform: onClose)
        }
    }

    /// Which of the voices I gave one name to, by when each is first heard and what it says there.
    private func which(_ heard: [RecordingPage.Heard], _ one: RecordingPage.Heard) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(heard.count) voices here are named \(voice). Change one at a time:")
                .font(.status).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Picker("Voice to Change", selection: Binding { one.id } set: { picked = $0 }) {
                ForEach(heard) { one in
                    let words = one.first.text.split(separator: " ")
                    Text("\(MeetingTimeline.clock(one.first.start)) “\(words.prefix(6).joined(separator: " "))\(words.count > 6 ? "…" : "")”").tag(one.id)
                }
            }
            .pickerStyle(.menu).labelsHidden()
        }
        .padding([.horizontal, .top], 18).frame(width: 400, alignment: .leading)
    }

    /// `turns` leaves out the lines of any other voice with the same name.
    @ViewBuilder private func who(_ one: RecordingPage.Heard, turns: [TranscriptTurn]) -> some View {
        if let lane = MeetingTimeline.lanes(turns).first(where: { $0.name == voice }) {
            let notVoice = page.notVoices.contains(voice)
            // What isn't a voice is nobody to be the same as.
            WhoIsThisView(meeting: nil, lane: lane, lanes: page.voices.filter { !page.notVoices.contains($0.name) }, turns: turns,
                          participants: MeetingParticipants(),
                          voiceSuggestions: page.hints.suggestions[voice] ?? [], people: page.hints.people,
                          remembersVoices: page.hints.remembered, footnote: footnote(one),
                          question: page.voiceQuestion.map(question),
                          onNotVoice: lane.needsName ? { onClose(); page.markNotVoice(voice, true) } : nil,
                          onIsVoice: notVoice ? { onClose(); page.markNotVoice(voice, false) } : nil,
                          renaming: !lane.needsName && !notVoice, confirms: page.isGuess(voice, one.labels), player: page.clips,
                          onName: { onClose(); page.rename(voice, one, to: $0) },
                          onRemoveName: { onClose(); page.rename(voice, one, to: "") },
                          // The line can be where this came from, which would scroll away under it.
                          onShowInTranscript: { onClose(); page.show($0) },
                          onClose: onClose)
        }
    }

    /// Asked where it matters, once each: Remember voices was turned on for meetings, which says nothing about recordings,
    /// and a yes for recordings as they're opened says nothing about the ones named before.
    private func question(_ asked: RecordingPage.VoiceQuestion) -> WhoIsThisView.Question {
        switch asked {
        case .recordings:
            .init(title: "Remember voices in recordings too?",
                  detail: "I'd make voiceprints from this recording, from ones where you've already named voices, and from others as you add or open them, to name voices I know and ask when I'm not sure. They stay on this Mac, even with Sync Meetings on.",
                  yes: "Remember", no: "Only Meetings") { page.rememberVoices($0) }
        case .named(let count):
            .init(title: "Include voices you've already named?",
                  detail: "\(count == 1 ? "Another recording has" : "\(count) other recordings have") names I haven't learned from. I'd make voiceprints from \(count == 1 ? "it" : "them") too, to name those voices here and ask when I'm not sure. They stay on this Mac, even with Sync Meetings on.",
                  yes: "Include Them", no: "Leave Them Out") { page.rememberVoices($0) }
        }
    }

    private func footnote(_ one: RecordingPage.Heard) -> String {
        if let reason = page.reason(voice, one.labels) { return reason }
        return page.hints.remembered ? (MeetingTimeline.isUnnamed(voice) ? "If you name this voice, I'll remember it for next time, on this Mac only."
                                    : "I'll remember this voice for next time, on this Mac only.")
            : page.hints.canRemember ? "I only remember voices from meetings. You can change that in People."
            : "Remember voices is off. I won't recognize this voice in other recordings."
    }
}
