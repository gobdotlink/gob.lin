import Foundation
import GoblinEngines
import GoblinMeetings
import os

/// The speech model recordings use: Parakeet, or one of the two Cohere Transcribe models once the person has chosen it,
/// it's on this Mac and it has shown that it works here. Dictation can use Nano too, by a choice of its own, and shares its files.
@MainActor
final class RecordingSpeechModel: ObservableObject {
    enum Choice: String, CaseIterable, Identifiable {
        case parakeet, nano = "cohere-nano", cohere
        var id: Self { self }
        var name: String {
            switch self {
            case .parakeet: SpeechModelCatalog.parakeet.name
            case .nano: "Cohere Transcribe 2.0 Nano"
            case .cohere: "Cohere Transcribe 2.0"
            }
        }
    }

    /// How far a model is.
    enum State: Equatable {
        /// It can't run here; why, as a sentence.
        case unavailable(String)
        /// Nothing is here, or part of a download that goes on from there.
        case notInstalled
        case downloading(Double)
        /// The files are checked, macOS compiles what it needs and the model transcribes a clip, once.
        case preparing
        case ready
        case failed(String)
    }

    struct Model: Equatable {
        fileprivate(set) var state: State = .notInstalled
        /// What's on disk of it while it isn't ready, such as part of a download; 0 when nothing is.
        fileprivate(set) var keptBytes: Int64 = 0
        fileprivate(set) var reusableBytes: Int64 = 0
        let downloadBytes: Int64
        let languages: [String]
        fileprivate let headroom: Int64
        /// Free space it needs to finish: what's left to download, and room for what macOS compiles.
        var roomNeeded: Int64 { max(0, downloadBytes - reusableBytes) + headroom }
    }

    /// What the next transcript uses. It stays while another one is fetched and checked.
    @Published private(set) var active = Choice.parakeet {
        didSet {
            if active != .cohere { repair?.cancel() }
            if !isPreview { defaults.set(active.rawValue, forKey: Self.choiceKey) }
        }
    }
    /// The one being fetched or checked, which takes over once it's ready. One at a time.
    @Published private(set) var pending: Choice?
    @Published private var models: [Choice: Model]
    subscript(_ choice: Choice) -> Model { models[choice]! }
    /// Counts what was fetched or deleted, since a model can look the same before its files go and after.
    @Published private(set) var changes = 0
    static let choiceKey = "recordings.speechModel"

    /// A transcript is being made with one of them, so their files stay until that ends. Set by the recordings controller.
    var isTranscribing: @MainActor () -> Bool = { false }
    /// Dictation uses Nano or is changing to it, so its files stay. Set by the recordings controller.
    var dictationUsesNano: @MainActor () -> Bool = { false }
    /// Returns once no dictation runs and no meeting records. Set by the recordings controller.
    var whenQuiet: @MainActor () async throws -> Void = {}

    /// Where a model that isn't Parakeet is kept, and the program that runs it.
    private struct Place {
        let identifier: String
        let root: URL
        let helperURL: URL
        var helper: URL? { FileManager.default.isExecutableFile(atPath: helperURL.path) ? helperURL : nil }
        let parts: [PinnedModelFiles]
        let neural: URL?
        let model: URL
        let record: URL
        var isDownloaded: Bool { parts.allSatisfy(\.isDownloaded) }
    }

    private let caches: URL
    private let defaults: UserDefaults
    private var places: [Choice: Place]
    /// The first Nano that gob.lin offered was twice the size and no more accurate. One that's here is used until the smaller one is
    /// too, which nobody has to download again for: it comes with choosing Nano for dictation.
    private let smallNano: Place
    /// When the copy was made that has been tried. One that dictation downloads again gets another try.
    private var triedSmallNano: Date?
    private let logger = Logger(subsystem: "app.goblin.dictation", category: "recordings")
    /// Getting a model, or deleting it. Each waits for the one before on the same model, so two never touch the same files.
    private var work: [Choice: Task<Void, Never>] = [:]
    private var isPreview = false
    /// Counts transcripts as they begin, whichever model makes them. One is made at a time, so the next one beginning
    /// means the last is over, even with so many waiting that `isTranscribing` never looks false.
    private var begun = 0
    /// Transcripts asking which model they get. Its files stay for them too.
    private var asking = 0
    /// Has macOS compile the Neural Engine's part again.
    private var repair: Task<Void, Never>?
    /// The free space that takes: below 11 GiB macOS starts to delete such copies again, and making one takes 4 GB for a while.
    private static let repairRoom: Int64 = 16_000_000_000
    /// What macOS could still delete doesn't count: it looks at what's free, too.
    private let freeSpace: () -> Int64?
    private enum CompiledCopy { case expected, missing, madeAgain, givenUp }
    /// A missing copy is made again once there's room, and another time only after the Neural Engine was used: on a disk
    /// that stays full, macOS deletes it each time. After that the GPU does all the work until gob.lin starts again.
    private var compiledCopy = CompiledCopy.expected
    /// Only one program at a time compiles, and none for nothing.
    var offersNeuralEngine: Bool { !isRepairing && (compiledCopy == .expected || compiledCopy == .madeAgain) }
    var isRepairing: Bool { repair != nil }

    /// What `prepare` found, for one version of macOS: another one compiles the files again.
    private struct Record: Codable {
        let system: String
        let prepared: CohereTranscriber.Prepared
    }
    private var records: [Choice: Record] = [:]
    private static let system = ProcessInfo.processInfo.operatingSystemVersionString
    /// The compiled copy is about 1.7 GB, but free space was seen to fall by 4 GB while it was made.
    private static let compiling: Int64 = 4_000_000_000

    init(defaults: UserDefaults, servicesEnabled: Bool, root: URL = SpeechRuntimeFactory.modelRoot,
         helpers: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true), chip: String = RecordingSpeechModel.chip,
         caches: URL = .cachesDirectory, freeSpace: @escaping () -> Int64? = {
             (try? URL.cachesDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).map(Int64.init)
         }) {
        self.caches = caches
        self.defaults = defaults
        self.freeSpace = freeSpace
        let encoder = Self.encoder(for: chip)
        func place(_ identifier: String, manifest: String? = nil, model: String = "model", record: String = "prepared.json", helper: String,
                   encoder: (folder: String, manifest: String)? = nil) -> Place {
            let root = root.appendingPathComponent(identifier, isDirectory: true), helper = helpers.appendingPathComponent(helper)
            return Place(identifier: identifier, root: root, helperURL: helper,
                         parts: [manifest ?? identifier, encoder?.manifest].compactMap { $0 }.map { PinnedModelFiles(manifestID: $0, directory: root) },
                         neural: encoder.map { root.appendingPathComponent($0.folder, isDirectory: true) },
                         model: root.appendingPathComponent(model, isDirectory: true), record: root.appendingPathComponent(record))
        }
        let nano = SpeechModelCatalog.cohereNano, program = "goblin-transcriber-nano"
        smallNano = place(nano.id, model: SpeechModelCatalog.cohereNanoWeights, record: "prepared-q8q4.json", helper: program)
        let firstNano = place(nano.id, manifest: "cohere-transcribe-2-nano-fp16", helper: program)
        let keepsFirst = !(smallNano.isDownloaded && Self.record(smallNano) != nil) && firstNano.isDownloaded && Self.record(firstNano) != nil
        places = [.nano: keepsFirst ? firstNano : smallNano,
                  .cohere: place("cohere-transcribe-2", helper: "goblin-transcriber", encoder: encoder)]
        models = places.mapValues(Self.model)
        models[.parakeet] = Model(state: .ready, downloadBytes: 0, languages: [], headroom: 0)
        guard servicesEnabled else { return }
        for (choice, place) in places {
            if place.helper == nil {
                models[choice]?.state = .unavailable("This build of gob.lin doesn't include it.")
            } else if place.isDownloaded, let record = Self.record(place) {
                records[choice] = record
                models[choice]?.state = .ready
            }
            measure(choice)
        }
        // One that was never finished, or deleted by hand, isn't used: a big download starts only when someone asks for it.
        if let saved = defaults.string(forKey: Self.choiceKey).flatMap(Choice.init), self[saved].state == .ready { active = saved }
    }

    private static func model(_ place: Place) -> Model {
        Model(downloadBytes: place.parts.reduce(0) { $0 + $1.downloadBytes }, languages: place.parts[0].languages,
              headroom: place.neural == nil ? 500_000_000 : compiling)
    }

    private static func record(_ place: Place) -> Record? {
        (try? Data(contentsOf: place.record)).flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
    }

    /// Looks again at what's on disk: dictation may have fetched Nano, or deleted it to download it again.
    func refresh() {
        guard !isPreview, pending != .nano else { return }
        takeBackNano()
        if isNanoGone, !dictationUsesNano() { forgetNano() } else { measure(.nano) }
    }

    /// gob.lin was opened while Nano's files were away for dictation to download them again. The choice was kept, so once they're
    /// here it counts again.
    private func takeBackNano() {
        guard active == .parakeet, pending == nil, self[.nano].state == .notInstalled, defaults.string(forKey: Self.choiceKey) == Choice.nano.rawValue,
              let place = places[.nano], place.isDownloaded, let record = Self.record(place) else { return }
        records[.nano] = record
        models[.nano]?.state = .ready
        active = .nano
    }

    private func measure(_ choice: Choice) {
        guard let place = places[choice] else { return }
        let installed = self[choice].state == .ready
        models[choice]?.keptBytes = installed ? 0 : Self.bytes(in: place.root)
        models[choice]?.reusableBytes = installed ? 0 : place.parts.reduce(0) { $0 + $1.reusableBytes }
    }

    private static func bytes(in folder: URL) -> Int64 {
        FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey])?.reduce(0) {
            $0 + Int64((try? ($1 as? URL)?.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        } ?? 0
    }

    /// The files for this chip's Neural Engine. From the M4 on it takes smaller numbers. Apple's compiler for an M6 can
    /// fill the disk, and nobody has tried a chip that isn't here, so those leave all the work to the GPU.
    static func encoder(for chip: String) -> (folder: String, manifest: String)? {
        let family = chip.split(separator: " ").prefix(2).joined(separator: " ")
        if ["Apple M1", "Apple M2", "Apple M3"].contains(family) { return ("encoder-fp16", "cohere-transcribe-2-neural-fp16") }
        return ["Apple M4", "Apple M5"].contains(family) ? ("encoder", "cohere-transcribe-2-neural") : nil
    }

    static var chip: String {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0) == 0 else { return "" }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    // MARK: Choosing

    /// One that's ready is used from the next transcript on. Another is fetched and checked first, and what was in use
    /// goes on until then. Choosing it again after a failure tries again.
    func choose(_ choice: Choice) {
        guard !isPreview, choice != pending else { return }
        cancel()
        if choice != .cohere { repair?.cancel() }
        switch self[choice].state {
        case .ready: active = choice
        case .notInstalled, .failed:
            // If the first Nano failed, the smaller one may be here by now.
            if smallNano.isDownloaded { forgetFirstNano(choice) }
            pending = choice
            models[choice]?.state = .downloading(0)
            start(choice) { [weak self] in try await self?.install(choice) }
        case .unavailable, .downloading, .preparing: break
        }
    }

    /// Where nobody has chosen, recordings start with Nano too once dictation has it, unless this Mac has a language that only
    /// Parakeet knows. Nothing is downloaded for that, and Parakeet stays if Nano doesn't work here.
    func startWithNano(languages: [String] = Locale.preferredLanguages) {
        guard !isPreview, defaults.string(forKey: Self.choiceKey) == nil, pending == nil, smallNano.isDownloaded,
              [.ready, .notInstalled].contains(self[.nano].state),
              SpeechModelCatalog.firstModel(languages: languages, runsNano: smallNano.helper != nil) == SpeechModelCatalog.cohereNano else { return }
        choose(.nano)
    }

    /// Stops getting one. What has come stays, and the next try goes on from there.
    func cancel() {
        guard !isPreview, let choice = pending else { return }
        work[choice]?.cancel()
        models[choice]?.state = .notInstalled
        pending = nil
    }

    /// Deletes a model's files, those of an unfinished download too.
    func remove(_ choice: Choice) {
        guard !isPreview, let place = places[choice] else { return }
        let couldBeInUse = self[choice].state == .ready, isFirst = choice == .nano && !sharesNano
        if pending == choice { cancel() }
        if active == choice { active = .parakeet }
        if case .unavailable = self[choice].state {} else { models[choice]?.state = .notInstalled }
        records[choice] = nil
        // First, so a quit before the rest is gone doesn't bring it back.
        try? FileManager.default.removeItem(at: place.record)
        let caches = caches
        let repair = place.neural == nil ? nil : repair
        repair?.cancel()
        start(choice) { [weak self] in
            await repair?.value
            if couldBeInUse { try await self?.transcriptEnds() }
            // Someone may have chosen it for dictation meanwhile, or have the smaller one beside the first. What only recordings had
            // goes all the same.
            let shared = choice == .nano && (isFirst || self?.dictationUsesNano() == true)
            try await Task.detached {
                for old in shared ? Self.firstNano(in: place.root) : [place.root] where FileManager.default.fileExists(atPath: old.path) {
                    try FileManager.default.removeItem(at: old)
                }
                try? FileManager.default.removeItem(at: CohereTranscriber.cache(of: place.helperURL, in: caches))
            }.value
            self?.forgetFirstNano(choice)
        }
    }

    /// What the first Nano had in the folder that the smaller one is in too.
    private nonisolated static func firstNano(in root: URL) -> [URL] { ["prepared.json", "model"].map { root.appendingPathComponent($0) } }

    /// The next download is of the smaller one.
    private func forgetFirstNano(_ choice: Choice) {
        guard choice == .nano, !sharesNano else { return }
        let state = self[.nano].state
        places[.nano] = smallNano
        models[.nano] = Self.model(smallNano)
        models[.nano]?.state = state
    }

    /// It was ready, and its files are gone: dictation is downloading them again or was stopped doing that, or somebody deleted them.
    var isNanoGone: Bool { !isPreview && self[.nano].state == .ready && places[.nano]?.isDownloaded == false }

    /// Nano's files here are the ones dictation uses, not the first one's, which only recordings had.
    var sharesNano: Bool { places[.nano]?.record == smallNano.record }

    private func forgetNano() {
        if active == .nano { active = .parakeet }
        models[.nano]?.state = .notInstalled
        forgetFirstNano(.nano)
        measure(.nano)
    }

    /// Takes the smaller Nano once dictation has fetched it, and deletes the first one. If it doesn't work here, the first one stays.
    private func takeSmallNano() async throws {
        guard let first = places[.nano], first.record != smallNano.record, smallNano.isDownloaded else { return }
        let made = try? FileManager.default.attributesOfItem(atPath: smallNano.model.path)[.creationDate] as? Date
        guard let made, made != triedSmallNano else { return }
        triedSmallNano = made
        do {
            // Its files are here at the right sizes. This checks what's in them.
            try await fetch(smallNano)
            try await prepare(.nano, smallNano)
        } catch {
            if Task.isCancelled { triedSmallNano = nil }
            try Task.checkCancellation()
            logger.error("The smaller Nano wasn't taken: \("\(error)", privacy: .private)")
            return
        }
        guard self[.nano].state == .ready, FileManager.default.fileExists(atPath: smallNano.record.path) else { return }
        forgetFirstNano(.nano)
        for old in Self.firstNano(in: first.root) { try? FileManager.default.removeItem(at: old) }
        measure(.nano)
    }

    /// Captures show the page in a state without getting there.
    func usePreview(active: Choice = .parakeet, pending: Choice? = nil, states: [Choice: State] = [:], keptBytes: [Choice: Int64] = [:]) {
        isPreview = true
        (self.active, self.pending) = (active, pending)
        for choice in places.keys {
            models[choice]?.state = states[choice] ?? .notInstalled
            models[choice]?.keptBytes = keptBytes[choice] ?? 0
            models[choice]?.reusableBytes = keptBytes[choice] ?? 0
        }
    }

    /// Stops for a quit.
    func shutdown() async {
        let running = Array(work.values) + [repair].compactMap { $0 }
        for task in running { task.cancel() }
        for task in running { await task.value }
    }

    private func start(_ choice: Choice, _ body: @escaping @MainActor () async throws -> Void) {
        let before = work[choice]
        work[choice] = Task {
            await before?.value
            guard !Task.isCancelled else { return }
            defer { measure(choice); changes += 1 }
            do { try await body() } catch {
                // Whoever cancelled has said what comes next.
                guard !Task.isCancelled else { return }
                logger.error("\(choice.name, privacy: .public): \("\(error)", privacy: .private)")
                if pending == choice { pending = nil }
                models[choice]?.state = .failed(sentence(for: error, choice))
            }
        }
    }

    private func sentence(for error: any Error, _ choice: Choice) -> String {
        switch error {
        case is NoRoom, is FilesGone: error.localizedDescription
        case is CohereTranscriber.Failure: "It didn't work on this Mac, so recordings use the model marked Current."
        case SpeechModelStoreError.invalidCache where choice == .nano && sharesNano && dictationUsesNano():
            "A file that dictation uses too was damaged. Choose another model for dictation, delete this download, then try again."
        case SpeechModelStoreError.invalidCache: "A file was damaged. Delete the download, then try again."
        case let error as CocoaError where error.code == .fileWriteOutOfSpace: "This Mac ran out of space. What's downloaded so far is kept."
        default: "The download stopped. Check your connection and try again. What's here so far is kept."
        }
    }

    /// Waits for the transcript being made now, not for those after it.
    private func transcriptEnds() async throws {
        let before = begun
        while isTranscribing() || asking > 0, begun == before { try await Task.sleep(for: .milliseconds(500)) }
    }

    // MARK: Getting it

    private struct NoRoom: LocalizedError {
        let needed: Int64
        var errorDescription: String? {
            "This Mac needs \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) of free space for it. Make some room, then try again."
        }
    }

    private func install(_ choice: Choice) async throws {
        guard let place = places[choice] else { return }
        measure(choice)
        try checkRoom(self[choice].roomNeeded)
        try await fetch(place) { [weak self] fraction in
            guard let self, case .downloading(let before) = self[choice].state, abs(fraction - before) >= 0.005 || fraction == 1 else { return }
            models[choice]?.state = .downloading(fraction)
        }
        try Task.checkCancellation()
        models[choice]?.state = .preparing
        try await transcriptEnds()
        try await prepare(choice, place)
        try Task.checkCancellation()
        models[choice]?.state = .ready
        (active, pending) = (choice, nil)
        // One may be left that was downloaded and never used.
        if choice == .nano, sharesNano { for old in Self.firstNano(in: place.root) { try? FileManager.default.removeItem(at: old) } }
    }

    /// Gets what isn't here and checks every file that is. `progress` hears how much of all of it is there.
    private func fetch(_ place: Place, progress: @escaping @MainActor (Double) -> Void = { _ in }) async throws {
        let total = Double(place.parts.reduce(0) { $0 + $1.downloadBytes })
        var before = 0.0
        for part in place.parts {
            let size = Double(part.downloadBytes), start = before
            // These files are only this model's, so nobody else is waiting for what a cancel stops.
            _ = try await withTaskCancellationHandler {
                try await part.ensureAvailable { update in
                    guard update.phase == .downloading, let fraction = update.fractionCompleted else { return }
                    Task { @MainActor in progress((start + fraction * size) / total) }
                }
            } onCancel: { Task { await part.stop() } }
            before += size
        }
    }

    /// It times this Mac's GPU, so it waits until nothing else needs that.
    private func prepare(_ choice: Choice, _ place: Place) async throws {
        guard let helper = place.helper else { throw CocoaError(.fileNoSuchFile) }
        repair?.cancel()
        await repair?.value
        try await whenQuiet()
        let record = Record(system: Self.system, prepared: try await CohereTranscriber(identifier: place.identifier, executable: helper, model: place.model, neural: place.neural, caches: caches).prepare())
        // It read them before dictation began to download them again.
        guard place.isDownloaded else { throw FilesGone() }
        // Deleted meanwhile, it has nothing to remember.
        guard [.preparing, .ready].contains(self[choice].state) else { return }
        try JSONEncoder().encode(record).write(to: place.record, options: .atomic)
        records[choice] = record
        if place.neural != nil { compiledCopy = .expected }
    }

    private func checkRoom(_ needed: Int64) throws {
        guard let folder = places[.cohere]?.root.deletingLastPathComponent().deletingLastPathComponent(),
              let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage else { return }
        guard free >= needed else { throw NoRoom(needed: needed) }
    }

    // MARK: Using it

    /// What the next transcript is made with; nil while that's Parakeet. After an update of macOS it's prepared again first.
    /// Every transcript asks as it begins.
    func transcriber() async throws -> CohereTranscriber? {
        begun += 1
        asking += 1
        defer { asking -= 1 }
        // The check goes between two recordings, and this one then has the model someone just chose. Counting on lets a
        // check that starts over meanwhile go ahead too.
        while let pending, self[pending].state == .preparing {
            try await Task.sleep(for: .milliseconds(500))
            begun += 1
        }
        takeBackNano()
        let choice = active
        if choice == .nano { try await takeSmallNano() }
        guard let place = places[choice], let helper = place.helper else { return nil }
        if choice == .nano, isNanoGone {
            // Dictation is downloading them again, so the ones after this get Nano again.
            if dictationUsesNano() { return nil }
            forgetNano()
            return nil
        }
        do {
            // Fetching gigabytes again is for the person to ask for.
            guard place.isDownloaded else { throw FilesGone() }
            try await fetch(place)
            if self[choice].state == .ready, records[choice]?.system != Self.system { try await prepare(choice, place) }
            // Deleted meanwhile: this one is made with what's in use now.
            guard self[choice].state == .ready, let prepared = records[choice]?.prepared else { return try await transcriber() }
            var transcriber = CohereTranscriber(identifier: place.identifier, executable: helper, model: place.model,
                                                neural: prepared.usesNeuralEngine ? place.neural : nil, settings: prepared.settings, caches: caches)
            guard transcriber.usesNeuralEngine else { return transcriber }
            repairCopy(transcriber)
            guard offersNeuralEngine else { return transcriber.onGPUAlone }
            transcriber.onEnd = { [weak self, transcriber] used, compiling in
                Task { @MainActor in self?.ended(transcriber, used: used, compiling: compiling) }
            }
            return transcriber
        } catch {
            try Task.checkCancellation()
            guard self[choice].state == .ready else { return try await transcriber() }
            // Dictation began to download them again meanwhile.
            if choice == .nano, isNanoGone, dictationUsesNano() { return nil }
            logger.error("\(choice.name, privacy: .public): \("\(error)", privacy: .private)")
            records[choice] = nil
            try? FileManager.default.removeItem(at: place.record)
            if active == choice { active = .parakeet }
            models[choice]?.state = .failed(sentence(for: error, choice))
            measure(choice)
            throw CannotUse()
        }
    }

    /// macOS deletes what it compiled for the Neural Engine when the disk fills up. The next recording asks for it again,
    /// but is done on the GPU first, and the compiling ends with it. So once nothing else is going on, a program that does
    /// only that sees it through. Recordings go on meanwhile, on the GPU.
    func ended(_ transcriber: CohereTranscriber, used: Bool, compiling: Bool) {
        if used { compiledCopy = .expected }
        guard compiling, !isRepairing, active == .cohere else { return }
        compiledCopy = compiledCopy == .expected ? .missing : .givenUp
        repairCopy(transcriber)
    }

    /// Asked after a recording that missed the copy, and before each one while it's missing.
    func repairCopy(_ transcriber: CohereTranscriber) {
        func hasRoom() -> Bool { freeSpace().map { $0 >= Self.repairRoom } ?? false }
        guard compiledCopy == .missing, !isRepairing, active == .cohere, pending == nil, hasRoom() else { return }
        repair = Task {
            defer { repair = nil }
            do {
                repeat {
                    while isTranscribing() || asking > 0 { try await Task.sleep(for: .milliseconds(500)) }
                    try await whenQuiet()
                } while isTranscribing() || asking > 0
                try Task.checkCancellation()
                guard hasRoom() else { return }
                compiledCopy = .madeAgain
                try await transcriber.restore()
                logger.info("macOS has compiled the Neural Engine's part again")
            } catch {
                // Stopped for a quit, a delete or another model, it hasn't failed.
                compiledCopy = Task.isCancelled ? .missing : .givenUp
                logger.error("The Neural Engine's part wasn't compiled again: \("\(error)", privacy: .private)")
            }
        }
    }

    private struct FilesGone: LocalizedError {
        var errorDescription: String? { "Some of its files are gone. Try again to download them." }
    }

    private struct CannotUse: LocalizedError {
        var errorDescription: String? { "Cohere Transcribe couldn't start; Settings › Advanced says why. Until it's fixed, recordings use Parakeet." }
    }
}
