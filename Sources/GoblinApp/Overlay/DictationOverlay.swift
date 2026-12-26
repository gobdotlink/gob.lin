import GoblinCore
import SwiftUI

/// A speech bubble in the corner with the goblin beside it. Always dark glass, so it reads over any app.
struct DictationOverlay: View {
    /// Transparent margin around the content that holds the shadow and the hands.
    static let margin: CGFloat = 22
    static let bubbleWidth: CGFloat = 404
    static let contentSize = CGSize(width: bubbleWidth + 12 + 128, height: 184)
    static var panelSize: CGSize { CGSize(width: contentSize.width + 2 * margin, height: contentSize.height + 2 * margin) }

    @ObservedObject var model: OverlayModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .bottom, spacing: 12) {
            if model.mirrored { OverlayGoblin(model: model) }
            OverlayBubble(model: model, reduceMotion: reduceMotion)
            if !model.mirrored { OverlayGoblin(model: model) }
        }
        .frame(width: Self.contentSize.width, height: Self.contentSize.height,
               alignment: Alignment(horizontal: model.mirrored ? .leading : .trailing, vertical: model.edge == .bottom ? .bottom : .top))
        .opacity(model.presented ? 1 : 0)
        .offset(y: model.presented || reduceMotion ? 0 : (model.edge == .bottom ? 8 : -8))
        .padding(Self.margin)
        .frame(width: Self.panelSize.width, height: Self.panelSize.height)
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - Goblin

/// The face and one hand carry the state. Frames swap; they never tween.
private struct OverlayGoblin: View {
    @ObservedObject var model: OverlayModel

    var body: some View {
        let mirrored = model.mirrored
        PixelSprite(sprite: face, scale: 2, mirrored: mirrored)
            .overlay(alignment: mirrored ? .bottomTrailing : .bottomLeading) {
                if hand == .quill { PixelSprite(sprite: .quill, scale: 2, mirrored: mirrored).offset(x: mirrored ? 4 : -4, y: 6) }
            }
            .overlay(alignment: mirrored ? .bottomLeading : .bottomTrailing) {
                if hand == .palm { PixelSprite(sprite: .palm, scale: 2, mirrored: !mirrored).offset(x: mirrored ? -18 : 18, y: -6) }
            }
            .overlay(alignment: mirrored ? .topLeading : .topTrailing) {
                // Asleep: a quiet room for ten minutes.
                if case .meetingQuiet = model.visiblePhase { PixelSprite(sprite: .zz, scale: 2).offset(x: mirrored ? -6 : 6, y: -4) }
            }
            .overlay(alignment: .topLeading) {
                if case .treasure = model.visiblePhase {
                    PixelSprite(sprite: .spark, scale: 2).offset(x: -6, y: 4)
                    PixelSprite(sprite: .spark, scale: 2).offset(x: 122, y: 30)
                }
            }
            .transaction { $0.animation = nil }
    }

    private var face: Sprite {
        switch model.visiblePhase {
        case .hidden, .arming: .shut
        case .listening: model.mouthOpen ? .yap : .shut
        case .transcribing: .look
        case .polishing: .squint
        case .inserted, .commandSaved, .commandUnsaved: .closed
        case .treasure: .cackle
        case .readyToPaste, .newMicrophone, .profileQuestion: .side
        case .termSuggestion: .look
        case .termAdded: .closed
        case .meetingOffer, .meetingInterrupted: .side
        case .meetingRecording, .meetingReady, .meetingQuiet: .closed
        case .error(let notice): NoticeCopy(notice).face
        }
    }

    private var hand: Sprite? {
        switch model.visiblePhase {
        case .transcribing: .quill
        case .error(let notice): NoticeCopy(notice).hand
        default: nil
        }
    }
}

// MARK: - Bubble

private struct OverlayBubble: View {
    @ObservedObject var model: OverlayModel
    @Environment(\.colorSchemeContrast) private var contrast
    let reduceMotion: Bool
    @State private var textHeight: CGFloat = 21
    private let shape = RoundedRectangle(cornerRadius: Radius.bubble, style: .continuous)

    private var compact: Bool {
        switch model.visiblePhase {
        case .arming: true
        case .inserted(let result): result.notice == nil
        case .commandSaved, .commandUnsaved, .termAdded, .meetingRecording, .meetingReady: true
        default: false
        }
    }

    var body: some View {
        content
            .padding(compact ? EdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 12) : EdgeInsets(top: 11, leading: 16, bottom: 13, trailing: 12))
            .frame(width: compact ? nil : DictationOverlay.bubbleWidth, height: compact ? 42 : nil, alignment: .leading)
            .fixedSize(horizontal: compact, vertical: true)
            // Keep the header fixed and the tail beside the mouth even for a single line of text.
            .frame(minHeight: model.edge == .top && model.visiblePhase == .listening ? 128 : nil, alignment: .top)
            .background {
                shape.fill(.ultraThinMaterial)
                    .overlay(shape.fill(GoblinBrand.bubble))
                    .overlay(shape.strokeBorder(borderColor, lineWidth: 0.5))
                    .shadow(color: glow, radius: 16)
                    .shadow(color: .black.opacity(0.3), radius: 14, y: 8)
            }
            .overlay(alignment: model.mirrored ? .bottomLeading : .bottomTrailing) {
                BubbleTail().fill(GoblinBrand.bubble)
                    .frame(width: 10, height: 16)
                    .scaleEffect(x: model.mirrored ? -1 : 1)
                    .offset(x: model.mirrored ? -9 : 9, y: compact ? -13 : -24)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(.white.opacity(0.94))
            .contentShape(shape)
            .onHover { model.hoverChanged($0) }
            .accessibilityElement(children: .contain)
    }

    private var borderColor: Color {
        if case .treasure = model.visiblePhase { return GoblinBrand.candle.opacity(0.5) }
        return .white.opacity(0.1)
    }

    private var glow: Color {
        if case .treasure = model.visiblePhase { return GoblinBrand.candle.opacity(0.2) }
        return .clear
    }

    @ViewBuilder private var content: some View {
        switch model.visiblePhase {
        case .hidden, .arming:
            HStack(spacing: 10) {
                Meter(levels: model.levels, idle: true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Warming up the mic…").font(.row)
                    if model.commandMode { commandSelection }
                }
                if model.commandMode || model.talkKey.keyCode != 53 { DarkKey("esc").padding(.leading, 2) }
                else { cancelButton }
            }
        case .listening:
            VStack(alignment: .leading, spacing: 5) {
                // Grow away from the anchored edge so the × stays under the pointer.
                if model.edge == .bottom { discardHint }
                HStack(spacing: 10) {
                    Meter(levels: model.levels, idle: false)
                    HStack(spacing: 6) {
                        Text(model.commandMode ? "Command Mode" : model.handsFree ? "Hands-free" : "Listening").fontWeight(.semibold).foregroundStyle(.white.opacity(0.58))
                        ElapsedTime(start: model.listeningStarted).foregroundStyle(model.commandMode ? commandDetail : .white.opacity(0.38))
                    }
                    .font(.status)
                    Spacer(minLength: 8)
                    if model.commandMode && !model.handsFree {
                        Text("Let go to apply").font(.status).foregroundStyle(commandDetail)
                    } else if model.handsFree {
                        HStack(spacing: 6) {
                            Text("tap")
                            HStack(spacing: 3) { ForEach(Array(talkKeys.enumerated()), id: \.offset) { DarkKey($0.element) } }
                            Text("to finish")
                        }
                        .font(.status).foregroundStyle(.white.opacity(0.5)).fixedSize()
                        .accessibilityElement(children: .ignore).accessibilityLabel("Tap \(model.listeningKey.title) to finish")
                    }
                    cancelButton
                }
                .frame(height: 24)
                if model.edge == .top { discardHint }
                if let notice = model.microphoneNotice {
                    HStack(spacing: 6) {
                        Image(systemName: "mic.slash.fill").foregroundStyle(Color(red: 1, green: 0.48, blue: 0.43))
                        Text(notice).fontWeight(.semibold).lineLimit(model.commandMode ? 2 : nil)
                    }
                    .font(.status).foregroundStyle(.white.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
                } else if let line = model.microphoneLine {
                    Label(line, systemImage: "mic.fill").labelStyle(OverlayLineLabelStyle())
                        .font(.status).foregroundStyle(.white.opacity(0.5))
                        .lineLimit(model.commandMode ? 2 : nil)
                        .fixedSize(horizontal: false, vertical: true)
                }
                words(caret: true)
                if model.commandMode {
                    Subline {
                        commandSelection
                        Spacer(minLength: 4)
                        if let hint = model.commandDestination {
                            Text(hint.label).lineLimit(1).foregroundStyle(commandDetail)
                                .accessibilityLabel("Expected destination, \(hint.label)")
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        case .transcribing:
            VStack(alignment: .leading, spacing: 0) {
                words(caret: false).padding(.top, 2)
                Subline {
                    WorkingDots(reduceMotion: reduceMotion)
                    Text(model.commandMode ? "Transcribing command" : "Transcribing").fontWeight(.semibold).foregroundStyle(.white.opacity(0.82))
                    Spacer(minLength: 8)
                    Text(audioDetail)
                    if model.commandMode { cancelButton }
                }
            }
        case .polishing:
            VStack(alignment: .leading, spacing: 0) {
                Shimmer(text: model.committedText + model.tentativeText, reduceMotion: reduceMotion).padding(.top, 2)
                Subline {
                    Image(systemName: "sparkles").foregroundStyle(GoblinBrand.neon)
                    Text(model.commandSent ? "Checking edit" : model.commandMode ? "Applying command" : "Cleaning up").fontWeight(.semibold).foregroundStyle(.white.opacity(0.82))
                    if !model.commandSent { Text(model.cleanupLabel) }
                    Spacer(minLength: 8)
                    if model.commandMode && !model.commandSent { cancelButton }
                }
            }
        case .inserted(let result):
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 9) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 15)).foregroundStyle(GoblinBrand.neon)
                    Group {
                        if model.commandMode { Text(model.commandSent ? "Command applied" : "Text unchanged") }
                        else if let application = result.application { Text("Text landed in \(Text(application).fontWeight(.semibold))") }
                        else { Text("Text delivered") }
                    }
                    .font(.row)
                    Text((result.profile.map { $0 + " · " } ?? "") + "\(result.words.formatted()) \(result.words == 1 ? "word" : "words") · \(result.seconds.formatted(.number.precision(.fractionLength(2)))) s")
                        .font(.status).foregroundStyle(.white.opacity(0.5)).monospacedDigit()
                }
                if let notice = result.notice {
                    Subline { Text(NoticeCopy(notice).sentence).fixedSize(horizontal: false, vertical: true) }
                }
            }
        case .commandSaved(let id):
            HStack(spacing: 9) {
                Image(systemName: "clock").foregroundStyle(GoblinBrand.neon)
                Text("Saved to History → Commands").font(.row.weight(.semibold))
                Button("Open") { model.perform(.openCommand(id)) }
                    .buttonStyle(OverlayPillStyle()).accessibilityLabel("Open command result")
            }
        case .commandUnsaved(let id):
            HStack(spacing: 9) {
                Image(systemName: "doc.on.doc").foregroundStyle(GoblinBrand.neon)
                Text("Unsaved result · Also in the menu bar").font(.row.weight(.semibold))
                Button("Copy") { model.perform(.copyCommand(id)) }
                    .buttonStyle(OverlayPillStyle()).accessibilityLabel("Copy command result")
            }
        case .readyToPaste(let application, let shortcut):
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 9) {
                    Image(systemName: "doc.on.clipboard").foregroundStyle(GoblinBrand.neon)
                    Text(application.map { "Ready to paste into \($0)" } ?? "Ready to paste")
                        .font(.row.weight(.semibold))
                }
                Subline {
                    let label = shortcut ? model.pasteLabel : nil
                    Text(label.map { "Focus a text field, then press \($0). Your words are in History." } ?? "Your words are in History.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        case .treasure(let treasure):
            HStack(spacing: 12) {
                TreasureSprite(treasure: treasure, scale: 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(treasure.secret == nil ? "\(treasure.name)." : "A secret: \(treasure.name).").font(.row.weight(.semibold))
                    Text(treasure.line).font(.status).foregroundStyle(.white.opacity(0.55))
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    Text("It's in the Hoard.").font(.status).foregroundStyle(GoblinBrand.candle)
                }
            }
        case .newMicrophone(let name, let uid):
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "mic.badge.plus").font(.system(size: 15)).foregroundStyle(GoblinBrand.neon).padding(.top, 1)
                    Text("\(Text(name).fontWeight(.semibold)) just connected. Should I use it for dictation?")
                        .font(.row).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                }
                Subline {
                    Text("Audio › new microphone").lineLimit(1)
                    Spacer(minLength: 8)
                    Button("Not Now") { model.perform(.dismiss) }.buttonStyle(OverlayPillStyle()).accessibilityLabel("Not Now")
                    Button("Use It") { model.perform(.useMicrophone(uid: uid)) }.buttonStyle(OverlayPillStyle(prominent: true)).accessibilityLabel("Use It")
                }
            }
        case .termSuggestion(let suggestion):
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "character.book.closed.fill").font(.system(size: 15)).foregroundStyle(GoblinBrand.neon).padding(.top, 1)
                    Text("Add \(Text("“\(suggestion.spelling)”").fontWeight(.semibold)) to the dictionary?")
                        .font(.row).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                }
                Subline {
                    Text(suggestionDetail(suggestion)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button("Not Now") { model.perform(.dismissTerm(suggestion)) }.buttonStyle(OverlayPillStyle()).accessibilityLabel("Not Now")
                    Button("Add") { model.perform(.addTerm(suggestion)) }.buttonStyle(OverlayPillStyle(prominent: true)).accessibilityLabel("Add")
                }
            }
        case .profileQuestion(let question):
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "square.stack.3d.up.fill").font(.system(size: 15)).foregroundStyle(GoblinBrand.neon).padding(.top, 1)
                    Group {
                        if let guess = question.guess {
                            Text("I used \(Text(guess.name).fontWeight(.semibold)) for \(Text(question.application).fontWeight(.semibold)). Keep it there?")
                        } else {
                            Text("Which profile should I use for \(Text(question.application).fontWeight(.semibold))?")
                        }
                    }
                    .font(.row).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                }
                Subline {
                    Text(question.guess == nil ? "Cleanup › new app" : "Cleanup › my guess").lineLimit(1)
                    Spacer(minLength: 8)
                    Button("Not Now") { model.perform(.placeApp(question, profile: nil)) }.buttonStyle(OverlayPillStyle()).accessibilityLabel("Not Now")
                    Menu {
                        ForEach(question.choices.filter { $0 != question.guess }, id: \.self) { choice in
                            Button(choice.name) { model.perform(.placeApp(question, profile: choice.id)) }
                        }
                    } label: { Text(question.guess == nil ? "Choose" : "Change") }
                        .menuStyle(.button).buttonStyle(OverlayPillStyle(prominent: question.guess == nil)).menuIndicator(.hidden).fixedSize()
                    if let guess = question.guess {
                        Button("Keep") { model.perform(.placeApp(question, profile: guess.id)) }
                            .buttonStyle(OverlayPillStyle(prominent: true)).accessibilityLabel("Keep")
                    }
                }
            }
        case .termAdded(let suggestion):
            HStack(spacing: 9) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 15)).foregroundStyle(GoblinBrand.neon)
                Text("Added \(Text(suggestion.spelling).fontWeight(.semibold))").font(.row)
                if let place = placeName(suggestion) {
                    Text("for \(place)").font(.status).foregroundStyle(.white.opacity(0.5))
                }
            }
        case .meetingOffer(let offer):
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: offer.systemAudioOff ? "exclamationmark.triangle.fill" : "headphones")
                        .font(.system(size: 15))
                        .foregroundStyle(offer.systemAudioOff ? Color(red: 1, green: 0.84, blue: 0.04) : GoblinBrand.neon).padding(.top, 1)
                    Text(offer.systemAudioOff ? "\(offer.app) is using your mic, but I can't hear the other side yet."
                                              : "\(offer.app) is using your mic. Should I record this call?")
                        .font(.row).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                }
                Subline {
                    Text(offer.systemAudioOff ? "Meetings › no call audio" : "Meetings › \(offer.title ?? offer.app)")
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button("Not Now") { model.perform(.dismissMeetingOffer) }.buttonStyle(OverlayPillStyle()).accessibilityLabel("Not Now")
                    if offer.systemAudioOff {
                        Button("Open Settings") { model.perform(.systemAudioSettings) }.buttonStyle(OverlayPillStyle(prominent: true)).accessibilityLabel("Open Settings")
                    } else {
                        Button("Record") { model.perform(.recordMeeting(bundleID: offer.bundleID)) }.buttonStyle(OverlayPillStyle(prominent: true)).accessibilityLabel("Record")
                    }
                }
            }
        case .meetingRecording(let title):
            HStack(spacing: 9) {
                Image(systemName: "headphones").font(.system(size: 15)).foregroundStyle(GoblinBrand.neon)
                Text("Recording \(Text(title).fontWeight(.semibold))").font(.row).lineLimit(1)
                Text(MeetingCopy.consent).font(.status).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
            }
        case .meetingReady(let ready):
            HStack(spacing: 9) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 15)).foregroundStyle(GoblinBrand.neon)
                Text("\(Text(ready.title).fontWeight(.semibold)) is ready").font(.row).lineLimit(1)
                Text(ready.detail).font(.status).foregroundStyle(.white.opacity(0.5)).monospacedDigit().lineLimit(1)
                Button("Open") { model.perform(ready.recordingID.map(OverlayAction.openRecording) ?? .openMeeting(id: ready.meetingID)) }
                    .buttonStyle(OverlayPillStyle()).accessibilityLabel("Open").padding(.leading, 2)
            }
        case .meetingInterrupted(let notice):
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 15))
                        .foregroundStyle(Color(red: 1, green: 0.84, blue: 0.04)).padding(.top, 1)
                    Text(notice.sentence).font(.row).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                }
                Subline {
                    Text("Meetings › \(notice.detail)").lineLimit(1)
                    Spacer(minLength: 8)
                    Button("Dismiss") { model.perform(.dismissInterruption) }.buttonStyle(OverlayPillStyle()).accessibilityLabel("Dismiss")
                    if notice.canRecordRest {
                        Button("Record the Rest") { model.perform(.recordRest) }.buttonStyle(OverlayPillStyle(prominent: true)).accessibilityLabel("Record the Rest")
                    }
                }
            }
        case .meetingQuiet(let minutes):
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "waveform.slash").font(.system(size: 15)).foregroundStyle(GoblinBrand.neon).padding(.top, 1)
                    Text("It's been quiet for \(minutes) minutes. Stop recording?")
                        .font(.row).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                }
                Subline {
                    Text("Meetings › Conversation").lineLimit(1)
                    Spacer(minLength: 8)
                    Button("Keep Going") { model.perform(.keepGoing) }.buttonStyle(OverlayPillStyle()).accessibilityLabel("Keep Going")
                    Button("Stop") { model.perform(.stopMeeting) }.buttonStyle(OverlayPillStyle(prominent: true)).accessibilityLabel("Stop")
                }
            }
        case .error(let notice):
            let copy = NoticeCopy(notice)
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: copy.symbol).font(.system(size: 15)).foregroundStyle(copy.tint).padding(.top, 1)
                    Text(copy.sentence).font(.row).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                }
                if copy.detail != nil || copy.action != nil {
                    Subline {
                        if let detail = copy.detail { Text(detail).lineLimit(1) }
                        Spacer(minLength: 8)
                        if let action = copy.action {
                            Button(action.title) { model.perform(action.action) }.buttonStyle(OverlayPillStyle()).accessibilityLabel(action.title)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var discardHint: some View {
        if model.discardDeadline != nil {
            Text(model.discardPrompt).font(.status.weight(.semibold)).foregroundStyle(.white)
        }
    }

    private var cancelButton: some View {
        let label = model.commandMode ? "Cancel command" : model.discardDeadline == nil ? "Cancel dictation" : "Discard dictation"
        return Button(action: model.cancel) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
            .buttonStyle(OverlayIconButtonStyle())
            .accessibilityLabel(label)
            .help(model.commandMode || model.talkKey.keyCode != 53 ? "\(label) (Esc)" : label)
    }

    /// One cap per key, as the popover draws the talk key: fn, Right Option, or ⌥ then Space.
    private var talkKeys: [String] {
        let shortcut = model.listeningKey
        if shortcut == .fn { return ["fn"] }
        return shortcut.keyCode == nil && shortcut.keys.count == 1 ? [shortcut.keyLabel] : shortcut.keys.map(\.symbol)
    }

    /// "You fixed “anasia” · gob.lin", or "You fixed it 5 times · everywhere": why, then where the word would apply.
    private func suggestionDetail(_ suggestion: TermSuggestion) -> String {
        let why: String
        if suggestion.timesFixed > 1 { why = "You fixed it \(suggestion.timesFixed) times" }
        else if case .correction(let heard) = suggestion.reason { why = "You fixed “\(heard)”" } else { why = "From your fix" }
        return [why, placeName(suggestion) ?? "everywhere"].joined(separator: " · ")
    }

    /// The project's last path part, or the app's name; nil when the word applies everywhere.
    private func placeName(_ suggestion: TermSuggestion) -> String? {
        if let project = suggestion.projects.first { return project.split(separator: "/").last.map(String.init) ?? project }
        return suggestion.apps.first.map(model.applicationName)
    }

    private var audioDetail: String {
        let seconds = Int((model.audioSeconds ?? 0).rounded())
        return "\(model.modelName) · \(seconds / 60):\(String(format: "%02d", seconds % 60)) of audio"
    }

    private var commandDetail: Color { .white.opacity(contrast == .increased ? 0.8 : 0.56) }

    private var commandSelection: some View {
        let count = model.commandSelectionWords.map { " · \($0.formatted()) \($0 == 1 ? "word" : "words")" } ?? ""
        return Text("\(Text("Selection captured").fontWeight(.semibold))\(count)")
            .font(.status).monospacedDigit().foregroundStyle(commandDetail).fixedSize()
    }

    /// Up to four lines; older ones scroll under a top fade.
    private func words(caret: Bool) -> some View {
        let empty = model.committedText.isEmpty && model.tentativeText.isEmpty
        let prompt = model.commandMode ? "What should I change?" : "Go ahead, I'm listening."
        let tentative = model.commandMode ? commandDetail : Color.white.opacity(0.42)
        let text: Text = empty
            ? Text(model.previewUnavailable ? "Recording · live preview unavailable" : prompt).foregroundStyle(model.commandMode ? commandDetail : .white.opacity(0.35))
            : Text("\(Text(model.committedText).foregroundStyle(.white.opacity(0.94)))\(Text(model.tentativeText).foregroundStyle(tentative))\(Text(caret ? "▎" : "").foregroundStyle(GoblinBrand.neon))")
        // A microphone warning and the destination must both fit inside the anchored panel.
        let hasMicrophoneLine = model.microphoneNotice != nil || model.microphoneLine != nil
        let limit: CGFloat = caret && model.commandMode && hasMicrophoneLine ? 42 : 84
        let overflow = textHeight > limit
        return ScrollView(.vertical) {
            text.font(.overlayWords).lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { textHeight = $0 }
        }
        .scrollIndicators(.never)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .frame(height: min(max(textHeight, 21), limit))
        .mask(LinearGradient(stops: [.init(color: overflow ? .clear : .black, location: 0), .init(color: .black, location: overflow ? 0.17 : 0)],
                             startPoint: .top, endPoint: .bottom))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: min(textHeight, limit))
        .accessibilityLabel(empty ? (model.commandMode ? prompt : "Listening") : model.committedText + model.tentativeText)
    }
}

/// What the goblin says when something goes wrong: one first-person sentence, a face, and maybe a hand.
private struct NoticeCopy {
    var symbol = "exclamationmark.triangle.fill"
    var tint = Color(red: 1, green: 0.84, blue: 0.04)
    var sentence: String
    var detail: String?
    var face = Sprite.side
    var hand: Sprite?
    var action: (title: String, action: OverlayAction)?

    init(_ notice: OverlayNotice) {
        sentence = notice.message
        guard let failure = notice.failure else { return }
        switch failure {
        case .rewriteTimeout:
            sentence = "Cleanup took too long, so I typed your words as you said them."
            detail = "Cleanup › no answer within 4 s"; face = .sheepish
        case .rewriteTransport:
            sentence = "I couldn't reach the cleanup service, so I typed your words as you said them."
            detail = "Cleanup › provider unreachable"; face = .sheepish
        case .rewriteHTTPStatus(let status):
            sentence = "Cleanup failed, so I typed your words as you said them."
            detail = "Cleanup › the provider answered \((100...599).contains(status) ? "HTTP \(status)" : "with an error")"; face = .sheepish
        case .rewriteInvalidResponse:
            sentence = "Cleanup came back empty, so I typed your words as you said them."
            detail = "Cleanup › no usable text"; face = .sheepish
        case .rewriteConfiguration:
            sentence = "Cleanup isn't set up yet, so I typed your words as you said them."
            face = .sheepish; action = ("Cleanup Settings…", .cleanupSettings)
        case .microphoneUnavailable:
            symbol = "mic.slash.fill"; tint = Color(red: 1, green: 0.48, blue: 0.43)
            sentence = "I can't hear anything. No microphone is connected."
            detail = "Audio › no input device"; face = .squint; hand = .palm
            action = ("Choose Microphone…", .audioSettings)
        case .microphoneCaptureFailed:
            symbol = "mic.slash.fill"; tint = Color(red: 1, green: 0.48, blue: 0.43)
            sentence = "The microphone stopped working, so I couldn't finish."
            detail = "Audio › recording failed"; face = .squint; hand = .palm
            action = ("Audio Settings…", .audioSettings)
        case .microphoneMuted:
            symbol = "mic.slash.fill"; tint = Color(red: 1, green: 0.48, blue: 0.43)
            sentence = "I only heard silence. Your microphone may be muted."
            detail = "Audio › no sound arrived"; face = .squint; hand = .palm
            action = ("Audio Settings…", .audioSettings)
        case .microphonePermissionMissing:
            symbol = "mic.slash.fill"; tint = Color(red: 1, green: 0.48, blue: 0.43)
            sentence = "I'm not allowed to listen yet."
            detail = "Permissions › Microphone"; face = .squint; hand = .palm; action = ("Open Setup…", .setup)
        case .secureInputEnabled:
            symbol = "lock.fill"; tint = Color(red: 1, green: 0.7, blue: 0.25)
            sentence = "That's a password field, so I didn't type there."
            detail = "Insert › Secure Input is on"; hand = .palm
        case .requiredPermissionsMissing, .insertionPermissionMissing:
            symbol = "lock.fill"; tint = Color(red: 1, green: 0.7, blue: 0.25)
            sentence = "I can't type for you until Accessibility is allowed."
            detail = "Permissions › Accessibility"; hand = .palm; action = ("Open Setup…", .setup)
        case .insertionTargetChanged:
            if notice.pasteRecovery == .openPicker {
                sentence = "Focus an editable field, then hold the Paste Last shortcut to open History."
                detail = "Choose a dictation or command result"
            } else {
                sentence = "Check the original field. If the text is missing, click in an editable field and choose the text again from History."
                detail = notice.pasteRecovery == .pasteSelection
                    ? "Hold the Paste Last shortcut to reopen History"
                    : "Paste Last uses the latest dictation"
            }
        case .insertionClipboardBusy:
            sentence = "The clipboard changed, so I didn't type it. It's in History."
            detail = "Insert › clipboard busy"
        case .insertionNotAcknowledged:
            sentence = "That app didn't confirm the text arrived. Check it before trying again."
            detail = "Insert › not confirmed"
        case .insertionFailed:
            sentence = "I couldn't type it in. It's in History."
            detail = "Insert › nothing accepted the text"
        case .noTranscriptAvailable:
            sentence = "I didn't catch any words."; face = .squint
        case .transcriptionFailed:
            sentence = "I couldn't make out the words. The recording is in History."
            detail = "Speech › recognition failed"; face = .squint
        case .modelUnavailable, .modelLoadFailed:
            sentence = "My speech model isn't ready yet."
            detail = "Model › check Advanced"; face = .squint
        case .hotkeyUnavailable:
            sentence = "The talk key isn't working right now."
            detail = "Talk key › check General settings"
        case .pasteShortcutUnavailable:
            sentence = "The Paste Last Dictation shortcut isn't available right now."
            detail = "Insert › use Paste Last Dictation in the menu bar"
        default:
            break
        }
    }
}

// MARK: - Pieces

/// The microphone line's symbol and words, 6 pt apart like the silence notice.
private struct OverlayLineLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View { HStack(spacing: 6) { configuration.icon; configuration.title } }
}

private struct Subline<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(.white.opacity(0.1)).frame(height: 0.5)
            HStack(spacing: 8) { content }
                .font(.status).foregroundStyle(.white.opacity(0.5)).monospacedDigit()
                .frame(minHeight: 24).padding(.top, 7)
        }
        .padding(.top, 8)
    }
}

/// Five neon bars from the last five levels, oldest first.
struct Meter: View {
    let levels: [Double]
    let idle: Bool

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<5, id: \.self) { index in
                let level = levels.indices.contains(index) ? levels[index] : 0
                Capsule().fill(idle ? Color.white.opacity(0.25) : GoblinBrand.neon)
                    .frame(width: 3, height: idle ? 4 : 4 + level * 14)
            }
        }
        .frame(width: 23, height: 18)
        .accessibilityLabel("Microphone level")
    }
}

private struct ElapsedTime: View {
    let start: Date?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let seconds = max(0, Int(context.date.timeIntervalSince(start ?? context.date)))
            Text("\(seconds / 60):\(String(format: "%02d", seconds % 60))").monospacedDigit()
        }
    }
}

private struct WorkingDots: View {
    let reduceMotion: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { context in
            let step = reduceMotion ? 0 : Int(context.date.timeIntervalSinceReferenceDate * 4) % 3
            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { index in
                    Circle().fill(.white).opacity(index == step ? 1 : 0.3).frame(width: 5, height: 5)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// A soft highlight sweeps the words every 900 ms. Under Reduce Motion the words stay still.
private struct Shimmer: View {
    let text: String
    let reduceMotion: Bool

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            let phase = reduceMotion ? -1 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9 * 1.6 - 0.3
            // The sweep starts and ends off the text, so clamp every stop: one left unclamped would sit out of order.
            let location = { (offset: Double) in max(0, min(1, phase + offset)) }
            Text(text.isEmpty ? " " : text).font(.overlayWords).lineSpacing(3).lineLimit(4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(LinearGradient(stops: [
                    .init(color: .white.opacity(0.94), location: location(-0.12)),
                    .init(color: Color(red: 0.73, green: 0.96, blue: 0.81), location: location(0)),
                    .init(color: .white.opacity(0.94), location: location(0.12)),
                ], startPoint: .leading, endPoint: .trailing))
        }
        .accessibilityLabel(text)
    }
}

struct DarkKey: View {
    let label: String
    init(_ label: String) { self.label = label }

    var body: some View {
        Text(label).font(.meta.weight(.medium)).foregroundStyle(.white)
            .padding(.horizontal, 5).frame(minWidth: 18, minHeight: 18)
            .background(.white.opacity(0.13), in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
    }
}

private struct BubbleTail: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addCurve(to: CGPoint(x: rect.maxX, y: rect.midY), control1: CGPoint(x: rect.minX + rect.width * 0.3, y: rect.minY + rect.height * 0.31),
                      control2: CGPoint(x: rect.minX + rect.width * 0.6, y: rect.midY - rect.height * 0.04))
        path.addCurve(to: CGPoint(x: rect.minX, y: rect.maxY), control1: CGPoint(x: rect.minX + rect.width * 0.6, y: rect.midY + rect.height * 0.04),
                      control2: CGPoint(x: rect.minX + rect.width * 0.3, y: rect.maxY - rect.height * 0.31))
        path.closeSubpath()
        return path
    }
}

/// A pill button on the dark bubble. The prominent one is the bubble's single primary action, in moss.
struct OverlayPillStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.status.weight(prominent ? .semibold : .medium)).foregroundStyle(.white)
            .padding(.horizontal, 11).frame(height: 24)
            .background(prominent ? AnyShapeStyle(GoblinBrand.moss.opacity(configuration.isPressed ? 0.8 : 1))
                                  : AnyShapeStyle(.white.opacity(configuration.isPressed ? 0.22 : 0.14)), in: Capsule())
            .contentShape(Capsule())
    }
}

/// Pressed state responds on press, not release.
struct OverlayIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { IconButton(configuration: configuration) }

    private struct IconButton: View {
        let configuration: Configuration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(.white.opacity(hovering || configuration.isPressed ? 0.9 : 0.62))
                .frame(width: 24, height: 24)
                .background(.white.opacity(configuration.isPressed ? 0.18 : hovering ? 0.12 : 0.08), in: Circle())
                .contentShape(Circle())
                .onHover { hovering = $0 }
        }
    }
}
