#if os(macOS)
import Foundation

/// What other apps are capturing through ScreenCaptureKit, read from the system log: the window or display you chose
/// to share in a call. macOS has no public way to ask this, but the daemon that runs every capture stream logs what
/// each stream shows, and the capturing app logs when it starts and stops. Reading the log needs an admin account.
public final class ShareLog: @unchecked Sendable {
    private let ownPID: pid_t
    private let lock = NSLock()

    // What the log has said so far, all guarded by `lock`.
    /// What each capture filter shows, by the daemon's pointer for it. Pointers are reused, so the latest init wins.
    private var filters: [String: CapturedSurface] = [:]
    /// Streams the daemon has open, by its pointer for each.
    private var streams: [String: Stream] = [:]
    /// Apps' "start capture" lines not yet matched to a daemon stream.
    private var clientStarts: [ClientStart] = []
    /// Who each capturing process is and which app it works for, from the privacy daemon's checks.
    private var identities: [pid_t: Identity] = [:]
    private var lastAccess: (date: Date, pid: pid_t)?
    /// Apps' start lines in a row that no daemon stream followed: the daemon's lines have stopped matching.
    private var unmatchedStarts = 0
    private var latest = Date.distantPast
    private let dates: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    // The `log` child process, also guarded by `lock`.
    private var started = false
    private var denied = false
    private var process: Process?
    /// Bumped on every launch and stop, so a dead process's late lines and exit are ignored.
    private var generation = 0
    /// Live lines held back while the last few minutes are read, so history and live lines go in in order.
    private var held: [String]?

    /// Only the lines the parser reads: the capture daemon's filters and streams, apps' start and stop lines, and the
    /// privacy daemon's checks made for the capture daemon.
    static let predicate = """
        (process == "replayd" AND subsystem == "com.apple.SkyLight" AND (eventMessage BEGINSWITH "-[SLContentFilter init" \
        OR eventMessage BEGINSWITH "-[SLContentStream ")) \
        OR (senderImagePath ENDSWITH "/ScreenCaptureKit" AND eventMessage CONTAINS "CaptureWithCompletionHandler:]") \
        OR (process == "tccd" AND eventMessage BEGINSWITH "AUTHREQ_ATTRIBUTION" AND eventMessage CONTAINS "identifier=com.apple.replayd,")
        """
    /// A stream open for less than this is the share picker's probe, not the share.
    static let minimumLife: TimeInterval = 1
    /// An app's start line and the daemon's stream start come this close together (up to ~65 ms seen).
    static let pairing: TimeInterval = 0.15

    public init(excluding ownPID: pid_t = getpid()) {
        self.ownPID = ownPID
    }

    deinit {
        process?.terminate()
    }

    /// Starts reading the system log live (`/usr/bin/log stream` with a tight predicate, as a child process), after
    /// catching up on the last few minutes (`OSLogStore.local()` or `log show`) so a share already running is known.
    public func start() {
        let first = lock.withLock {
            guard !started else { return false }
            started = true
            denied = false
            return true
        }
        if first { launch() }
    }

    public func stop() {
        let running = lock.withLock {
            started = false
            dropReader()
            defer { process = nil }
            return process
        }
        running?.terminate()
    }

    /// Marks it started without launching `log`, for tests that feed it lines through `ingest`.
    func startWithoutReading() {
        lock.withLock { started = true; denied = false }
    }

    /// What the app with `pid` (or, failing that, `bundleID`) is capturing right now: a stream started for it that has
    /// stayed open over about a second. Nil when it isn't capturing, or when the log isn't being read (`available`).
    public func surface(capturedBy pid: pid_t, bundleID: String?) -> CapturedSurface? {
        surface(capturedBy: pid, bundleID: bundleID, at: Date())
    }

    /// False when the log can't be read (no admin rights, or the lines stopped matching), so own-share capture is off.
    public var available: Bool {
        lock.withLock { reading }
    }

    /// Started, allowed, and its lines still match. Guarded by `lock`.
    private var reading: Bool { started && !denied && unmatchedStarts < 3 }

    func surface(capturedBy pid: pid_t, bundleID: String?, at now: Date) -> CapturedSurface? {
        lock.withLock {
            guard reading else { return nil }
            let live = streams.values.compactMap { stream -> (Stream, pid_t)? in
                guard let start = stream.started, let owner = stream.client ?? stream.fallback, !isOwn(owner),
                      stream.switched || now.timeIntervalSince(start) >= Self.minimumLife else { return nil }
                return (stream, owner)
            }
            var matches = live.filter { $0.1 == pid || identities[$0.1]?.responsiblePID == pid }
            if matches.isEmpty, let bundleID {
                matches = live.filter { identities[$0.1]?.bundleID == bundleID || identities[$0.1]?.responsibleBundleID == bundleID }
            }
            return matches.max { $0.0.started! < $1.0.started! }?.0.surface
        }
    }

    // MARK: Reading lines

    /// Takes one line of `log … --style compact` output.
    func ingest(_ line: String) {
        lock.withLock { read(line) }
    }

    private func read(_ line: String) {
        // "2026-11-29 14:17:54.314 Df replayd[83115:15626db] [com.apple.SkyLight:default] -[SLContentStream start:]: …"
        guard line.count > 24, let date = dates.date(from: String(line.prefix(23))) else { return }
        var rest = line.dropFirst(24).drop { $0 != " " }.drop { $0 == " " }
        guard let open = rest.firstIndex(of: "["), let colon = rest[open...].firstIndex(of: ":"),
              let pid = pid_t(rest[rest.index(after: open)..<colon]), let close = rest[colon...].firstIndex(of: "]") else { return }
        let name = rest[..<open]
        rest = rest[rest.index(after: close)...]
        latest = max(latest, date)

        if name == "replayd" {
            guard let pointer = Self.token(after: "self = ", in: rest) else { return }
            if rest.contains("-[SLContentFilter initWithDesktopIndependentWindow:]") {
                if let id = Self.hex(after: "windowID = ", in: rest) { filters[pointer] = .window(id) }
            } else if rest.contains("-[SLContentFilter initWithDisplay:") {
                if let id = Self.hex(after: "displayID = ", in: rest) { filters[pointer] = .display(id) }
            } else if rest.contains("-[SLContentStream initWithFilter:") {
                if let filter = Self.token(after: "filter = ", in: rest), let surface = filters[filter] {
                    streams[pointer] = Stream(surface: surface)
                }
            } else if rest.contains("-[SLContentStream start:]") {
                streams[pointer]?.started = date
                if let access = lastAccess, date.timeIntervalSince(access.date) < 1 { streams[pointer]?.fallback = access.pid }
            } else if rest.contains("-[SLContentStream stop:]") || rest.contains("-[SLContentStream dealloc]") {
                streams[pointer] = nil
            }
        } else if name == "tccd" {
            // The privacy daemon checking the capture daemon's access for an app; a helper process names its app too.
            guard let accessing = Self.process("accessing", in: rest) else { return }
            let responsible = Self.process("responsible", in: rest)
            identities[accessing.pid] = Identity(bundleID: accessing.bundleID, responsiblePID: responsible?.pid,
                                                 responsibleBundleID: responsible?.bundleID)
            lastAccess = (date, accessing.pid)
        } else if rest.contains("-[SCStream startCaptureWithCompletionHandler:]") {
            guard let pointer = Self.token(after: " 0x", in: rest) else { return }
            clientStarts.append(ClientStart(date: date, pid: pid, pointer: pointer))
        } else if rest.contains("-[SCStream stopCaptureWithCompletionHandler:]") {
            // The app's stop can come well before the daemon's (1.4 s seen), so it ends the stream at once.
            guard let pointer = Self.token(after: " 0x", in: rest) else { return }
            clientStarts.removeAll { $0.pid == pid && $0.pointer == pointer }
            for (key, stream) in streams where stream.client == pid && stream.clientPointer == pointer { streams[key] = nil }
        }
        pair()
    }

    /// Matches daemon streams that have started with the app start line nearest them in time.
    private func pair() {
        for (key, stream) in streams where stream.client == nil {
            guard let start = stream.started,
                  let index = clientStarts.indices.filter({ abs(clientStarts[$0].date.timeIntervalSince(start)) <= Self.pairing })
                    .min(by: { abs(clientStarts[$0].date.timeIntervalSince(start)) < abs(clientStarts[$1].date.timeIntervalSince(start)) })
            else { continue }
            let client = clientStarts.remove(at: index)
            unmatchedStarts = 0
            if isOwn(client.pid) {
                // gob.lin's own capture: never anyone's share.
                streams[key] = nil
                continue
            }
            // A stream that replaces one the app has kept open a while is a switch of what's shared, so it counts at once.
            let switched = streams.values.contains {
                $0.client == client.pid && $0.started.map { start.timeIntervalSince($0) >= Self.minimumLife } == true
            }
            streams[key]?.client = client.pid
            streams[key]?.clientPointer = client.pointer
            streams[key]?.switched = switched
        }
        let stale = clientStarts.filter { latest.timeIntervalSince($0.date) > 2 }
        if !stale.isEmpty {
            unmatchedStarts += stale.count
            clientStarts.removeAll { latest.timeIntervalSince($0.date) > 2 }
        }
    }

    private func isOwn(_ pid: pid_t) -> Bool { pid == ownPID || identities[pid]?.responsiblePID == ownPID }

    /// Forgets the current process: its late lines and history are ignored, and what it said is cleared.
    private func dropReader() {
        generation += 1
        held = nil
        reset()
    }

    private func reset() {
        filters = [:]
        streams = [:]
        clientStarts = []
        identities = [:]
        lastAccess = nil
        unmatchedStarts = 0
        latest = .distantPast
    }

    // MARK: The log process

    /// Starts `log stream`, then reads the last few minutes with `log show` while holding live lines back. State is
    /// rebuilt from scratch on each launch, so a restart after the process dies loses nothing.
    private func launch() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = ["stream", "--style", "compact", "--predicate", Self.predicate]
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        let generation: Int = lock.withLock {
            guard started else { return -1 }
            self.generation += 1
            reset()
            held = []
            self.process = process
            return self.generation
        }
        guard generation >= 0 else { return }

        let buffer = LockedData()
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { handle.readabilityHandler = nil; return }
            let lines = buffer.appendLines(chunk).map { String(decoding: $0, as: UTF8.self) }
            self?.received(lines, generation: generation)
        }
        // A healthy `log stream` writes nothing here; anything (such as "must be admin") means it can't read the log.
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { handle.readabilityHandler = nil; return }
            self?.refused(generation: generation)
        }
        let launched = Date()
        process.terminationHandler = { [weak self] process in
            self?.ended(status: process.terminationStatus, after: Date().timeIntervalSince(launched), generation: generation)
        }
        do { try process.run() } catch {
            refused(generation: generation)
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let history = Self.history()
            self?.caughtUp(history, generation: generation)
        }
    }

    private func received(_ lines: [String], generation: Int) {
        lock.withLock {
            guard generation == self.generation else { return }
            if held != nil { held!.append(contentsOf: lines) } else { lines.forEach(read) }
        }
    }

    private func caughtUp(_ history: [String], generation: Int) {
        lock.withLock {
            guard generation == self.generation, let live = held else { return }
            // History runs up to when it was read, past the first live line, so it's cut there.
            let cutoff = live.lazy.compactMap { self.dates.date(from: String($0.prefix(23))) }.first ?? .distantFuture
            for line in history {
                guard let date = dates.date(from: String(line.prefix(23))), date < cutoff else { continue }
                read(line)
            }
            held = nil
            live.forEach(read)
        }
    }

    /// The log can't be read. What it said is dropped, so a share seen before can't stay live with nobody watching.
    func refused(generation: Int) {
        let process = lock.withLock {
            guard generation == self.generation else { return nil as Process? }
            denied = true
            dropReader()
            defer { self.process = nil }
            return self.process
        }
        process?.terminate()
    }

    /// The process died: restarted quietly, unless it failed straight away, which means it can't read the log at all.
    /// Either way what it said is dropped (a restart rebuilds it from the last few minutes), and its late lines ignored.
    private func ended(status: Int32, after life: TimeInterval, generation: Int) {
        let restart = lock.withLock {
            guard generation == self.generation, started else { return false }
            process = nil
            dropReader()
            if status != 0 && life < 5 {
                denied = true
                return false
            }
            return true
        }
        guard restart else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [weak self] in self?.launch() }
    }

    /// The last ten minutes of matching lines, so a share that was already running when this started is known.
    private static func history() -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = ["show", "--last", "10m", "--style", "compact", "--predicate", predicate]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    // MARK: Pieces of a line

    /// The text after `marker`, up to the next space, comma or brace.
    private static func token(after marker: String, in text: Substring) -> String? {
        guard let range = text.range(of: marker) else { return nil }
        let value = text[range.upperBound...].prefix { !" ,}".contains($0) }
        return value.isEmpty ? nil : String(value)
    }

    private static func hex(after marker: String, in text: Substring) -> UInt32? {
        guard let value = token(after: marker, in: text), value.hasPrefix("0x") else { return nil }
        return UInt32(value.dropFirst(2), radix: 16)
    }

    /// "accessing={TCCDProcess: identifier=company.example, pid=55872, …}" → ("company.example", 55872).
    private static func process(_ role: String, in text: Substring) -> (bundleID: String, pid: pid_t)? {
        guard let range = text.range(of: role + "={") else { return nil }
        let block = text[range.upperBound...].prefix { $0 != "}" }
        guard let bundleID = token(after: "identifier=", in: block),
              let pid = token(after: " pid=", in: block).flatMap({ pid_t($0) }) else { return nil }
        return (bundleID, pid)
    }

    private struct Stream {
        var surface: CapturedSurface
        var started: Date?
        /// The app that started it, by its own start line.
        var client: pid_t?
        /// The app's own pointer for the stream, which its stop line names.
        var clientPointer: String?
        /// The app the privacy daemon last checked just before it started, for a stream no start line claims.
        var fallback: pid_t?
        var switched = false
    }

    private struct ClientStart {
        var date: Date
        var pid: pid_t
        var pointer: String
    }

    private struct Identity {
        var bundleID: String
        var responsiblePID: pid_t?
        var responsibleBundleID: String?
    }
}
#endif
