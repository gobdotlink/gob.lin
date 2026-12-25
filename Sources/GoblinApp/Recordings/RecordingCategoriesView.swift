import GoblinMeetings
import SwiftUI

/// What a recording is and what it's about, under its title: "Podcast · Cars". A click changes either.
struct RecordingCategoriesButton: View {
    let recording: Recording
    let controller: RecordingsController
    @State private var editing = false

    var body: some View {
        let words = recording.categories?.words ?? []
        Button { editing = true } label: {
            Label(words.isEmpty ? "Add Categories" : words.joined(separator: " · "), systemImage: "tag")
                .font(.status).foregroundStyle(GoblinBrand.mossText).lineLimit(1)
                .frame(minHeight: 22).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("Change what kind of recording this is and what it's about")
        .accessibilityLabel(words.isEmpty ? "Add Categories" : "Categories: \(words.joined(separator: ", "))")
        .accessibilityHint("Changes the format and topics")
        .popover(isPresented: $editing, arrowEdge: .bottom) { RecordingCategoriesEditor(recording: recording, controller: controller) }
    }
}

/// The format and topics to choose from. Every change is saved as it's made.
struct RecordingCategoriesEditor: View {
    let recording: Recording
    @ObservedObject var controller: RecordingsController
    @State private var own = ""

    private var categories: RecordingCategories { recording.categories ?? RecordingCategories() }
    private var isEmpty: Bool { own.allSatisfy(\.isWhitespace) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Format", selection: Binding { categories.format } set: { controller.setFormat(recording.id, $0) }) {
                Text("None").tag(RecordingFormat?.none)
                Divider()
                ForEach(RecordingFormat.allCases, id: \.self) { Text($0.title).tag(RecordingFormat?.some($0)) }
            }
            .pickerStyle(.menu)
            Hairline()
            Text("Topics").accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: 7) {
                ForEach(controller.topics, id: \.self) { topic in
                    Toggle(topic, isOn: Binding { categories.topics.contains(topic) } set: { controller.setTopic(recording.id, topic, $0) })
                        .toggleStyle(.checkbox).tint(GoblinBrand.moss).lineLimit(1)
                }
            }
            .accessibilityElement(children: .contain).accessibilityLabel("Topics")
            HStack(spacing: 8) {
                TextField("Topic", text: $own, prompt: Text("Another topic")).textFieldStyle(.roundedBorder).labelsHidden().onSubmit(add)
                    .accessibilityLabel("Another topic")
                Button("Add", action: add).disabled(isEmpty)
            }
            Text("I keep what you change here when I write the summary again.")
                .font(.meta).foregroundStyle(GoblinBrand.plateDetail).fixedSize(horizontal: false, vertical: true)
        }
        .font(.status)
        .padding(16).frame(width: 320)
    }

    private func add() {
        guard !isEmpty else { return }
        controller.setTopic(recording.id, own, true)
        own = ""
    }
}

/// The filter menu's categories: the formats and topics the list has, to show only those or to leave them out.
struct RecordingCategoryMenus: View {
    let recordings: [Recording]
    @Binding var filter: RecordingCategoryFilter

    var body: some View {
        let counts = recordings.flatMap { $0.categories?.all ?? [] }.reduce(into: [:]) { $0[$1, default: 0] += 1 }
        // One that's set stays listed after its last recording goes, or it couldn't be unset.
        let found = Set(counts.keys).union(filter.only).union(filter.hidden).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        let formats = found.filter(\.isFormat), topics = found.filter { !$0.isFormat }
        if !found.isEmpty {
            Divider()
            if !formats.isEmpty { Menu("Format", systemImage: "square.stack") { items(formats, counts, filter.only) { filter.pick($0, $1) } } }
            if !topics.isEmpty { Menu("Topic", systemImage: "tag") { items(topics, counts, filter.only) { filter.pick($0, $1) } } }
            Menu("Hide", systemImage: "eye.slash") {
                items(topics, counts, filter.hidden) { filter.hide($0, $1) }
                if !topics.isEmpty, !formats.isEmpty { Divider() }
                items(formats, counts, filter.hidden) { filter.hide($0, $1) }
            }
            if !filter.isEmpty { Button("Show All Categories", systemImage: "xmark") { filter = RecordingCategoryFilter() } }
        }
    }

    private func items(_ categories: [RecordingCategory], _ counts: [RecordingCategory: Int], _ on: Set<RecordingCategory>,
                       set: @escaping @MainActor (RecordingCategory, Bool) -> Void) -> some View {
        ForEach(categories, id: \.self) { category in
            Toggle("\(category.title) · \((counts[category] ?? 0).formatted())", isOn: Binding { on.contains(category) } set: { set(category, $0) })
        }
    }
}
