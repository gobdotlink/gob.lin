import SwiftUI

struct OverlaySettingsView: View {
    let overlay: OverlayController
    @ObservedObject var hotkeys: HotkeyService
    @AppStorage("overlayPosition") private var position = OverlayPosition.bottom.rawValue
    @AppStorage("overlay.milestones") private var milestones = true
    @AppStorage("overlay.termSuggestions") private var termSuggestions = true
    @AppStorage("overlay.profileQuestions") private var profileQuestions = true

    var body: some View {
        Section {
            LabeledContent {
                Picker("Corner", selection: $position) {
                    Text("Bottom right").tag(OverlayPosition.bottom.rawValue)
                    Text("Top right").tag(OverlayPosition.top.rawValue)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().tint(GoblinBrand.moss)
            } label: {
                Text("Corner")
                Text("Bottom right sits above the Dock; top right, below the menu bar. If your cursor is in that corner, I use the left side.")
            }
            LabeledContent("Preview the overlay") {
                Button("Preview") {
                    guard hotkeys.recording == nil else { return }
                    overlay.position = OverlayPosition(rawValue: position) ?? .bottom
                    let session = overlay.begin { overlay.hide() }
                    overlay.update(.listening, committed: "Your words show up here as you talk.", level: 0.45, session: session)
                    overlay.hide(after: 4, session: session)
                }
                .disabled(hotkeys.recording != nil)
            }
        } header: { Text("Dictation overlay") }
        Section {
            DisclosureGroup("Overlay suggestions") {
                VStack(spacing: 14) {
                    Toggle(isOn: $milestones) {
                        Text("Celebrate treasures")
                        Text("After a dictation, a note for something new in the Hoard, at most once a day.").rowDetail()
                    }
                    Toggle(isOn: $termSuggestions) {
                        Text("Offer words from your fixes")
                        Text("When you fix a misheard word, I ask to add it to the dictionary.").rowDetail()
                    }
                    Toggle(isOn: $profileQuestions) {
                        Text("Ask about new apps")
                        Text("When sorting isn't sure which profile an app belongs in, I ask after the take.").rowDetail()
                    }
                }
                .padding(.vertical, 10)
            }
        }
        .onChange(of: position) { _, value in overlay.position = OverlayPosition(rawValue: value) ?? .bottom }
    }
}
