import GoblinCore
import GoblinEngines
import SwiftUI

/// First run and permission repair share the access checks. Only a successful local take reaches the finale.
struct OnboardingView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var permissions: PermissionModel
    @ObservedObject private var hotkeys: HotkeyService
    @ObservedObject private var speech: SpeechModelService
    @StateObject private var practice: DictationPractice
    @State private var step: Step
    @State private var waitingFor: PermissionModel.Permission?
    @State private var celebrate = false
    @State private var showingFailure = false
    private let repair: Bool
    private let previewState: SpeechModelState?

    enum Step: Int, CaseIterable { case permissions, firstTake, hired }

    init(model: AppModel, repair: Bool = false, startAt step: Step = .permissions,
         take: String? = nil, previewState: SpeechModelState? = nil) {
        self.model = model
        self.repair = repair
        self.previewState = previewState
        _step = State(initialValue: step)
        let practice = DictationPractice()
        if let take { practice.finish(take) }
        _practice = StateObject(wrappedValue: practice)
        _permissions = ObservedObject(wrappedValue: model.permissions)
        _hotkeys = ObservedObject(wrappedValue: model.hotkeys)
        _speech = ObservedObject(wrappedValue: model.speechModels)
    }

    private var modelState: SpeechModelState {
        if let previewState { return previewState }
        if speech.state != .ready, speech.state != .cancelling, let progress = speech.selectionProgress {
            return .preparing(progress)
        }
        return speech.state
    }
    private var accessReady: Bool { permissions.snapshot.ready && permissions.tapFailure == nil }
    private var shortcutName: String { hotkeys.shortcut == .fn ? "fn" : hotkeys.shortcut.title }
    private var take: String? {
        if case .result(let text) = practice.state { return text }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if step != .hired && (!repair || step == .firstTake) {
                HStack(spacing: 10) {
                    stepLabel("Set up", .permissions)
                    Rectangle().fill(.quaternary).frame(width: 36, height: 1)
                    stepLabel("Try dictation", .firstTake)
                }.font(.status)
            }
            switch step {
            case .permissions: permissionsStep
            case .firstTake:
                if hotkeys.recording != nil && practice.state != .listening {
                    headline("Dictation is still recording.", hotkeys.shortcut.keyCode == 53
                             ? Text("Finish your dictation or choose Cancel Dictation below before you practice.")
                             : Text("Finish your dictation, press Escape, or choose Cancel Dictation below before you practice."))
                    footer("Your usual dictation settings still apply.") {
                        Button("Cancel Dictation") { model.cancelRecording() }
                        Button("Close") { permissions.closeOnboarding() }
                    }
                } else { firstTakeStep }
            case .hired: hiredStep
            }
        }
        .padding(.top, step == .hired ? 8 : 22).padding(.horizontal, 44).padding(.bottom, 26)
        .frame(width: 660, height: 516, alignment: .topLeading)
        .caseBackground()
        .onChange(of: step, initial: true) { _, step in
            if step == .firstTake { model.practice = practice }
            else { leavePractice() }
        }
        .onChange(of: accessReady) { _, ready in
            if ready { waitingFor = nil }
            else { step = .permissions; practice.state = .idle }
        }
        .onDisappear { leavePractice() }
    }

    private func leavePractice() {
        guard model.practice === practice else { return }
        model.cancelPracticeRecording()
        model.practice = nil
    }

    private func stepLabel(_ title: String, _ value: Step) -> some View {
        HStack(spacing: 7) {
            StatusLight(state: value == .permissions && accessReady ? .ready : value == step ? .waiting : .off)
            Text(title).fontWeight(value == step ? .semibold : .regular).foregroundStyle(value == step ? .primary : .secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(value == step ? .isSelected : [])
    }

    private func headline(_ title: String, _ subtitle: Text) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.hero).tracking(-0.4).accessibilityAddTraits(.isHeader)
            subtitle.font(.row).foregroundStyle(.secondary).frame(maxWidth: 410, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 24)
    }

    private func footer<Buttons: View>(_ note: String, @ViewBuilder buttons: () -> Buttons) -> some View {
        HStack(spacing: 10) {
            Text(note).font(.status).foregroundStyle(.secondary)
            Spacer()
            buttons().closingActions()
        }
        .frame(maxHeight: .infinity, alignment: .bottom)
    }

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            if repair {
                headline(accessReady ? "Permissions are on." : "Check your permissions.",
                         Text("I need the microphone to hear you and Accessibility to type in other apps."))
            } else {
                headline("You talk. I type.", Text("Dictate in any app. Your voice becomes text on this Mac."))
            }
            Plate(padding: 4) {
                VStack(spacing: 0) {
                    permissionRow(.microphone, symbol: "mic", title: "Microphone", detail: "Lets me hear your dictation.")
                    if currentPermission == nil { Hairline().padding(.leading, 110).padding(.trailing, 12) }
                    permissionRow(.accessibility, symbol: "accessibility", title: "Accessibility", detail: "Lets me hear the talk key and type at your cursor.")
                }
            }
            .overlay(alignment: .topTrailing) {
                PeekingGoblin(sprite: .shut, scale: 2)
                    .alignmentGuide(.top) { $0[.bottom] }.padding(.trailing, 20)
            }
            .padding(.top, 64)
            if permissions.tapFailure != nil {
                StatusRow(.waiting, Text("I couldn’t start the talk key. Check again or reopen gob.lin.")) {
                    Button("Check Again") { permissions.checkAgain() }
                }.padding(.top, 12)
            } else if permissions.lastRevoked != nil {
                StatusRow(.waiting, Text("A permission was turned off, so I stopped listening.")).padding(.top, 12)
            }
            if !repair { preparation.padding(.top, 14) }
            footer(repair ? "Your other settings stay the same."
                   : accessReady ? "Next, try your talk key with a practice sentence." : "macOS asks for each permission separately.") {
                if !accessReady {
                    Button("Later") { permissions.closeOnboarding() }.keyboardShortcut(.cancelAction)
                } else if repair {
                    Button("Try Dictation") { step = .firstTake }
                    Button("Done") { permissions.closeOnboarding() }.prominent().keyboardShortcut(.defaultAction)
                } else {
                    Button("Continue") {
                        model.defaults.set(true, forKey: "setup.permissionsGranted")
                        step = .firstTake
                    }.prominent().keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    private func recoveryStatus(_ message: String) -> Text {
        guard let fallback = speech.switchFallback else { return Text(message) }
        switch fallback {
        case .failed(let modelID):
            if let failed = speech.models.first(where: { $0.id == modelID }) {
                return Text("Couldn’t switch to \(failed.name). \(speech.selectedModel.name) is still selected. See \(failed.name)’s Details in Advanced → Speech Models.")
            }
            return Text("Couldn’t switch models. \(speech.selectedModel.name) is still selected. Check Details in Advanced → Speech Models.")
        case .cancelled:
            return Text("Switch cancelled. \(speech.selectedModel.name) is still selected. Choose another model anytime in Advanced → Speech Models.")
        }
    }

    @ViewBuilder private var preparation: some View {
        let selected = speech.selectedModel.name
        switch modelState {
        case .preparing(let progress):
            let downloading = progress.phase == .downloading
            let label = "\(downloading ? "Downloading" : "Loading") \(downloading && progress.component == Self.detector ? "speech detection" : "speech recognition")"
            // Nothing on the first step waits for this, so its light stays hollow and the row says to keep going.
            StatusRow(.off, Text(preparing(progress) + (step == .permissions ? " You can keep going." : ""))) {
                if downloading, let fraction = progress.fractionCompleted {
                    ProgressView(value: fraction).progressViewStyle(.linear).tint(GoblinBrand.moss).frame(width: 72)
                        .accessibilityLabel(label)
                    Text(fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit().accessibilityHidden(true)
                } else {
                    ProgressView().controlSize(.small).accessibilityLabel(label)
                }
                if downloading {
                    Button("Cancel") { speech.cancelPreparation() }.disabled(speech.pendingModel == nil && speech.activeSessionCount > 0)
                }
            }
        case .failed(let message):
            StatusRow(.problem, recoveryStatus("I couldn’t load \(selected).")) {
                Button("Details…") { showingFailure = true }
                    .popover(isPresented: $showingFailure) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("I couldn’t load \(selected).").font(.headline)
                            Text(message).textSelection(.enabled)
                            Text("For damaged files, open Advanced → Speech Models → Details and choose Download Again.")
                                .foregroundStyle(.secondary)
                        }.padding().frame(width: 320)
                    }
                Button("Retry \(selected)") { speech.retry() }.disabled(!speech.canChangeModel)
            }
        case .cancelled, .unloaded, .notPrepared:
            StatusRow(.waiting, recoveryStatus("Load \(selected) to start practicing.")) {
                Button(modelState == .cancelled ? "Resume \(selected)" : "Load \(selected)") { speech.retry() }
                    .disabled(!speech.canChangeModel)
            }
        case .ready:
            StatusRow(.ready, Text("Speech recognition is ready on this Mac."))
        case .unloading, .cancelling, .stopped:
            StatusRow(.waiting, Text("Stopping speech recognition…"))
        }
    }

    /// The part that hears when someone is talking, by the name its download reports.
    private static let detector = "Speech detection"

    /// What's being fetched or loaded, and what it's for: this may be the first the person hears of it.
    private func preparing(_ progress: SpeechModelPreparationProgress) -> String {
        guard progress.phase == .downloading else { return "I’m loading speech recognition, which turns your voice into text." }
        if progress.component == Self.detector { return "I’m downloading speech detection, which tells me when you’re talking." }
        let size = ByteCountFormatter.string(fromByteCount: (speech.pendingModel ?? speech.selectedModel).downloadBytes, countStyle: .decimal)
        return "I’m downloading speech recognition (\(size)), which turns your voice into text."
    }

    private var currentPermission: PermissionModel.Permission? {
        [.microphone, .accessibility].first { !permissions.snapshot.isGranted($0) }
    }

    private func permissionRow(_ permission: PermissionModel.Permission, symbol: String, title: String, detail: String) -> some View {
        let granted = permissions.snapshot.isGranted(permission)
        let current = permission == currentPermission
        let waiting = waitingFor == permission && !granted
        let light: LightState = granted ? .ready : waiting ? .waiting : .off
        return HStack(spacing: 12) {
            VStack(spacing: 5) {
                StatusLight(state: light)
                Text(granted ? "ON" : waiting ? "WAIT" : "OFF").font(.system(size: 10, weight: .semibold)).tracking(0.7).foregroundStyle(.secondary)
            }
            .frame(width: 40)
            Image(systemName: symbol).font(.system(size: 15)).foregroundStyle(.secondary)
                .frame(width: 30, height: 30)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.row.weight(.semibold))
                Text(detail).font(.status).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if waiting && !(permission == .microphone && permissions.snapshot.microphone == .notDetermined) {
                    Text("Turn on gob.lin in System Settings, then come back.")
                        .font(.status).foregroundStyle(GoblinBrand.candleText).padding(.top, 4)
                }
            }
            Spacer(minLength: 8)
            if granted {
                Label("Allowed", systemImage: "checkmark").font(.status.weight(.medium)).foregroundStyle(GoblinBrand.mossText)
            } else if current {
                let label = permission == .microphone && permissions.snapshot.microphone == .notDetermined ? "Continue…" : "Open System Settings"
                Button(label) { waitingFor = permission; permissions.request(permission) }
                    .accessibilityLabel("\(label) for \(title)")
                    .prominent().keyboardShortcut(.defaultAction)
            }
        }
        .padding(.vertical, 11).padding(.leading, 8).padding(.trailing, 12)
        .background(current ? AnyShapeStyle(GoblinBrand.selection) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private var firstTakeStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            if modelState == .ready {
                headline("Try dictation.", Text("Hold \(Text(shortcutName).fontWeight(.semibold)), read the sentence aloud, then let go."))
            } else {
                headline("Try dictation.", Text(take == nil ? "Practice once speech recognition is ready, or skip it."
                                                           : "Your practice take worked. Continue when you’re ready."))
            }
            HStack(spacing: 16) {
                if hotkeys.shortcut.keys.count <= 2 {
                    TalkKeyCaps(shortcut: hotkeys.shortcut, light: practice.state == .listening || take != nil ? .ready : .off)
                }
                Text("“The goblin types faster than I do.”").font(.reading.weight(.medium))
            }.padding(.top, 20)
            takeField
                .overlay(alignment: .topTrailing) {
                    PeekingGoblin(sprite: take == nil ? .shut : .cackle, scale: 1)
                        .alignmentGuide(.top) { $0[.bottom] }.padding(.trailing, 40)
                }
                .padding(.top, 56)
            Group {
                if modelState != .ready { preparation }
                else {
                    switch practice.state {
                    case .idle: StatusRow(.off, Text("This practice stays out of History. I discard the audio."))
                    case .listening: StatusRow(.ready, Text("Listening. Let go when you’re done."))
                    case .transcribing: StatusRow(.waiting, Text("Turning your words into text…"))
                    case .hint(let hint): StatusRow(.waiting, Text(hint))
                    case .result: StatusRow(.ready, Text("Got it. Try again if you like, or continue."))
                    }
                }
            }.padding(.top, 12)
            HStack(spacing: 10) {
                ShortcutRecorder(service: hotkeys, showsCurrent: modelState != .ready && hotkeys.shortcut.keys.count > 2, purpose: .practice)
                    .disabled(practice.state.busy)
                Spacer()
                Group {
                    if take != nil {
                        Button("Continue") { step = .hired; celebrate = true }.prominent().keyboardShortcut(.defaultAction)
                    } else {
                        Button("Skip Practice") { leavePractice(); permissions.closeOnboarding() }
                    }
                }.closingActions().disabled(hotkeys.recorderActive)
            }.frame(maxHeight: .infinity, alignment: .bottom)
        }
        .onChange(of: hotkeys.shortcut) { _, _ in practice.state = .idle }
    }

    private var takeField: some View {
        Text(take ?? "Your words land here.")
            .font(.reading).lineSpacing(3)
            .foregroundStyle(take == nil ? .secondary : .primary)
            .textSelection(.enabled).lineLimit(3)
            .frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading)
            .padding(.horizontal, 16).padding(.vertical, 14)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: Radius.plate, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.plate, style: .continuous)
                .strokeBorder(take == nil ? AnyShapeStyle(.quaternary) : AnyShapeStyle(GoblinBrand.moss), lineWidth: take == nil ? 0.5 : 1.5))
            .background(RoundedRectangle(cornerRadius: Radius.plate + 4, style: .continuous).fill(GoblinBrand.moss.opacity(take == nil ? 0 : 0.12)).padding(-4))
    }

    private var hiredStep: some View {
        VStack(spacing: 0) {
          // One centred column, centred in the space above the buttons.
          VStack(spacing: 0) {
            Celebration(active: celebrate)
            Text("You're hired.").font(.hero).tracking(-0.4).padding(.top, 18).accessibilityAddTraits(.isHeader)
            Text("In a text field, hold \(shortcutName) to talk or tap once to start and again to stop.")
                .font(.row).multilineTextAlignment(.center).padding(.top, 8)
            takeField.frame(width: 440).padding(.top, 16)
            Text("Practice isn’t saved. Future dictations and audio go to History.")
                .font(.status).foregroundStyle(.secondary).padding(.top, 8)
            HStack(spacing: 12) {
                HStack(spacing: 12) {
                    Image(nsImage: GoblinBrand.menuImage(.idle)).padding(.horizontal, 4).frame(height: 22)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: Radius.control))
                    Image(systemName: "wifi").font(.system(size: 13))
                    Text(Date(), format: .dateTime.hour().minute()).font(.status.weight(.medium)).monospacedDigit()
                }
                .padding(.horizontal, 10).frame(height: 28)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
                .accessibilityHidden(true)
                Text("That's me, top right. Click me for history and settings.").font(.status).foregroundStyle(.secondary)
            }
            .padding(8).padding(.trailing, 4)
            .background(GoblinBrand.caseBackground.opacity(0.6), in: RoundedRectangle(cornerRadius: Radius.plate, style: .continuous))
            .padding(.top, 16)
          }
          .frame(maxHeight: .infinity)
            HStack(spacing: 10) {
                // A quiet sign-off in the corner: a faint tint, not a terminal window.
                GoblinTagline(size: 20, reply: "ok").fixedSize()
                    .padding(.horizontal, 10).frame(height: 28)
                    .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
                Spacer()
                Button("Privacy & Data…") { permissions.closeOnboarding(); model.openSettings(.privacy) }
                Button("Done") { permissions.closeOnboarding() }.prominent().keyboardShortcut(.defaultAction)
            }
            .closingActions()
        }
        .frame(maxWidth: .infinity)
    }
}

/// The app's one long animation: sparkles and coins appear at 1×, step up to full size, and stay.
/// Pixel art never tweens, so the steps are instant and only the first appearance fades.
private struct Celebration: View {
    let active: Bool
    @State private var stage = 0
    // ponytail: shown settled when the step opens without a fresh take, e.g. in fixtures.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let pieces: [(Sprite, CGFloat, CGFloat, CGFloat)] = [
        (.spark, -86, -40, 3), (.spark, 84, -52, 2), (.spark, 106, 14, 3), (.spark, -100, 40, 2),
        (.coin, -58, 2, 2), (.coin, 66, -20, 2),
    ]

    var body: some View {
        PixelSprite(sprite: .cackle, scale: 2)
            .overlay {
                ForEach(Array(pieces.enumerated()), id: \.offset) { _, piece in
                    PixelSprite(sprite: piece.0, scale: stage == 2 || reduceMotion ? piece.3 : 1)
                        .offset(x: piece.1, y: piece.2)
                        .opacity(stage > 0 || reduceMotion ? 1 : 0)
                }
            }
            .task {
                guard active, !reduceMotion else { stage = 2; return }
                withAnimation(.easeOut(duration: 0.15)) { stage = 1 }
                try? await Task.sleep(for: .milliseconds(200))
                stage = 2
            }
    }
}
