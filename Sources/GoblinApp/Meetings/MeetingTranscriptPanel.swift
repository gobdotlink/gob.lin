import AppKit
import GoblinMeetings
import SwiftUI

/// The transcript beside a meeting's notes, as a script: the time in a gutter, the name in the voice's colour when the
/// speaker changes, then the words. Marks sit between the lines as candle flags. Words I respelled have a dotted
/// underline; a line's context menu corrects a word by hand or puts a respelled one back. Shared screens sit between
/// the lines at the time they were kept, and the one on show while playing gets the moss ring. Its context menu also
/// gives a line to another speaker, for when the speaker model heard two people as one. Clicking a line plays it,
/// and the line playing takes the moss selection tint. Opened from the toolbar, or at a moment from a time in the
/// notes.
struct MeetingTranscriptPanel: View {
    static let width: CGFloat = 320

    let turns: [TranscriptTurn]
    let marks: [MeetingMark]
    /// The meeting's shared screens, placed between the lines.
    var screens: MeetingScreensContext? = nil
    let colors: VoiceColors
    /// Voices the person can name from here: a name that needs one opens Who's This?.
    let unnamed: Set<String>
    /// Shown names that mean this Mac's person.
    let you: Set<String>
    /// Processing is done: no lines means nobody said anything, not that they're still coming.
    var finished = false
    let player: MeetingPlayer
    /// How many lines and how long the audio is kept.
    let summary: String?
    /// The moment to show: set from a time in the notes, then scrolled to once.
    @Binding var focus: Focus?
    let onName: (String) -> Void
    /// Correct a word everywhere it was heard; true when it was saved.
    let onCorrect: (_ heard: String, _ meant: String, _ addToDictionary: Bool) async -> Bool
    let onPutBack: (TranscriptTurn.Respelling) -> Void
    /// Gives a line to another voice heard on its side of the call, or to a new one (nil).
    let onMove: (_ turn: TranscriptTurn, _ speaker: String?) -> Void
    let onCopy: () async -> String?
    let onClose: () -> Void

    @State private var search = ""
    @State private var correcting: UUID?

    /// A moment to show: a time in the notes, a clip's own line, or a screen's own row.
    struct Focus: Equatable {
        var at: Double
        var line: UUID? = nil
        var screen: Int? = nil
    }

    fileprivate enum RowID: Hashable {
        case turn(UUID)
        case mark(Int, Double)
        case screen(Int)
    }

    fileprivate enum Row: Identifiable {
        case turn(TranscriptTurn, showsName: Bool, showsTime: Bool)
        case mark(MeetingMark, Int)
        case screen(MeetingScreen)

        var id: RowID {
            switch self {
            case .turn(let turn, _, _): .turn(turn.id)
            case .mark(let mark, let index): .mark(index, mark.t)
            case .screen(let screen): .screen(screen.id)
            }
        }

        var turnID: UUID? {
            if case .turn(let turn, _, _) = self { return turn.id }
            return nil
        }
    }

    /// Turns with each mark and screen placed before the first turn after it, marks and screens in time order; the
    /// name when the speaker changes, the time then too, or once it has moved a minute.
    private var rows: [Row] {
        let query = search.trimmingCharacters(in: .whitespaces)
        // Stable: a mark and a screen at the same moment keep the mark first.
        let between: [(at: Double, row: Row)] = marks.enumerated().map { ($0.element.t, .mark($0.element, $0.offset)) }
            + (screens?.screens ?? []).map { ($0.at, .screen($0)) }
        var pending = between.enumerated().sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }.map(\.element)[...]
        var rows: [Row] = []
        var previous: String?
        var shownTime = -Double.infinity
        for turn in turns {
            while let next = pending.first, next.at <= turn.start {
                if query.isEmpty { rows.append(next.row) }
                pending.removeFirst()
            }
            if !query.isEmpty, !turn.text.localizedCaseInsensitiveContains(query), !turn.speaker.localizedCaseInsensitiveContains(query) { continue }
            let showsName = previous != turn.speaker
            let showsTime = showsName || turn.start - shownTime >= 60
            if showsTime { shownTime = turn.start }
            rows.append(.turn(turn, showsName: showsName, showsTime: showsTime))
            previous = turn.speaker
        }
        if query.isEmpty { rows += pending.map(\.row) }
        return rows
    }

    /// Each track's speakers in the order they first spoke: where a line can move to. None until processing is done.
    private var speakers: [MeetingTrack: [String]] {
        guard finished else { return [:] }
        var result: [MeetingTrack: [String]] = [:]
        for turn in turns where !(result[turn.track]?.contains(turn.speaker) ?? false) { result[turn.track, default: []].append(turn.speaker) }
        return result
    }

    var body: some View {
        let rows = self.rows
        let speakers = self.speakers
        return VStack(spacing: 0) {
            header
            // Isolates the lazy scroll view from stack/overlay size queries that can otherwise loop on variable-height rows.
            GeometryReader { geometry in
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            if turns.isEmpty {
                                Text(finished ? "Nobody said anything I could make out." : "The transcript comes once I've sorted out who said what.")
                                    .font(.status).foregroundStyle(.secondary)
                                    .padding(12)
                            } else if rows.isEmpty {
                                Text("No lines with “\(search)”.").font(.status).foregroundStyle(.secondary).padding(12)
                            }
                            ForEach(rows) { row in
                                TranscriptRow(row: row, screens: screens, colors: colors, unnamed: unnamed, you: you, player: player,
                                              correcting: correcting == row.turnID,
                                              turns: turns, speakers: speakers,
                                              onName: onName, onStartCorrecting: { correcting = $0 },
                                              onCorrect: onCorrect,
                                              onDoneCorrecting: { if correcting == row.turnID { correcting = nil } },
                                              onPutBack: onPutBack, onMove: onMove)
                            }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 8)
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .scrollEdgeEffectStyle(.hard, for: .top)
                    .onChange(of: focus, initial: true) { _, wanted in
                        guard let wanted else { return }
                        focus = nil
                        // A screen's own row: a search hides every screen, so it's cleared.
                        if let screen = wanted.screen {
                            let id = RowID.screen(screen)
                            if !rows.contains(where: { $0.id == id }) { search = "" }
                            DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) }
                            return
                        }
                        // The clip's own line, or the line being said at that moment, found in the whole transcript. A
                        // search is cleared only when it hides that line; the scroll waits for the row to be there.
                        guard let turn = wanted.line.flatMap({ id in turns.first { $0.id == id } })
                                ?? turns.last(where: { $0.start <= wanted.at + 0.01 }) ?? turns.first else { return }
                        let id = RowID.turn(turn.id)
                        if !search.isEmpty, !rows.contains(where: { $0.id == id }) { search = "" }
                        DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
        }
        .frame(width: Self.width)
        .background(GoblinBrand.plate)
        .overlay(alignment: .leading) { Rectangle().fill(.primary.opacity(0.1)).frame(width: 0.5) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Transcript")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                CapsHeader("Transcript")
                if let summary { Text(summary).font(.meta).foregroundStyle(.secondary).lineLimit(1) }
                Spacer(minLength: 4)
                if !turns.isEmpty { CopyIconButton(title: "Copy Transcript", text: onCopy) }
                Button(action: onClose) { IconButtonLabel(symbol: "xmark") }
                    .buttonStyle(.plain).help("Hide Transcript").accessibilityLabel("Hide Transcript")
            }
            if !turns.isEmpty { SearchField(prompt: "Find in transcript", text: $search) }
        }
        .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 8)
        .overlay(alignment: .bottom) { Hairline() }
    }

    /// The words, with each respelled one given a dotted underline.
    static func marked(_ text: String, respelled: [TranscriptTurn.Respelling]) -> AttributedString {
        var result = AttributedString(text)
        for fix in respelled {
            var searchStart = result.startIndex
            while searchStart < result.endIndex,
                  let range = result[searchStart...].range(of: fix.meant, options: [.caseInsensitive]) {
                result[range].underlineStyle = Text.LineStyle(pattern: .dot, color: GoblinBrand.mossText)
                searchStart = range.upperBound
            }
        }
        return result
    }
}

/// One row in the transcript's lazy stack. Wrapping the switch in a concrete view keeps `ForEach` flat, and pushes
/// playback observation down to each visible row's highlight instead of redrawing the whole panel at 20 Hz.
private struct TranscriptRow: View {
    let row: MeetingTranscriptPanel.Row
    let screens: MeetingScreensContext?
    let colors: VoiceColors
    let unnamed: Set<String>
    let you: Set<String>
    let player: MeetingPlayer
    let correcting: Bool
    let turns: [TranscriptTurn]
    let speakers: [MeetingTrack: [String]]
    let onName: (String) -> Void
    let onStartCorrecting: (UUID) -> Void
    let onCorrect: (_ heard: String, _ meant: String, _ addToDictionary: Bool) async -> Bool
    let onDoneCorrecting: () -> Void
    let onPutBack: (TranscriptTurn.Respelling) -> Void
    let onMove: (_ turn: TranscriptTurn, _ speaker: String?) -> Void

    var body: some View {
        switch row {
        case .turn(let turn, let showsName, let showsTime):
            TranscriptTurnRow(turn: turn, showsName: showsName, showsTime: showsTime,
                              speakerColor: you.contains(turn.speaker) ? GoblinBrand.mossText : colors(turn.speaker) ?? .secondary,
                              unnamed: unnamed.contains(turn.speaker),
                              player: player, correcting: correcting, turns: turns,
                              speakers: speakers[turn.track].map { $0.filter { $0 != turn.speaker } },
                              onName: onName, onStartCorrecting: onStartCorrecting,
                              onCorrect: onCorrect, onDoneCorrecting: onDoneCorrecting, onPutBack: onPutBack, onMove: onMove)
        case .mark(let mark, _):
            TranscriptMarkRow(mark: mark, player: player)
        case .screen(let screen):
            if let screens { TranscriptScreenItem(screen: screen, context: screens, player: player) }
        }
    }
}

private struct TranscriptTurnRow: View {
    let turn: TranscriptTurn
    let showsName: Bool
    let showsTime: Bool
    let speakerColor: Color
    let unnamed: Bool
    let player: MeetingPlayer
    let correcting: Bool
    let turns: [TranscriptTurn]
    /// The other voices heard on this line's side, for Change Speaker; nil while the meeting is still processing.
    let speakers: [String]?
    let onName: (String) -> Void
    let onStartCorrecting: (UUID) -> Void
    let onCorrect: (_ heard: String, _ meant: String, _ addToDictionary: Bool) async -> Bool
    let onDoneCorrecting: () -> Void
    let onPutBack: (TranscriptTurn.Respelling) -> Void
    let onMove: (_ turn: TranscriptTurn, _ speaker: String?) -> Void

    private var respelled: [TranscriptTurn.Respelling] { turn.respelled ?? [] }
    private var words: Text {
        respelled.isEmpty ? Text(turn.text) : Text(MeetingTranscriptPanel.marked(turn.text, respelled: respelled))
    }

    var body: some View {
        let respelled = self.respelled
        VStack(alignment: .leading, spacing: 2) {
            if showsName {
                Group {
                    if unnamed {
                        Button { onName(turn.speaker) } label: { speakerName }
                            .buttonStyle(.plain)
                            .help("Who's This?")
                            .accessibilityLabel("\(turn.speaker), no name yet. Who's This?")
                    } else {
                        speakerName
                    }
                }
                .padding(.leading, 46)
            }
            // The line itself is a button: a click, Space or VoiceOver plays exactly this line.
            Button { if player.hasAudio { player.play(turn.start...turn.end, track: turn.track) } } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(showsTime ? MeetingTimeline.clock(turn.start) : "").font(.meta).foregroundStyle(.secondary).monospacedDigit()
                        .frame(width: 38, alignment: .leading)
                    words.font(.row).lineSpacing(2).foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(turn.speaker) at \(MeetingTimeline.clock(turn.start)): \(turn.text)")
            .accessibilityHint(player.hasAudio ? "Plays this line" : "")
            .accessibilityAction(named: "Correct Spelling") { onStartCorrecting(turn.id) }
        }
        .padding(.horizontal, 6).padding(.vertical, showsName ? 6 : 3)
        .background { TranscriptLineHighlight(start: turn.start, end: turn.end, player: player) }
        .help(respelled.isEmpty ? "" : respelled.map { "I respelled “\($0.heard)” as \($0.meant)." }.joined(separator: " "))
        .contextMenu {
            if player.hasAudio { Button("Play From Here") { player.play(turn.start...(turn.start + 3_600), track: turn.track) } }
            if unnamed { Button("Who's This?…") { onName(turn.speaker) } }
            Button("Correct Spelling…") { onStartCorrecting(turn.id) }
            if let speakers {
                // The speaker model sometimes hears two people as one voice: a line can go to whoever really said it.
                Menu("Change Speaker") {
                    ForEach(speakers, id: \.self) { name in Button(name) { onMove(turn, name) } }
                    if !speakers.isEmpty { Divider() }
                    Button("New Speaker") { onMove(turn, nil) }
                }
            }
            if !respelled.isEmpty {
                Section("Respelled") {
                    ForEach(respelled, id: \.self) { fix in Button("Put Back “\(fix.heard)”") { onPutBack(fix) } }
                }
            }
            Divider()
            Button("Copy Line") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("\(turn.speaker): \(turn.text)", forType: .string)
            }
        }
        .popover(isPresented: Binding(get: { correcting }, set: { if !$0 { onDoneCorrecting() } }), arrowEdge: .leading) {
            CorrectSpellingView(turn: turn, turns: turns, onCorrect: onCorrect, onDone: onDoneCorrecting)
        }
    }

    private var speakerName: some View {
        Text(turn.speaker).font(.meta.weight(.semibold)).foregroundStyle(speakerColor)
            .underline(unnamed, pattern: .dash)
    }
}

/// The moss selection tint behind the line currently playing; isolated so playback ticks only repaint this leaf shape.
private struct TranscriptLineHighlight: View {
    let start: Double
    let end: Double
    let player: MeetingPlayer

    var body: some View {
        let playing = player.playing && player.time >= start - 0.1 && player.time <= end + 0.1
        RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
            .fill(playing ? AnyShapeStyle(GoblinBrand.selection) : AnyShapeStyle(.clear))
    }
}

private struct TranscriptMarkRow: View {
    let mark: MeetingMark
    let player: MeetingPlayer

    var body: some View {
        Button { player.seek(mark.t) } label: {
            HStack(spacing: 8) {
                Text(MeetingTimeline.clock(mark.t)).font(.meta).monospacedDigit().frame(width: 38, alignment: .leading)
                Label(mark.label ?? "Marked", systemImage: "flag.fill").font(.status.weight(.medium))
                Spacer(minLength: 0)
            }
            .foregroundStyle(GoblinBrand.candleText)
            .padding(.horizontal, 6).padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Mark at \(MeetingTimeline.clock(mark.t)): \(mark.label ?? "no label")")
        .accessibilityHint("Moves the playhead here")
    }
}

private struct TranscriptScreenItem: View {
    let screen: MeetingScreen
    let context: MeetingScreensContext
    let player: MeetingPlayer

    var body: some View {
        let current = player.playing && context.showing(at: player.time)?.id == screen.id
        TranscriptScreenRow(screen: screen, context: context, current: current)
    }
}

/// Fixing a misheard word by hand: what was heard, how it should be spelled, how many lines change, and whether the
/// Dictionary should learn it so dictation and later meetings get it right.
struct CorrectSpellingView: View {
    let turn: TranscriptTurn
    let turns: [TranscriptTurn]
    let onCorrect: (_ heard: String, _ meant: String, _ addToDictionary: Bool) async -> Bool
    let onDone: () -> Void

    @State private var heard = ""
    @State private var meant = ""
    @State private var addToDictionary = true
    @State private var saving = false
    @FocusState private var focused: Field?

    private enum Field { case heard, meant }

    private var cleanHeard: String? { MeetingCorrections.normalized(heard) }
    private var cleanMeant: String? { MeetingCorrections.normalized(meant) }
    private var heardLines: Int {
        guard let cleanHeard else { return 0 }
        let regex = MeetingNotesFixer.pattern(for: cleanHeard)
        return turns.filter { regex.firstMatch(in: $0.text, range: NSRange($0.text.startIndex..., in: $0.text)) != nil }.count
    }

    /// Lines a correction really changes, by the same rules the transcript text is respelled with: a line that
    /// already has the right spelling doesn't count.
    static func changedLines(heard: String, meant: String, in turns: [TranscriptTurn]) -> Int {
        MeetingNotesFixer.changedCount(turns.map(\.text), with: [MeetingNotes.SpellingFix(heard: heard, meant: meant, count: 0, kind: .applied)])
    }
    /// Lines the typed correction changes, counted once per redraw for the line, the button and its title.
    private var lines: Int {
        guard let cleanHeard, let cleanMeant else { return 0 }
        return Self.changedLines(heard: cleanHeard, meant: cleanMeant, in: turns)
    }
    private func canSave(_ lines: Int) -> Bool { cleanHeard != nil && cleanMeant != nil && cleanHeard != cleanMeant && lines > 0 && !saving }

    var body: some View {
        let lines = self.lines
        let heardLines = self.heardLines
        return VStack(alignment: .leading, spacing: 10) {
            Text("Correct Spelling").font(.cardTitle)
            Text("“\(turn.text)”").font(.status).foregroundStyle(.secondary).lineLimit(3)
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    Text("Heard as").font(.status)
                    TextField("Word or phrase", text: $heard).textFieldStyle(.roundedBorder).focused($focused, equals: .heard)
                        .onSubmit { focused = .meant }
                }
                GridRow {
                    Text("Should be").font(.status)
                    TextField("Right spelling", text: $meant).textFieldStyle(.roundedBorder).focused($focused, equals: .meant)
                        .onSubmit { save(lines) }
                }
            }
            Text(cleanHeard == nil ? "Type the word as it appears in the line."
                 : heardLines == 0 ? "“\(cleanHeard ?? "")” isn't in this meeting's transcript."
                 : cleanMeant == nil ? "Now type how it should be spelled."
                 : lines == 0 ? "Every line already spells it that way."
                 : lines == 1 ? "Changes 1 line." : "Changes \(lines) lines, everywhere it was heard.")
                .font(.meta).foregroundStyle(.secondary)
            Toggle("Add to the Dictionary, so dictation and later meetings spell it right", isOn: $addToDictionary)
                .toggleStyle(.checkbox).tint(GoblinBrand.moss).font(.status)
            HStack {
                Spacer()
                Button("Cancel", action: onDone).keyboardShortcut(.cancelAction)
                Button(lines > 1 ? "Fix All \(lines)" : "Fix") { save(lines) }.prominent().keyboardShortcut(.defaultAction).disabled(!canSave(lines))
            }
        }
        .padding(16)
        .frame(width: 340)
        .onAppear { focused = .heard }
    }

    private func save(_ lines: Int) {
        guard canSave(lines), let cleanHeard, let cleanMeant else { return }
        saving = true
        Task {
            if await onCorrect(cleanHeard, cleanMeant, addToDictionary) { onDone() }
            saving = false
        }
    }
}
