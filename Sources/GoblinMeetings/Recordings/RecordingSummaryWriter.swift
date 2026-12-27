import CryptoKit
import Foundation
import Synchronization

/// Writes a recording's summary with the notes model the person chose. A short recording takes one request, or two when
/// it has more pictures than are worth sending one by one. A long one is written up in parts and then put together.
///
/// One recording never takes more than 26 requests and 160 images: 17 and 96 when every request is answered (eight
/// parts, each with its pictures chosen and written up, and one to put them together; 32 contact sheets and 64
/// pictures), the rest when every part has to be asked for twice.
public enum RecordingSummaryWriter {
    public struct Written: Sendable {
        /// Pictures looked up along the way are cited by the IDs they have in `added`, which start after the highest
        /// ID in the evidence so the two never mix.
        public var summary: RecordingSummary
        /// Pictures looked up in the original that the summary uses, their images in the folder given. Saved with
        /// `RecordingStore.publish`, which can give them other IDs.
        public var added: [RecordingMoment]
        /// What kind of recording it is and what it's about, from the same answer.
        public var format: RecordingFormat?
        public var topics: [String]
        /// Why the rest wasn't asked for, when the person has to do something first.
        public var stopped: (any Error)?

        public init(summary: RecordingSummary, added: [RecordingMoment], format: RecordingFormat? = nil, topics: [String] = [],
                    stopped: (any Error)? = nil) {
            self.summary = summary
            self.added = added
            self.format = format
            self.topics = topics
            self.stopped = stopped
        }
    }

    public struct Evidence: Sendable {
        public var recording: Recording
        public var transcript: RecordingTranscript?
        /// `RecordingStore.speakerNames`.
        public var names: [String: String]
        public var moments: [RecordingMoment]
        /// Where the moments' images are.
        public var frames: URL
        /// The media, to look closer at; nil when it can't be read now.
        public var media: URL?
        /// `RecordingStore.evidenceRevision`.
        public var revision: String
        /// Which of `names` nobody gave: they're sent only while they hold.
        var guesses: [String: String] = [:]

        public init(recording: Recording, transcript: RecordingTranscript?, names: [String: String], moments: [RecordingMoment], frames: URL,
                    media: URL?, revision: String, guesses: [String: String] = [:]) {
            self.guesses = guesses
            self.recording = recording
            self.transcript = transcript
            self.names = names
            self.moments = moments
            self.frames = frames
            self.media = media
            self.revision = revision
        }
    }

    /// Writes and saves: what the app and the CLI call. A run that had to stop partway saves what it has, then throws why.
    /// `settings.template` isn't used; `style`, `ask`, tool, model and effort are. `vocabulary` is the dictionary's spellings.
    @discardableResult
    public static func write(_ id: UUID, in store: RecordingStore, settings: NotesSettings, vocabulary: [String], runner: @escaping NotesModelRunner,
                             progress: @escaping @Sendable (RecordingProgress) -> Void = { _ in },
                             log: @escaping @Sendable (String) -> Void = { _ in }) async throws -> RecordingSummary {
        var evidence = try await store.evidence(id)
        // A folder of its own: another run can be at the same recording, such as a second `summarize`.
        let scratch = store.summaryScratch(id).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        // Asked before each request, as a long recording's go out over minutes.
        let nameChanged = Mutex(false)
        let checked: NotesModelRunner = { [guesses = evidence.guesses] request in
            var request = request
            let proceed = request.proceed
            request.proceed = {
                guard await store.stillNames(id, guesses) else {
                    nameChanged.withLock { $0 = true }
                    return false
                }
                return await proceed()
            }
            return try await runner(request)
        }
        let kept = await store.takeUnfinished(id) ?? RecordingSummaryKept()
        if let title = kept.title, title.given == evidence.recording.title, !evidence.recording.titled { evidence.recording.title = title.asked }
        var job = RecordingSummaryJob(evidence, settings: settings, vocabulary: vocabulary, runner: checked, scratch: scratch, progress: progress, log: log)
        // Not without a model's name, as the tool can answer with another one next time.
        job.kept = settings.model == nil || settings.api != nil ? nil : kept
        let written: Written, summary: RecordingSummary
        do {
            written = try await job.run()
            try Task.checkCancellation()
            // Evidence that changed meanwhile, such as a new transcript, leaves the summary marked out of date, not lost.
            summary = try await store.publish(written, imagesIn: scratch, for: id)
        } catch {
            await store.keepUnfinished(job.kept, for: id)
            if error is CancellationError, nameChanged.withLock({ $0 }), !Task.isCancelled { throw RecordingError.nameChanged }
            throw error
        }
        let saved = try await store.update(id) { recording in
            if let title = summary.title, !recording.titled, recording.source.link == nil { recording.title = title }
            recording.categorize(format: written.format, topics: written.topics)
        }
        if !summary.written.gaps.isEmpty || written.stopped != nil {
            // Only a title the summary gave: a new one from the link counts as a change.
            if let title = summary.title, saved.source.link == nil, saved.title == title { job.kept?.title = (evidence.recording.title, title) }
            await store.keepUnfinished(job.kept, for: id)
        }
        if let stopped = written.stopped {
            try await store.update(id) { $0.summary = RecordingWork(.failed, message: stopped.localizedDescription) }
            throw stopped
        }
        return summary
    }
}

/// Answers of a summary that was stopped or has gaps, so the next try asks only for the rest.
struct RecordingSummaryKept: Sendable {
    /// By everything that shapes the answer, pictures by what's in them.
    var answers: [[String]: Data] = [:]
    /// The title the model was given, and the one the unfinished summary then gave the recording, which alone would make
    /// every request a new one.
    var title: (asked: String, given: String)?

    /// Nil when a picture can't be read.
    static func key(_ request: NotesModelRequest, tool: NotesTool) -> [String]? {
        var key = [tool.rawValue, request.model ?? "", request.effort ?? "", request.instructions, request.input, String(decoding: request.schema, as: UTF8.self)]
        for image in request.images {
            guard let picture = try? Data(contentsOf: image.url) else { return nil }
            key += [image.label, SHA256.hash(data: picture).description]
        }
        return key
    }
}

/// One run of the writer.
struct RecordingSummaryJob: Sendable {
    typealias Section = RecordingMaterial.Section

    /// Pictures sent one by one in all, and with one section; a section with more has them chosen from contact sheets.
    /// On the same 36 pictures both ways found the same things: one by one was a request and some seconds shorter, the
    /// sheets took a third of the images. So sheets start where the images would add up.
    static let maximumPictures = 64
    static let picturesPerSection = 24
    /// Contact sheets in all, and for one section.
    static let maximumSheets = 32
    static let sheetsPerSection = 12
    /// Stretches of a section looked at more closely, the seconds each covers at most, and the pictures taken in each.
    static let maximumLooks = 2
    static let lookSeconds = 30.0
    static let picturesPerLook = 3

    let evidence: RecordingSummaryWriter.Evidence
    let settings: NotesSettings
    let vocabulary: [String]
    let runner: NotesModelRunner
    let scratch: URL
    let progress: @Sendable (RecordingProgress) -> Void
    let log: @Sendable (String) -> Void
    /// Takes a picture from the media at a time, into a folder.
    var capture: @Sendable (URL, Double, URL) async throws -> RecordingMoment = {
        try await RecordingPictures.capture($0, at: $1, reason: .inspected, into: $2)
    }

    /// What a run before this one got, and then this one too; nil keeps nothing.
    var kept: RecordingSummaryKept?

    private var material: RecordingMaterial
    private var added: [RecordingMoment] = []
    /// Set once asking again can't help (`isFinal`). Nothing more is asked for, and what was written stands.
    private var stopped: (any Error)?
    private(set) var requests = 0
    private(set) var images = 0

    init(_ evidence: RecordingSummaryWriter.Evidence, settings: NotesSettings, vocabulary: [String], runner: @escaping NotesModelRunner, scratch: URL,
         progress: @escaping @Sendable (RecordingProgress) -> Void = { _ in }, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.evidence = evidence
        self.settings = settings
        self.vocabulary = vocabulary
        self.runner = runner
        self.scratch = scratch
        self.progress = progress
        self.log = log
        // Notes over a provider's API carry no images (`MeetingNotesAPI.runner`).
        material = RecordingMaterial(evidence, showsPictures: settings.api == nil)
    }

    mutating func run() async throws -> RecordingSummaryWriter.Written {
        guard !material.isEmpty else { throw RecordingError.noEvidence }
        let started = Date(), sections = material.sections(chapters: evidence.recording.chapters ?? [])
        log("summary: \(material.lines.count) lines, \(material.pictures.count) pictures, \(sections.count) \(sections.count == 1 ? "part" : "parts")")
        var drafts: [RecordingSummaryDraft] = [], gaps: [MeetingScreen.Span] = [], failure: (any Error)?
        // shortcut: one part at a time; two at once would halve the wait on a long recording, if the plan's limits allow it.
        for section in sections {
            do {
                if let stopped { throw stopped }
                drafts.append(try await write(section))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failure = error
                log("summary: part \(section.number) failed: \(type(of: error))")
                if let last = gaps.last, last.end == section.start { gaps[gaps.count - 1].end = section.end } else {
                    gaps.append(.init(start: section.start, end: section.end))
                }
            }
        }
        guard !drafts.isEmpty else { throw failure ?? RecordingError.noEvidence }
        let whole = drafts.count == 1 ? drafts[0] : try await merge(drafts, gaps: gaps)
        let summary = RecordingSummary(title: whole.title, overview: whole.overview, keyPoints: whole.keyPoints, chapters: whole.chapters, written: .init(
            tool: settings.api?.rawValue ?? settings.tool.rawValue, model: settings.model, effort: settings.effort, style: settings.style,
            ask: MeetingNotesPrompt.cleanAsk(settings.ask), seconds: Date().timeIntervalSince(started), requests: requests, images: images,
            evidence: evidence.revision, speakers: material.speakers, gaps: gaps, promptVersion: RecordingSummaryPrompt.version))
        let cited = Set(RecordingStore.cited(summary))
        log("summary in \(Int(summary.written.seconds)) s: \(requests) requests, \(images) images, \(gaps.count) gaps")
        return .init(summary: summary, added: added.filter { cited.contains($0.id) }, format: whole.format, topics: whole.topics, stopped: stopped)
    }

    // MARK: Steps

    private var prompt: RecordingSummaryPrompt {
        RecordingSummaryPrompt(recording: evidence.recording, material: material, names: evidence.names, vocabulary: vocabulary, style: settings.style,
                               ask: settings.ask)
    }

    private mutating func write(_ section: Section) async throws -> RecordingSummaryDraft {
        let shown = Set(material.visits(in: section).map(\.picture)).intersection(material.visible)
        let pictures = try await choose(material.pictures.filter { shown.contains($0.id) }, in: section)
        report("Writing", section, step: 0.5)
        let attached = Set(pictures.map(\.id)), added = Set(added.map(\.id)), prompt = prompt, reader = RecordingSummaryReader(material)
        var request = request(prompt.instructions(section, attached: attached), prompt.input(section, attached: attached),
                              RecordingSummaryPrompt.schema(pictures: !material.visits(in: section).isEmpty))
        request.images = pictures.map { picture in
            .init(label: "[F\(picture.id)]", url: (added.contains(picture.id) ? scratch : evidence.frames).appendingPathComponent(picture.file))
        }
        return try await answer(request) { try reader.draft(from: $0, section: section, attached: attached) }
    }

    /// The pictures worth sending with a section: all when they're few, else the ones the model picks from contact
    /// sheets, with any it asked to look closer for. A pick that fails costs nothing but the choice: an even spread goes.
    private mutating func choose(_ pictures: [RecordingMoment], in section: Section) async throws -> [RecordingMoment] {
        let limit = min(Self.picturesPerSection, Self.maximumPictures / section.of)
        guard pictures.count > limit else { return pictures }
        report("Choosing pictures", section, step: 0)
        let grid = RecordingContactSheet.Grid.fitting(pictures)
        let candidates = RecordingMaterial.spread(pictures, limit: grid.count * min(Self.sheetsPerSection, Self.maximumSheets / section.of))
        let known = Set(candidates.map(\.id))
        do {
            var sheets: [NotesModelRequest.Image] = [], places: [Int: Int] = [:]
            for from in stride(from: 0, to: candidates.count, by: grid.count) {
                try Task.checkCancellation()
                let tiles = Array(candidates[from..<min(from + grid.count, candidates.count)]), number = sheets.count + 1
                let url = scratch.appendingPathComponent("sheet-\(section.number)-\(number).png")
                guard let sheet = RecordingContactSheet.draw(tiles, grid: grid, imagesIn: evidence.frames) else { throw CocoaError(.fileWriteUnknown) }
                try RecordingContactSheet.write(sheet, to: url)
                sheets.append(.init(label: "[Sheet \(number): " + tiles.map { "F\($0.id)" }.joined(separator: ", ") + "]", url: url))
                for tile in tiles { places[tile.id] = number }
            }
            var request = request(RecordingSummaryPrompt.reviewInstructions(keep: limit), prompt.reviewInput(section, sheets: places),
                                  RecordingSummaryPrompt.reviewSchema)
            request.images = sheets
            let review = try await ask(request) { data in
                guard let review = try? JSONDecoder().decode(RecordingSummaryPrompt.Review.self, from: data) else { throw MeetingNotesError.unreadableAnswer }
                return review
            }
            let looked = try await look(review.inspect.filter { known.contains($0.first) && known.contains($0.last) }, among: candidates, section)
            let picks = candidates.filter { $0.reason == .marked }.map(\.id) + review.keep.map(\.picture)
            var kept = Set<Int>()
            for id in picks where known.contains(id) && kept.count < limit - looked.count { kept.insert(id) }
            log("summary: chose \(kept.count) of \(candidates.count) pictures from \(sheets.count) sheets, looked up \(looked.count)")
            return candidates.filter { kept.contains($0.id) } + looked
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log("summary: choosing pictures failed: \(type(of: error))")
            return RecordingMaterial.spread(pictures, limit: limit)
        }
    }

    /// One closer look: a few pictures between each pair the model asked about. They get IDs after every one there is.
    /// Without the media, or for a time that can't be read, what's there has to do.
    private mutating func look(_ pairs: [RecordingSummaryPrompt.Review.Pair], among pictures: [RecordingMoment],
                               _ section: Section) async throws -> [RecordingMoment] {
        guard let media = evidence.media else { return [] }
        // Where each one shows in this section. A picture that came back was taken the first time, which can be in another.
        let taken = Dictionary(pictures.map { ($0.id, $0.at) }, uniquingKeysWith: { first, _ in first })
        var times: [Int: [Double]] = [:]
        for visit in material.visits(in: section) {
            let at = taken[visit.picture] ?? visit.start
            times[visit.picture, default: []].append(at >= visit.start && at <= visit.end ? at : visit.start)
        }
        let ranges = pairs.compactMap { pair -> (start: Double, end: Double)? in
            let firsts = times[pair.first] ?? [], lasts = times[pair.last] ?? []
            // The two showings closest together, in the order asked, with something new to see between them.
            let between = firsts.flatMap { first in lasts.filter { $0 > first }.map { (start: first, end: $0) } }
            // A long stretch is looked at where it ends, at what led to the second picture.
            return between.sorted { $0.end - $0.start < $1.end - $1.start }
                .map { (start: max($0.start, $0.end - Self.lookSeconds), end: $0.end) }
                .first { range in (1...Self.picturesPerLook).contains { isNew(Self.lookTime($0, in: range)) } }
        }.prefix(Self.maximumLooks)
        guard !ranges.isEmpty else { return [] }
        report("Taking a closer look", section, step: 0.3)
        var found: [RecordingMoment] = []
        for range in ranges {
            for step in 1...Self.picturesPerLook {
                try Task.checkCancellation()
                let time = Self.lookTime(step, in: range)
                guard isNew(time) else { continue }
                let id = max(evidence.moments.map(\.id).max() ?? 0, added.map(\.id).max() ?? 0) + 1
                // A folder of its own, whatever the picture is called there.
                let folder = scratch.appendingPathComponent("look-\(id)", isDirectory: true)
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    var moment = try await capture(media, time, folder)
                    // The nearest frame that could be read can be from another part.
                    guard section.owns(moment.at) else { continue }
                    let file = RecordingMoment.fileName(for: id)
                    try FileManager.default.moveItem(at: folder.appendingPathComponent(moment.file), to: scratch.appendingPathComponent(file))
                    moment.id = id
                    moment.file = file
                    moment.reason = .inspected
                    added.append(moment)
                    material.add(moment)
                    found.append(moment)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    log("summary: couldn't look closer at one place: \(type(of: error))")
                }
            }
        }
        return found
    }

    private static func lookTime(_ step: Int, in range: (start: Double, end: Double)) -> Double {
        range.start + (range.end - range.start) * Double(step) / Double(picturesPerLook + 1)
    }

    /// No picture was taken there yet.
    private func isNew(_ time: Double) -> Bool { !material.pictures.contains { abs($0.at - time) < 0.25 } }

    private mutating func merge(_ drafts: [RecordingSummaryDraft], gaps: [MeetingScreen.Span]) async throws -> RecordingSummaryDraft {
        progress(RecordingProgress(stage: .summary, fraction: 0.95, detail: "Putting it together"))
        let reader = RecordingSummaryReader(material)
        do {
            return try await answer(request(prompt.mergeInstructions(), prompt.mergeInput(drafts, gaps: gaps), RecordingSummaryPrompt.mergeSchema)) {
                try reader.merged($0, drafts)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log("summary: putting it together failed: \(type(of: error))")
            return RecordingSummaryReader.sideBySide(drafts)
        }
    }

    // MARK: Asking

    private func request(_ instructions: String, _ input: String, _ schema: Data) -> NotesModelRequest {
        NotesModelRequest(instructions: instructions, input: input, schema: schema, model: settings.model, effort: settings.effort)
    }

    /// Asks, and once more when that fails or the answer can't be read.
    private mutating func answer(_ request: NotesModelRequest, read: (Data) throws -> RecordingSummaryDraft) async throws -> RecordingSummaryDraft {
        do {
            return try await ask(request, read: read)
        } catch where !(error is CancellationError) && !Self.isFinal(error) {
            log("summary: asking again after \(type(of: error))")
            return try await ask(request, read: read)
        }
    }

    /// An answer kept for this very request, or else a new one. It's kept again once it could be read.
    private mutating func ask<Answer>(_ request: NotesModelRequest, read: (Data) throws -> Answer) async throws -> Answer {
        let key = kept == nil ? nil : RecordingSummaryKept.key(request, tool: settings.tool)
        let data = try await ask(request, before: key.flatMap { kept?.answers[$0] })
        if let key { kept?.answers[key] = nil }
        let answer = try read(data)
        if let key {
            // Two runs' worth, so changes between tries don't add up.
            if kept?.answers.count == 32 { kept?.answers = [:] }
            kept?.answers[key] = data
        }
        return answer
    }

    /// One request. Nothing goes out once the person cancelled, and an answer that arrives after that is dropped.
    private mutating func ask(_ request: NotesModelRequest, before: Data?) async throws -> Data {
        try Task.checkCancellation()
        if let stopped { throw stopped }
        var request = request
        request.proceed = { !Task.isCancelled }
        requests += 1
        images += request.images.count
        if let before { return before }
        do {
            let data = try await runner(request)
            try Task.checkCancellation()
            return data
        } catch {
            // A tool stopped by the cancel reports that it failed.
            if Task.isCancelled { throw CancellationError() }
            if Self.isFinal(error) { stopped = error }
            throw error
        }
    }

    /// Asking again can't help until the person does something.
    private static func isFinal(_ error: any Error) -> Bool {
        switch error as? MeetingNotesError {
        case .notInstalled, .signedOut, .codexAddsInstructions, .codexProvider: true
        default: false
        }
    }

    /// `step` is how far into the section it is, 0 to 1.
    private func report(_ detail: String, _ section: Section, step: Double) {
        guard section.of > 1 else { return progress(RecordingProgress(stage: .summary, detail: detail)) }
        let part = "part \(section.number) of \(section.of)"
        progress(RecordingProgress(stage: .summary, fraction: (Double(section.number - 1) + step) / Double(section.of) * 0.95,
                                   detail: detail == "Writing" ? "Writing \(part)" : "\(detail) for \(part)"))
    }
}

extension RecordingSummary {
    /// Follows pictures to the IDs the store gave them.
    mutating func renumber(_ ids: [Int: Int]) {
        for index in keyPoints.indices { keyPoints[index].moment = keyPoints[index].moment.map { ids[$0] ?? $0 } }
        for index in chapters.indices {
            chapters[index].moments = chapters[index].moments.map { ids[$0] ?? $0 }
            for point in chapters[index].points.indices {
                chapters[index].points[point].moment = chapters[index].points[point].moment.map { ids[$0] ?? $0 }
            }
        }
    }
}
