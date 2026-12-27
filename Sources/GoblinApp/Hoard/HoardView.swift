import AppKit
import GoblinCore
import SwiftUI

/// A treasure on its plinth, at a whole-number scale. One not found yet is a flat silhouette.
struct TreasureSprite: View {
    let treasure: Treasure
    var scale: CGFloat = 3
    var silhouette = false

    @MainActor private static var cache: [String: NSImage] = [:]

    var body: some View {
        let image = Self.image(treasure.id)
        Image(nsImage: image).renderingMode(silhouette ? .template : .original).resizable().interpolation(.none)
            .foregroundStyle(.primary.opacity(0.14))
            .frame(width: image.size.width * scale, height: image.size.height * scale)
            .accessibilityHidden(true)
    }

    @MainActor static func image(_ id: String) -> NSImage {
        if let image = cache[id] { return image }
        let image = GoblinBrand.sprite("hoard/" + id)
        cache[id] = image
        return image
    }
}

/// Everything found so far, shelf by shelf, with the next treasure on each shelf as a silhouette. DESIGN.md › Hoard.
struct HoardView: View {
    @ObservedObject var hoard: HoardModel
    @ObservedObject var meetings: MeetingsController
    /// The Settings window's pointer, so the goblin watches it like About's.
    let eyes: GoblinEyes
    /// New since the Hoard was last open, marked for this visit.
    @State private var fresh: Set<String> = []
    @State private var inspected: Treasure?

    var initialFinds = false
    var initialTreasureID: String? = nil
    var initialShelf: HoardShelf? = nil
    @State private var showsFinds = false
    @State private var selectedID: String?
    @State private var filter: HoardShelf?
    @State private var today = Date()
    @State private var shelfTarget: String?
    // Recent Finds and Next Up reuse treasure IDs; scroll anchors must identify shelf tiles only.
    private enum ShelfAnchor: Hashable { case treasure(String) }
    @FocusState private var focusedTreasure: String?
    @FocusState private var showAllFocused: Bool

    private var shelvesReady: Bool { hoard.stats != nil || !hoard.ledger.found.isEmpty }

    var body: some View {
        let finds = orderedFinds
        let filtered = finds.filter { filter == nil || $0.shelf == filter }
        let foundShelves = Set(finds.map(\.shelf))
        return ScrollViewReader { proxy in
            Group {
                if showsFinds { allFinds(filtered) }
                else { gallery }
            }
            .onChange(of: shelfTarget) { _, target in
                guard let target else { return }
                DispatchQueue.main.async {
                    proxy.scrollTo(ShelfAnchor.treasure(target), anchor: .center)
                    focusedTreasure = target
                    shelfTarget = nil
                }
            }
            .toolbar {
                if showsFinds {
                    ToolbarItem(placement: .navigation) {
                        Button { back() } label: {
                            Image(systemName: "chevron.left").frame(minWidth: 20, minHeight: 20)
                        }
                        .help("Back to Hoard").accessibilityLabel("Back to Hoard")
                        .keyboardShortcut(.cancelAction)
                    }
                    ToolbarTitle(title: "All Finds", subtitle: "\(filtered.count) \(filtered.count == 1 ? "treasure" : "treasures")", leading: 6)
                } else {
                    ToolbarTitle(title: "Hoard")
                }
                ToolbarSpacer(.flexible)
                ToolbarItem(placement: .primaryAction) {
                    if showsFinds {
                        Picker("Filter by Shelf", selection: $filter) {
                            Text("All Shelves").tag(nil as HoardShelf?)
                            ForEach(HoardShelf.allCases.filter { foundShelves.contains($0) }, id: \.self) {
                                Text($0.title).tag(Optional($0))
                            }
                        }.labelsHidden()
                    } else {
                        Menu("Jump to Shelf") {
                            ForEach(shelves(hoard.stats ?? HoardStats()), id: \.self) { shelf in
                                Button(shelf.title) {
                                    shelfTarget = Hoard.shelf(shelf).first?.id
                                }
                            }
                        }
                        .disabled(!shelvesReady)
                    }
                }
            }
        }
        .task { await hoard.refresh(meetings: true) }
        .onAppear {
            showsFinds = initialFinds
            selectedID = initialTreasureID ?? finds.first?.id
            if !initialFinds, let shelf = initialShelf { shelfTarget = Hoard.shelf(shelf).first?.id }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in today = Date() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in today = Date() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in today = Date() }
        .onChange(of: hoard.ledger.unseen, initial: true) { _, unseen in fresh.formUnion(unseen) }
        .onChange(of: filtered.map(\.id)) { _, ids in
            if !ids.contains(selectedID ?? "") { selectedID = ids.first }
        }
        .onDisappear { hoard.markSeen(fresh) }
        .sheet(item: $inspected) { treasure in
            TreasureSheet(treasure: treasure, hoard: hoard)
        }
    }

    private var gallery: some View {
        Form {
            // Finds show from the ledger at once; progress joins them when the first count lands.
            if shelvesReady {
                let stats = hoard.stats ?? HoardStats()
                let closest = closest(stats)
                Section {
                    hero(stats, closest: closest)
                    recentFinds
                    if !closest.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            CapsHeader("Next Up")
                            closestRow(closest, stats: stats)
                        }
                    }
                    if hoard.historyUnavailable {
                        StatusRow(.problem, Text("I can't read History right now, so dictation progress may be behind."))
                    }
                }
                ForEach(shelves(stats), id: \.self) { shelf in
                    Section {
                        shelfGrid(shelf, stats: stats)
                    } header: {
                        HStack {
                            Text(shelf.title)
                            Spacer()
                            let all = Hoard.shelf(shelf)
                            Text("\(all.filter(found).count) of \(all.count)").monospacedDigit().padding(.trailing, 14)
                        }
                    }
                }
            } else {
                Section { Text("Counting the hoard…").foregroundStyle(.secondary) }
            }
        }
        .formStyle(PlateFormStyle(maxWidth: .infinity))
    }

    // MARK: Summary

    private func hero(_ stats: HoardStats, closest: [Rung]) -> some View {
        let count = hoard.ledger.found.count, total = Hoard.treasures.count
        return HStack(alignment: .center, spacing: 22) {
            GazingGoblin(eyes: eyes, scale: 2)
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(count.formatted()).font(.system(size: 48, weight: .semibold)).monospacedDigit()
                    Text("of \(total) treasures").font(.reading.weight(.medium)).foregroundStyle(.secondary)
                }
                Text(sentence(stats, next: closest.first)).font(.row).padding(.top, 6)
                CandleMeter(fraction: Double(count) / Double(total)).frame(maxWidth: 360).padding(.top, 10)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    private func sentence(_ stats: HoardStats, next: Rung?) -> String {
        if hoard.ledger.found.isEmpty { return "Nothing in the hoard yet. One dictation and I'll start a pile." }
        if hoard.ledger.found.count == Hoard.treasures.count { return "Every treasure is in here. Shiny." }
        guard let next else { return "What's left are secrets and records to beat." }
        return "My hoard grows. \(next.treasure.name) is \(remaining(next.treasure, stats)) away."
    }

    private var orderedFinds: [Treasure] { Self.orderedFinds(in: hoard.ledger) }

    // Later catalogue entries come first on timestamp ties; original unlock dates stay unchanged.
    static func orderedFinds(in ledger: HoardLedger) -> [Treasure] {
        Hoard.treasures.enumerated().filter { ledger.found[$0.element.id] != nil }.sorted { lhs, rhs in
            let a = ledger.found[lhs.element.id]!, b = ledger.found[rhs.element.id]!
            if a.before != b.before { return !a.before }
            if !a.before && a.date != b.date { return a.date > b.date }
            return lhs.offset > rhs.offset
        }.map(\.element)
    }

    static func recentFinds(in ledger: HoardLedger) -> [Treasure] {
        Array(orderedFinds(in: ledger).filter { ledger.found[$0.id]?.before == false }.prefix(3))
    }

    private var recentFinds: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                CapsHeader("Recent Finds")
                Spacer()
                if !hoard.ledger.found.isEmpty {
                    Button {
                        filter = nil
                        selectedID = orderedFinds.first?.id
                        showsFinds = true
                    } label: {
                        HStack(spacing: 4) {
                            Text("Show All")
                            Image(systemName: "chevron.right").accessibilityHidden(true)
                        }.frame(minHeight: 20).contentShape(.rect)
                    }.buttonStyle(.borderless).foregroundStyle(GoblinBrand.mossText).focused($showAllFocused)
                }
            }
            let recent = Self.recentFinds(in: hoard.ledger)
            if recent.isEmpty {
                Text("New finds will appear here.").font(.row).foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: 3), alignment: .leading) {
                    ForEach(recent) { treasure in
                        Button { inspected = treasure } label: { findLabel(treasure, recent: true) }
                            .buttonStyle(HoverTileStyle())
                    }
                }
            }
        }
    }

    private func findLabel(_ treasure: Treasure, recent: Bool = false) -> some View {
        HStack(spacing: 10) {
            TreasureSprite(treasure: treasure, scale: 2)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(treasure.name).font(.row.weight(.semibold))
                    if !recent && fresh.contains(treasure.id) { newLabel }
                }
                if recent, let find = hoard.ledger.found[treasure.id] {
                    HStack(spacing: 4) {
                        Text(find.date.formatted(date: .abbreviated, time: .omitted)).font(.meta).foregroundStyle(.secondary)
                        if fresh.contains(treasure.id) { newLabel }
                    }
                } else { Text(treasure.requirement).font(.status).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
            if !recent { Image(systemName: "chevron.right").font(.meta).foregroundStyle(.secondary).accessibilityHidden(true) }
        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
    }

    private var newLabel: some View { Text("NEW").font(.capsLabel).foregroundStyle(GoblinBrand.candleText) }

    private func allFinds(_ filtered: [Treasure]) -> some View {
        let groups = Dictionary(grouping: filtered) { Self.findDay($0, ledger: hoard.ledger) }
        let days = Self.findDays(filtered, ledger: hoard.ledger)
        return HStack(alignment: .top, spacing: 18) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(days, id: \.self) { day in
                        VStack(alignment: .leading, spacing: 6) {
                            CapsHeader(dayTitle(day))
                            Plate(padding: 4) {
                                VStack(spacing: 0) {
                                    ForEach(groups[day] ?? []) { treasure in
                                        Button {
                                            selectedID = treasure.id
                                        } label: { findLabel(treasure).padding(6) }
                                            .buttonStyle(HoverTileStyle())
                                            .background(selectedID == treasure.id ? GoblinBrand.selection : .clear,
                                                        in: RoundedRectangle(cornerRadius: Radius.row))
                                            .accessibilityAddTraits(selectedID == treasure.id ? .isSelected : [])
                                    }
                                }
                            }
                        }
                    }
                }.padding(.bottom, 28)
            }.frame(maxWidth: .infinity)
            if let id = selectedID, let treasure = Hoard.treasure(id), filtered.contains(where: { $0.id == id }) {
                ScrollView {
                    Plate(padding: 0) {
                        TreasureSheet(treasure: treasure, hoard: hoard, embedded: true, showOnShelf: { locate(treasure) })
                    }
                }.frame(width: 340)
            }
        }.padding(.horizontal, 28).padding(.top, 2)
    }

    private func dayTitle(_ day: Date?) -> String {
        guard let day else { return "Found Before the Hoard" }
        let calendar = Calendar.current
        if calendar.isDate(day, inSameDayAs: today) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: today), calendar.isDate(day, inSameDayAs: yesterday) { return "Yesterday" }
        return day.formatted(date: .long, time: .omitted)
    }

    static func findDay(_ treasure: Treasure, ledger: HoardLedger, calendar: Calendar = .current) -> Date? {
        guard let find = ledger.found[treasure.id], !find.before else { return nil }
        return calendar.startOfDay(for: find.date)
    }

    static func findDays(_ treasures: [Treasure], ledger: HoardLedger, calendar: Calendar = .current) -> [Date?] {
        var days: [Date?] = []
        for treasure in treasures {
            let day = findDay(treasure, ledger: ledger, calendar: calendar)
            if !days.contains(day) { days.append(day) }
        }
        return days
    }

    private func back() {
        showsFinds = false
        DispatchQueue.main.async { showAllFocused = true }
    }

    private func locate(_ treasure: Treasure) {
        showsFinds = false
        shelfTarget = treasure.id
    }

    private func closestRow(_ closest: [Rung], stats: HoardStats) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: 3), alignment: .leading) {
            ForEach(closest, id: \.treasure.id) { rung in
                Button { inspected = rung.treasure } label: {
                    HStack(spacing: 10) {
                        TreasureSprite(treasure: rung.treasure, scale: 2, silhouette: true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(rung.treasure.name).font(.row.weight(.semibold)).lineLimit(1)
                            Text("\(remaining(rung.treasure, stats)) to go").font(.meta).foregroundStyle(.secondary)
                                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            CandleMeter(fraction: rung.fraction, height: 3).padding(.top, 4)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(HoverTileStyle())
                .accessibilityLabel("\(rung.treasure.name), \(remaining(rung.treasure, stats)) to go")
            }
        }
    }

    // MARK: Shelves

    /// Meeting shelves show while Meetings is on and the iPhone's once an iPhone has dictated, or once they hold
    /// something.
    private func shelves(_ stats: HoardStats) -> [HoardShelf] {
        HoardShelf.allCases.filter { shelf in
            if Hoard.shelf(shelf).contains(where: found) { return true }
            return shelf == .phone ? stats.value(.phone) > 0 : !shelf.needsMeetings || meetings.enabled
        }
    }

    private func found(_ treasure: Treasure) -> Bool { hoard.ledger.found[treasure.id] != nil }

    @ViewBuilder private func shelfGrid(_ shelf: HoardShelf, stats: HoardStats) -> some View {
        let all = Hoard.shelf(shelf)
        // A ladder shows what's found and the next rung; the rest wait unseen, counted by the header's "6 of 11".
        // Secrets all show, unfound as "???".
        let next = all.first { !found($0) }
        let shown = shelf == .secrets ? all : all.filter { found($0) || $0.id == next?.id }
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 132), spacing: 0, alignment: .top)], alignment: .leading, spacing: 12) {
            ForEach(shown) { treasure in
                TreasureCell(treasure: treasure, find: hoard.ledger.found[treasure.id], isNew: fresh.contains(treasure.id),
                             progress: treasure.id == next?.id && measured(treasure) ? (fraction(treasure, stats), treasure.percent(stats)) : nil) { inspected = treasure }
                    .id(ShelfAnchor.treasure(treasure.id))
                    .focused($focusedTreasure, equals: treasure.id)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: Progress

    private struct Rung { var treasure: Treasure; var fraction: Double }

    /// The next treasure on each shown shelf, closest first. Streaks and big days count a personal best, not a running
    /// total, so they never read as nearly there.
    private func closest(_ stats: HoardStats) -> [Rung] {
        shelves(stats).filter { ![.secrets, .streak, .bigDay].contains($0) }.compactMap { shelf in
            Hoard.shelf(shelf).first { !found($0) }.flatMap { measured($0) ? Rung(treasure: $0, fraction: fraction($0, stats)) : nil }
        }
        .sorted { $0.fraction > $1.fraction }
        .prefix(3).map { $0 }
    }

    private func fraction(_ treasure: Treasure, _ stats: HoardStats) -> Double {
        guard let threshold = treasure.threshold, threshold > 0 else { return 0 }
        return min(1, Double(stats.value(treasure.shelf)) / Double(threshold))
    }

    /// Whether `treasure` has a number to show yet: secrets never do, and History's shelves wait for its first tally.
    private func measured(_ treasure: Treasure) -> Bool {
        treasure.threshold != nil && (hoard.dictationsKnown || !treasure.shelf.countsDictations)
    }

    /// What's left to reach `treasure`: "1,520 words", "2 hours 10 minutes".
    private func remaining(_ treasure: Treasure, _ stats: HoardStats) -> String {
        treasure.shelf.phrase(max(1, (treasure.threshold ?? 0) - stats.value(treasure.shelf)))
    }
}

extension Treasure {
    /// How far there, in whole percent below 100, the same on the shelf and up close.
    func percent(_ stats: HoardStats) -> Int {
        guard let threshold, threshold > 0 else { return 0 }
        return min(99, stats.value(shelf) * 100 / threshold)
    }
}

/// One treasure on its shelf: lit when found, a silhouette with a progress bar when it's next.
private struct TreasureCell: View {
    let treasure: Treasure
    let find: HoardLedger.Find?
    let isNew: Bool
    /// Set for the next rung on a shelf: the meter's fraction and the whole percent read aloud.
    let progress: (fraction: Double, percent: Int)?
    let action: () -> Void

    private var hiddenSecret: Bool { treasure.secret != nil && find == nil }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 0) {
                // The sprite's own size, so every name on a row lines up and no cell is wider than its column.
                TreasureSprite(treasure: treasure, scale: 3, silhouette: find == nil)
                    .frame(height: 84, alignment: .bottom)
                Text(hiddenSecret ? "???" : treasure.name).font(.meta.weight(.semibold))
                    .foregroundStyle(find == nil ? .secondary : .primary)
                    .multilineTextAlignment(.center).lineLimit(2).fixedSize(horizontal: false, vertical: true).padding(.top, 7)
                // NEW rides the date line, clear of the sprite.
                Text("\(detail)\(isNew ? Text(" · NEW").fontWeight(.bold).foregroundStyle(GoblinBrand.candleText) : Text(""))")
                    .font(.meta).foregroundStyle(.secondary).monospacedDigit()
                    .multilineTextAlignment(.center).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                if let progress { CandleMeter(fraction: progress.fraction, height: 3).frame(width: 52).padding(.top, 5) }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 4).padding(.bottom, 6)
        }
        .buttonStyle(HoverTileStyle())
        .accessibilityLabel(accessibilityText)
    }

    private var detail: String {
        if hiddenSecret { return "A secret" }
        if let find, !find.before { return find.date.formatted(.dateTime.day().month(.abbreviated)) }
        return treasure.requirement
    }

    private var accessibilityText: String {
        if hiddenSecret { return "A secret, not found yet" }
        if let find {
            let when = find.before ? "found" : "found " + find.date.formatted(date: .long, time: .omitted)
            return "\(isNew ? "New: " : "")\(treasure.name), \(when)"
        }
        guard let progress else { return "\(treasure.name), \(treasure.requirement), not found yet" }
        return "\(treasure.name), \(treasure.requirement), \(progress.percent) percent there"
    }
}

/// A treasure up close: what it's for, the goblin's line and when it was found.
struct TreasureSheet: View {
    let treasure: Treasure
    @ObservedObject var hoard: HoardModel
    var embedded = false
    var showOnShelf: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let find = hoard.ledger.found[treasure.id]
        let hiddenSecret = treasure.secret != nil && find == nil
        let content = VStack(spacing: 0) {
            if embedded { CapsHeader(treasure.shelf.title).padding(.bottom, 12) }
            TreasureSprite(treasure: treasure, scale: 8, silhouette: find == nil)
                .frame(height: 224)
            Text(hiddenSecret ? "A Secret" : treasure.name).font(.cardTitle)
            Text(hiddenSecret ? "I'll tell you when you find it." : embedded ? treasure.requirement : "\(treasure.requirement) · \(treasure.shelf.title)")
                .font(.status).foregroundStyle(.secondary).padding(.top, 2)
            Text(hiddenSecret ? "Some treasures only show up once you stumble on them." : treasure.line)
                .font(.row).foregroundStyle(.primary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).padding(.top, 12)
            HStack(spacing: 8) {
                Chip(text: status(find), candle: find != nil)
                if !hiddenSecret { Chip(text: "\(treasure.material.name) plinth") }
            }
            .padding(.top, 14)
            if let showOnShelf {
                Button(action: showOnShelf) {
                    HStack(spacing: 4) {
                        Text("Show on Shelf")
                        Image(systemName: "chevron.right").accessibilityHidden(true)
                    }.frame(minHeight: 20).contentShape(.rect)
                }
                .buttonStyle(.borderless).foregroundStyle(GoblinBrand.mossText).padding(.top, 20)
            }
            if !embedded {
                HStack {
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).prominent()
                }
                .closingActions()
                .padding(.top, 20)
            }
        }
        .padding(GoblinBrand.pagePadding)
        .frame(width: embedded ? nil : 380)
        if embedded { content }
        else { content.onExitCommand { dismiss() } }
    }

    private func status(_ find: HoardLedger.Find?) -> String {
        if let find { return find.before ? "Found before the Hoard" : "Found \(find.date.formatted(date: .long, time: .omitted))" }
        guard treasure.threshold != nil, let stats = hoard.stats, hoard.dictationsKnown || !treasure.shelf.countsDictations else {
            return "Not found yet"
        }
        let value = stats.value(treasure.shelf)
        // A streak or a big day is a record to beat, not a total that fills up.
        if [.streak, .bigDay].contains(treasure.shelf) { return "Best so far: \(treasure.shelf.phrase(value))" }
        return "\(treasure.percent(stats))% there · \(treasure.shelf.phrase(value)) so far"
    }
}

private struct Chip: View {
    let text: String
    var candle = false

    var body: some View {
        Text(text).font(.meta).foregroundStyle(candle ? AnyShapeStyle(GoblinBrand.candleText) : AnyShapeStyle(.secondary))
            .padding(.horizontal, 9).padding(.vertical, 3)
            .background(GoblinBrand.plate, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).strokeBorder(.primary.opacity(0.1), lineWidth: 0.5))
    }
}

/// A thin candle bar on a faint track.
private struct CandleMeter: View {
    let fraction: Double
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { proxy in
            Capsule().fill(.primary.opacity(0.08))
                .overlay(alignment: .leading) {
                    Capsule().fill(GoblinBrand.candle).frame(width: max(height, proxy.size.width * min(1, max(0, fraction))))
                }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// A tile with a faint neutral wash under the pointer or keyboard focus, over its whole shape. Not moss: moss means selected.
private struct HoverTileStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HoverTile(configuration: configuration)
    }

    private struct HoverTile: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        @Environment(\.isFocused) private var focused

        var body: some View {
            configuration.label
                .padding(4)
                .background(.primary.opacity(configuration.isPressed ? 0.1 : hovering || focused ? 0.05 : 0),
                            in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
                .onHover { hovering = $0 }
        }
    }
}
