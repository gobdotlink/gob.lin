import AppKit
import GoblinMeetings
import Observation
import SwiftUI
import UniformTypeIdentifiers

extension RecordingSource.Link {
    var youTubeID: String? {
        guard identity.utf8.allSatisfy({ $0 < 128 }), let match = identity.wholeMatch(of: /youtube:([A-Za-z0-9_-]{11})/),
              match.1 != "videoseries", match.1 != "live_stream",
              page.absoluteString == "https://www.youtube.com/watch?v=\(match.1)" else { return nil }
        return String(match.1)
    }
}

/// What a recording's page shows and does: everything read from the store, the player, and find. The views take this
/// one object, so a tick of progress or of the playhead redraws only the small views that read it.
@Observable @MainActor final class RecordingPage {
    /// Where a time on the page plays from.
    enum Original: Equatable {
        case opening
        /// On this Mac, in the player.
        case here
        /// The media went and the link stays. YouTube can still play here.
        case page(RecordingSource.Link)
        /// The person's file is missing, or is another version now; says which.
        case missing(String, changed: Bool)
    }

    /// The transcript in order, with each picture where it first showed.
    enum Row: Identifiable, Equatable {
        case line(TranscriptTurn, showsName: Bool)
        case picture(RecordingMoment)

        enum ID: Hashable { case line(UUID), picture(Int) }
        var id: ID {
            switch self {
            case .line(let turn, _): .line(turn.id)
            case .picture(let moment): .picture(moment.id)
            }
        }
    }

    struct Change {
        var message: String
        /// A second sentence, when there's more to say.
        var warning: String?
        /// Its Undo waits while the summary is written again, which would land on top of the version it brings back.
        var isRewrite = false
        var undo: () -> Void
    }

    let id: UUID
    @ObservationIgnored let controller: RecordingsController
    let player = RecordingPlayer()
    let preview = ScreenPreview()
    private(set) var recording: Recording

    private(set) var loaded = false
    private(set) var original = Original.opening
    /// The file in Finder: the person's own, not media fetched into gob.lin's folder.
    private(set) var file: URL?
    private(set) var transcript: RecordingTranscript?
    private(set) var rows: [Row] = []
    /// One lane per voice, named ones first by how long they talked, and what isn't a voice last.
    private(set) var voices: [MeetingLane] = []
    /// The lanes the person said aren't a voice, by the name they're shown under.
    private(set) var notVoices: Set<String> = []
    /// Voices were told apart, one or more, even if they share a name now, so the name can still be changed.
    private(set) var hasVoices = false
    private var palette = VoiceColors([])
    private(set) var names: [String: String] = [:]
    /// The names a person decided on, without the ones I gave: what an undo goes back to.
    private var given: [String: String] = [:]
    /// Who the voices without a name sound like, and names to pick from.
    private(set) var hints = RecordingVoiceHints()
    /// What's still to be answered about remembering voices in recordings, while Remember voices is on.
    private(set) var voiceQuestion: VoiceQuestion?
    enum VoiceQuestion: Equatable {
        /// Whether it's for recordings too.
        case recordings
        /// A yes from before I asked about these: whether it's for this many others, named and not learned from, too.
        case named(Int)
    }
    /// The voice Who's This? is open for: the name it had then, and its labels.
    struct Asking {
        var voice: String
        var labels: [String]
    }
    /// A name I give it or take off it meanwhile waits until that closes, instead of taking the popover away from what's
    /// being typed.
    @ObservationIgnored var asking: Asking? {
        didSet {
            guard asking == nil, heldBack else { return }
            heldBack = false
            reloads += 1
        }
    }
    @ObservationIgnored private var heldBack = false
    /// Plays Who's This?'s clips, so listening to a voice leaves the page's playhead where it is.
    let clips = MeetingPlayer()
    @ObservationIgnored private var media: URL?
    /// Voiceprints were asked for once since this page opened.
    @ObservationIgnored private var askedForVoiceprints = false
    private(set) var moments: [RecordingMoment] = []
    private(set) var summary: RecordingSummary?
    /// The transcript or the pictures changed after the summary was written.
    private(set) var isStale = false
    private(set) var earlier: [RecordingStore.EarlierSummary] = []
    private(set) var change: Change?
    /// Set for a moment after a picture was kept from playback.
    private(set) var keptPicture = false
    /// Bumped to read the store again after a change made here.
    private(set) var reloads = 0

    // MARK: Showing

    /// The transcript follows the line being said, until the person scrolls it away.
    var following = false
    /// A row to scroll to, once.
    var reveal: Row.ID?
    /// Scroll to where the transcript starts, once.
    var goesToTranscript = false
    /// Put the keyboard in the find field, once it's there.
    var startsFind = false
    /// The transcript sits beside the page, so playing from anywhere can move it without moving the page.
    @ObservationIgnored var transcriptBeside = false {
        // Back on the page, the transcript would scroll YouTube away.
        didSet { if !transcriptBeside, player.youTube != nil { following = false } }
    }
    /// The video on the page is in view; otherwise a small one stays in the corner while it plays.
    var videoInView = true
    var goesToVideo = false
    var dockClosed = false
    /// The title as it was when renaming it began, so one that arrives meanwhile isn't put back by leaving it. Nil while
    /// it's only there to read.
    var renaming: String?
    /// The title as it's shown, and as it's typed while renaming.
    var title: String
    /// The window's, while the page is showing. What the page put on it leaves with the page: an undo manager doesn't keep
    /// its targets, so ⌘Z on the next page would call one that's gone.
    @ObservationIgnored weak var undoManager: UndoManager? {
        didSet { if undoManager !== oldValue { oldValue?.removeAllActions(withTarget: self) } }
    }

    // MARK: Find

    var query = "" { didSet { if query != oldValue { find() } } }
    private(set) var matches: [RecordingFind.Match] = []
    /// The match last gone to.
    private(set) var match: Int?

    init(_ recording: Recording, controller: RecordingsController) {
        id = recording.id
        title = recording.title
        self.recording = recording
        self.controller = controller
    }

    /// Done with the title. What was typed is its new one, unless that's nothing or what it was.
    func saveTitle() {
        guard let before = renaming else { return }
        renaming = nil
        let typed = title.trimmingCharacters(in: .whitespacesAndNewlines), now = (controller[id] ?? recording).title
        // A title from a file's name can have a space at either end.
        if typed.isEmpty || typed == before.trimmingCharacters(in: .whitespacesAndNewlines) { title = now } else if typed != now { controller.rename(id, to: typed) }
    }

    /// Ask is about to take the keyboard, and what's typed next can be waiting already. A title still on its way to being
    /// a field would take it back, so it's done with now, once what's half typed with an input method is in it.
    func makeWayForAsk() {
        guard renaming != nil else { return }
        NSApp.keyWindow?.makeFirstResponder(nil)
        saveTitle()
    }

    private var store: RecordingStore { controller.store }
    var hasVideo: Bool { recording.media?.hasVideo ?? !moments.isEmpty }
    var turns: [TranscriptTurn] { transcript?.turns ?? [] }
    var length: Double { max(recording.media?.duration ?? 0, turns.last?.end ?? 0, moments.last?.at ?? 0, 1) }
    /// Something to read in time order: speech, or text read off the pictures.
    var hasScript: Bool { !turns.isEmpty || moments.contains { !($0.text ?? "").isEmpty } }
    /// Width over height, as the video is shown. Pictures keep it too, so an upright phone video's aren't cropped to a strip.
    var shape: CGFloat {
        guard let media = recording.media, media.width > 0, media.height > 0 else { return 1.6 }
        return min(3, max(0.4, CGFloat(media.width) / CGFloat(media.height)))
    }
    var isDocked: Bool { original == .here && hasVideo && !videoInView && !dockClosed && player.started && !player.inPictureInPicture }

    func moment(_ id: Int) -> RecordingMoment? { moments.first { $0.id == id } }
    func imageURL(_ moment: RecordingMoment) -> URL { store.imageURL(moment, of: id) }

    // MARK: Loading

    func load(_ recording: Recording) async {
        self.recording = recording
        var transcript = await store.transcript(id), names = await store.speakerNames(id)
        let moments = await store.moments(id)
        let given = await store.givenNames(id), hints = await store.voiceHints(id), notVoices = await store.notVoices(id)
        let left = controller.remembersVoices == true && controller.coversNamed == nil ? await store.unlearned().filter { $0 != id }.count : 0
        let summary = await store.summary(id), earlier = await store.earlierSummaries(id), evidence = await store.evidenceRevision(id)
        var original = Original.opening, media: URL?
        do {
            media = try await store.mediaURL(id)
            original = .here
        } catch {
            var changed = false
            if case RecordingError.mediaChanged = error { changed = true }
            if let link = recording.source.link { original = .page(link) } else { original = .missing(error.localizedDescription, changed: changed) }
        }
        guard !Task.isCancelled else { return }
        // Only the names wait. In another transcript the same label can be someone else.
        heldBack = if let asking, let transcript, transcript.createdAt == self.transcript?.createdAt {
            transcript.turns.contains { asking.labels.contains($0.label ?? $0.speaker) && $0.speaker != asking.voice }
        } else { false }
        if heldBack { (transcript, names) = (self.transcript, self.names) }
        // A new summary makes undoing an edit to the last one wrong.
        var replaced: RecordingStore.EarlierSummary?
        if summary?.written != self.summary?.written {
            forget()
            if let summary, let before = self.summary { replaced = RecordingStore.replaced(before, by: summary, known: self.earlier, earlier: earlier) }
        }
        let marked = { (moments: [RecordingMoment]) in moments.filter { $0.reason == .marked }.count }
        if loaded, marked(moments) > marked(self.moments) { flashKept() }
        self.names = names
        self.given = given
        self.hints = hints
        voiceQuestion = !hints.canRemember ? nil : controller.remembersVoices == nil ? .recordings : left > 0 && controller.coversNamed == nil ? .named(left) : nil
        self.summary = summary
        self.earlier = earlier
        isStale = summary.map { $0.written.evidence != evidence } ?? false
        if transcript != self.transcript || moments != self.moments || !loaded {
            self.transcript = transcript
            self.moments = moments
            self.notVoices = Set(turns.filter { notVoices.contains($0.label ?? $0.speaker) }.map(\.speaker))
            let lanes = MeetingTimeline.lanes(turns)
            voices = lanes.filter { !self.notVoices.contains($0.name) } + lanes.filter { self.notVoices.contains($0.name) }
            hasVoices = transcript?.voices.isEmpty == false
            palette = VoiceColors(turns.map(\.speaker))
            rows = Self.rows(turns, moments, named: hasVoices)
            player.follow(turns, moments)
            preview.items = moments.map { ScreenPreview.Item(id: $0.id, url: imageURL($0), title: title($0)) }
            find()
        }
        file = recording.source.file == nil ? nil : media
        self.media = media
        let link = recording.source.link
        let canStream = media == nil && (recording.download.status == .done || recording.media != nil || !moments.isEmpty || hasScript)
        player.load(media, youTubeID: canStream ? link?.youTubeID : nil, at: link?.startAt ?? 0)
        self.original = original
        loaded = true
        if let replaced { rewrote(replaced) }
        // One still being worked on can have passed the point where it makes its own.
        if hasVoices, media != nil, !askedForVoiceprints, !recording.isUnfinished {
            askedForVoiceprints = true
            controller.makeVoiceprints(id)
        }
    }

    static func rows(_ turns: [TranscriptTurn], _ moments: [RecordingMoment], named: Bool) -> [Row] {
        var pending = moments.sorted { ($0.spans.first?.start ?? $0.at) < ($1.spans.first?.start ?? $1.at) }[...]
        var rows: [Row] = [], previous: String?
        for turn in turns {
            while let next = pending.first, next.spans.first?.start ?? next.at <= turn.start {
                rows.append(.picture(next))
                pending.removeFirst()
            }
            rows.append(.line(turn, showsName: named && previous != turn.speaker))
            previous = turn.speaker
        }
        return rows + pending.map(Row.picture)
    }

    // MARK: Playing

    /// Times on the page do something: play, or open the link's page.
    var canPlay: Bool {
        switch original {
        case .here, .page: true
        case .opening, .missing: false
        }
    }

    var isMissing: Bool { if case .missing = original { true } else { false } }

    var playsYouTube: Bool { player.youTubeID != nil && !player.youTubeFailed }
    var playsHere: Bool { original == .here || playsYouTube }

    func openOriginal(_ link: RecordingSource.Link, at seconds: Double? = nil) {
        guard link.page.scheme == "https" else { return }
        player.pause()
        NSWorkspace.shared.open(link.page(at: seconds ?? player.time))
    }

    /// The inline transcript mustn't scroll the YouTube player away. A separate panel can follow it.
    func play(from at: Double, lead: Double = RecordingPlayer.lead, inScript: Bool = false) {
        if playsYouTube {
            following = transcriptBeside
            goesToVideo = true
            player.play(from: at)
        } else if original == .here {
            following = inScript || transcriptBeside
            dockClosed = false
            player.play(from: at - lead)
        } else if case .page(let link) = original {
            openOriginal(link, at: at)
        }
    }

    func playPreview() { if playsYouTube { togglePlay() } else { play(from: player.time, lead: 0) } }

    func playTitle(_ at: Double) -> String {
        let time = MeetingTimeline.clock(at)
        if playsYouTube { return "Play From \(time) via YouTube" }
        guard case .page(let link) = original else { return "Play From \(time)" }
        return link.page(at: 1) == link.page ? "Open \(recording.source.name)" : "Open on \(recording.source.name) at \(time)"
    }

    func togglePlay() {
        if playsYouTube {
            if player.playing { return player.pause() }
            // Until YouTube is loaded, only the saved length can tell whether it's over.
            let over = player.youTube == nil ? player.time >= length - 0.15 : player.youTubeEnded
            return play(from: over ? 0 : player.time)
        }
        following = transcriptBeside
        dockClosed = false
        player.toggle()
    }

    func keepPicture() { controller.keepPicture(id, at: player.time) }

    private func flashKept() {
        keptPicture = true
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            keptPicture = false
        }
    }

    // MARK: Pictures

    /// "Picture at 4.02, shown 3 times": Quick Look's title and the name Save As offers.
    func title(_ moment: RecordingMoment) -> String {
        let visits = moment.spans.count > 1 ? ", shown \(moment.spans.count) times" : ""
        return "Picture at \(MeetingTimeline.clock(moment.at).replacingOccurrences(of: ":", with: "."))" + visits
    }

    /// Opens Quick Look on a picture, stepping through all of them.
    func open(_ moment: RecordingMoment) { preview.open(moment.id) }

    func remove(_ moment: RecordingMoment, fromChapter chapter: Int) {
        guard let summary, summary.chapters.indices.contains(chapter),
              let place = summary.chapters[chapter].moments.firstIndex(of: moment.id) else { return }
        controller.removePicture(moment.id, fromChapter: chapter, of: id)
        let store = store, id = id, picture = moment.id
        changed("Took the picture out of “\(summary.resolve(summary.chapters[chapter].title, names: names))”.") { [weak self] in
            Task {
                try? await store.editSummary(id) { summary in
                    guard summary.chapters.indices.contains(chapter), !summary.chapters[chapter].moments.contains(picture) else { return }
                    summary.chapters[chapter].moments.insert(picture, at: min(place, summary.chapters[chapter].moments.count))
                }
                self?.reloads += 1
            }
        }
    }

    // MARK: Voices

    /// A voice's colour. What isn't a voice has none, and still takes its turn, so the others keep theirs.
    func colors(_ voice: String) -> Color? { notVoices.contains(voice) ? nil : palette(voice) }

    /// Every label shown under `name`: naming two voices the same joins them on the page.
    private func labels(_ name: String) -> [String] {
        turns.reduce(into: []) { labels, turn in
            let label = turn.label ?? turn.speaker
            if turn.speaker == name, !labels.contains(label) { labels.append(label) }
        }
    }

    /// One of the voices shown under a name, told apart by where it's first heard.
    struct Heard: Identifiable {
        let labels: [String]
        let first: TranscriptTurn
        var id: String { labels[0] }
    }

    /// The voices shown under `name`. One I gave that name is changed by itself, so a wrong guess can go without the ones
    /// that are right. What a person joined, or gave one name, stays one.
    func heard(_ name: String) -> [Heard] {
        var lanes: [[String]] = []
        for label in labels(name) {
            let lane = { [given] (label: String) in given[label] ?? label }
            if let index = lanes.firstIndex(where: { lane($0[0]) == lane(label) }) { lanes[index].append(label) } else { lanes.append([label]) }
        }
        return lanes.compactMap { lane in turns.first { lane.contains($0.label ?? $0.speaker) }.map { Heard(labels: lane, first: $0) } }
    }

    /// Nobody has said that these are `voice`: the name is mine, and I'd still give it.
    func isGuess(_ voice: String, _ labels: [String]) -> Bool { labels.contains { hints.recognized[$0] == voice } }

    /// Why a voice has the name I gave it; nil once a person has said who it is. A name given to several voices has one only
    /// while all of it is mine, unless it's asked for the `labels` of one.
    func reason(_ voice: String, _ labels: [String]? = nil) -> String? {
        guard labels.map({ isGuess(voice, $0) }) ?? (hints.recognized.values.contains(voice) && !given.values.contains(voice)) else { return nil }
        return "I named this voice because it sounds like \(voice == MeetingPostProcessor.microphoneLabel ? "you" : "\(voice) in People")."
    }

    /// Gets ready to play a voice's clips: one thing is heard at a time.
    func listen() {
        player.pause()
        clips.load(microphone: nil, system: original == .here ? media : nil)
    }

    /// The answer to `voiceQuestion`. A yes to recordings starts with this one.
    func rememberVoices(_ on: Bool) {
        let asked = voiceQuestion
        voiceQuestion = nil
        if case .named = asked { return controller.setCoversNamed(on) }
        controller.setRemembersVoices(on)
        askedForVoiceprints = false
        reloads += 1
    }

    /// Shows a line in the transcript.
    func show(_ line: TranscriptTurn) {
        query = ""
        following = false
        reveal = .line(line.id)
    }

    /// `heard` is the only one of the voices under that name to change; without it, all of them.
    func rename(_ voice: String, _ heard: Heard? = nil, to name: String) {
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Names are matched exactly, so "sam" typed for another voice joins the one already here as "Sam".
        let name = voices.first { $0.name != voice && $0.name.caseInsensitiveCompare(typed) == .orderedSame }?.name ?? typed
        let all = labels(voice), labels = heard?.labels ?? all
        let place = heard.flatMap { labels.count < all.count ? " at \(MeetingTimeline.clock($0.first.start))" : nil } ?? ""
        let before = Dictionary(uniqueKeysWithValues: labels.map { ($0, given[$0] ?? "") })
        // The name I gave, given again, says I was right.
        let confirms = name == voice && isGuess(voice, labels)
        guard let first = labels.first, case let now = name.isEmpty ? first : name, now != voice || confirms else { return }
        // An empty name takes the name away: a voice named after its own label stays unnamed, however much it sounds like someone.
        controller.nameSpeakers(id, Dictionary(uniqueKeysWithValues: labels.map { ($0, name.isEmpty ? $0 : name) }))
        let message = name.isEmpty ? "Took the name \(voice) away\(place)."
            : confirms ? "Confirmed \(voice)\(place)."
            : voices.contains { $0.name == now } ? "Merged \(voice)\(place) into \(now)."
            : MeetingTimeline.isUnnamed(voice) ? "Named \(voice) \(now)." : "Renamed \(voice)\(place) to \(now)."
        changed(message) { [weak self] in
            guard let self else { return }
            controller.nameSpeakers(id, before)
        }
    }

    /// Says a voice is music or another sound, so I stop asking who it is, or takes that back.
    func markNotVoice(_ voice: String, _ on: Bool) {
        let labels = labels(voice)
        guard let first = labels.first else { return }
        controller.markNotVoices(id, labels, on)
        changed(on ? "Marked \(voice) as not a voice." : "\(first) is a voice again.") { [controller, id] in
            controller.markNotVoices(id, labels, !on)
        }
    }

    // MARK: Undo

    /// Being written, from the moment it's asked for.
    var isWriting: Bool { controller.progress[id]?.stage == .summary || [.waiting, .running].contains(recording.summary.status) }

    /// The summary was written again in place of `version`.
    private func rewrote(_ version: RecordingStore.EarlierSummary) {
        // Stopped partway, the new one leaves out what the old one had on the rest.
        let what = summary?.written.gaps.isEmpty == false ? "Rewrote the summary for part of this recording" : "Rewrote the summary"
        let message = summary?.written.ask.map { "\(what): “\($0)”." } ?? "\(what)."
        let left = controller.notes.ask.thread(store.directory(id)).left(in: version.summary)
        changed(message, warning: left, isRewrite: true) { [controller, id] in controller.restoreSummary(version.id, of: id) }
        // It took a while, so the person may be anywhere by now.
        AccessibilityNotification.Announcement([message, left].compactMap { $0 }.joined(separator: " ")).post()
    }

    private func changed(_ message: String, warning: String? = nil, isRewrite: Bool = false, undo: @escaping () -> Void) {
        undoManager?.removeAllActions(withTarget: self)
        change = Change(message: message, warning: warning, isRewrite: isRewrite, undo: undo)
        registerUndo()
    }

    private func registerUndo() {
        let isRewrite = change?.isRewrite == true
        undoManager?.registerUndo(withTarget: self) { page in
            MainActor.assumeIsolated {
                // Edit › Undo already took it off the stack, so it goes back on for later, once the stack is done.
                if isRewrite, page.isWriting { Task { page.registerUndo() } } else { page.undoChange() }
            }
        }
        if isRewrite { undoManager?.setActionName("Rewrite Summary") }
    }

    func undoChange() {
        let undo = change?.undo
        forget()
        undo?()
    }

    private func forget() {
        change = nil
        undoManager?.removeAllActions(withTarget: self)
    }

    // MARK: Find

    /// ⌘F: brings the field into view first where the transcript is further down the page.
    func find(beside: Bool) {
        if !beside { goesToTranscript = true }
        startsFind = true
    }

    private func find() {
        matches = RecordingFind.matches(query, turns: turns, moments: moments)
        match = nil
    }

    /// The next match or the one before, around the ends. Moves the playhead without starting it.
    func step(_ by: Int) {
        guard !matches.isEmpty else { return }
        let next = match.map { ($0 + by + matches.count) % matches.count } ?? (by > 0 ? 0 : matches.count - 1)
        match = next
        dockClosed = false
        if original == .here { player.seek(player.playing ? matches[next].at - RecordingPlayer.lead : still(matches[next])) }
    }

    /// Where a paused video shows a match: the picture itself for what was on screen, just before the words for what was said.
    private func still(_ found: RecordingFind.Match) -> Double {
        guard case .shown(let id, let visit, _) = found.place, let moment = moment(id), moment.spans.indices.contains(visit - 1) else {
            return found.at - RecordingPlayer.lead
        }
        return still(moment, moment.spans[visit - 1])
    }

    /// The picture itself when it's from this visit, since words can come up after the visit starts.
    private func still(_ moment: RecordingMoment, _ span: MeetingScreen.Span) -> Double {
        span.start <= moment.at && moment.at < span.end ? moment.at : min(span.start + 0.5, (span.start + span.end) / 2)
    }

    func play(_ found: RecordingFind.Match) {
        match = found.id
        play(from: found.at)
    }

    /// Leaves find and shows the match where it is in the transcript.
    func showInTranscript(_ found: RecordingFind.Match) {
        query = ""
        following = false
        reveal = switch found.place {
        case .said(let turn): .line(turn)
        case .shown(let moment, _, _): .picture(moment)
        }
    }

    /// Where Search sent someone: the playhead there, paused, and the transcript at the line or the picture.
    func show(at: Double?, picture: Int?, source: PassageSource?) {
        let moment = picture.flatMap(moment)
        guard let at = at ?? moment?.at else { return }
        if moment != nil, source == .screen || source == .sight { controller.onOpenedSearchPicture() }
        following = false
        if original == .here {
            // Words on screen are where find shows them; anything else is at its own time.
            if source == .screen, let moment, let visit = moment.spans.first { player.seek(still(moment, visit)) } else { player.seek(at) }
        } else if playsYouTube { player.cue(at) }
        reveal = moment.map { .picture($0.id) } ?? (turns.last { $0.start <= at } ?? turns.first).map { .line($0.id) }
    }

    /// Shows what was being said or shown at a time, without playing it.
    func show(_ at: Double) {
        query = ""
        following = false
        reveal = rows.last { row in
            switch row {
            case .line(let turn, _): turn.start <= at + 0.5
            case .picture(let moment): (moment.spans.first?.start ?? moment.at) <= at + 0.5
            }
        }?.id
    }

    // MARK: Copy and export

    enum Part { case words, summary, everything }

    func text(_ part: Part) async -> String? {
        switch part {
        case .words: transcript.map(RecordingPlainText.words)
        case .summary: summary == nil ? nil : try? await store.markdown(id, transcript: false)
        case .everything: try? await store.markdown(id)
        }
    }

    /// Asks where to save, as Markdown or plain text, and writes it whole or not at all.
    func export() {
        let markdown = UTType(filenameExtension: "md", conformingTo: .plainText) ?? .plainText
        let panel = NSSavePanel()
        panel.nameFieldStringValue = recording.title.replacingOccurrences(of: "/", with: "-")
        panel.allowedContentTypes = [markdown, .plainText]
        panel.showsContentTypes = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let plain = panel.currentContentType == .plainText && url.pathExtension.lowercased() != "md"
        Task {
            do {
                let text = plain ? RecordingPlainText.export(recording, summary: summary, transcript: transcript, moments: moments, names: names)
                    : try await store.markdown(id)
                try Data(text.utf8).write(to: url, options: .atomic)
            } catch { controller.problem = "I couldn't save it. \(error.localizedDescription)" }
        }
    }
}
