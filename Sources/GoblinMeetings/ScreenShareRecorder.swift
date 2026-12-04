#if os(macOS)
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import VideoToolbox

/// What to watch for shared screens.
public enum ScreenShareTarget: Sendable, Equatable {
    /// The call app's window showing someone else's share: the one window titled `title`, or with no title the app's
    /// only window. Several candidates are never guessed between; it's looked for again. `crop`, in screen points, is
    /// where the share shows in that window (a call page's presentation tile): only that part is kept.
    case callWindow(pid: pid_t, title: String?, crop: CGRect? = nil)
    /// Your own shared browser tab while it's on show: the one window of the browser titled exactly `title`. None or
    /// several such windows is never guessed at; it's looked for again.
    case sharedTab(pid: pid_t, title: String)
    /// Your own share of one window: exactly that window (a `CGWindowID`), even covered or on another Space.
    case window(UInt32)
    /// Your own share of a whole screen: that display (a `CGDirectDisplayID`), gob.lin's own windows left out.
    case display(UInt32)

    /// The same thing to watch, whatever the titles say now: a browser window's title changes with every tab, badge
    /// and "Audio playing", and that mustn't restart anything.
    func watchesSame(as other: ScreenShareTarget?) -> Bool {
        switch (self, other) {
        case (.callWindow(let pid, _, _), .callWindow(let otherPID, _, _)?): pid == otherPID
        default: self == other
        }
    }
}

/// Watches a shared window or screen during a call, keeps the frames that matter (`ShareFrameSelector`) and writes
/// them to the meeting folder: screens/NNN.heic and the screens.json index. Nothing here touches audio recording, and
/// a capture or write problem is reported through `onEvent` and otherwise carries on.
public final class ScreenShareRecorder: @unchecked Sendable {
    /// Frames are looked at about this often while watching, in seconds.
    static let frameInterval: Double = 1
    /// The largest frame, in pixels; bigger windows are scaled down, keeping their shape.
    static let maximumSize = CGSize(width: 2560, height: 1440)
    /// After the watched window is lost or the stream fails, how long before looking again, in seconds.
    static let retryInterval: Double = 2
    /// A span starting within this many seconds of the screen's last one carries it on instead of adding another.
    static let spanJoinGap: Double = 2

    private let directory: URL
    private let source: String
    /// The host clock's reading at the session's start, so frame times land on the session clock like marks do.
    private let hostStart: Double
    private let onKept: @Sendable (MeetingScreen) -> Void
    private let onEvent: @Sendable (String) -> Void

    /// Owns everything about watching: the stream, its samples and the selector.
    private let queue = DispatchQueue(label: "gob.lin.screens", qos: .utility)
    private var selector = ShareFrameSelector<HeldFrame?>()
    private let reader = ScreenSignatureReader()
    private var target: ScreenShareTarget?
    /// Whose share is watched; the selector matches earlier screens only within the same sharer.
    private var sharer: String? {
        get { selector.sharer }
        set { selector.sharer = newValue }
    }
    private var generation = 0
    private var stream: SCStream?
    private var output: StreamOutput?
    /// The call window being watched, kept by its id once found so a new title never moves to another window.
    private var windowID: CGWindowID?
    /// The part of that window the stream keeps (`ScreenShareTarget.callWindow`'s crop, in the window's points), or nil
    /// for all of it.
    private var crop: CGRect?
    /// A shared window that closed: asked for again, it's ignored rather than looked for every second.
    private var goneWindow: UInt32?
    /// Moving the stream to another window: its frames are dropped until the move is done.
    private var switching = false
    /// The last frame's signature, given again for each idle frame: the stream sends those while nothing changes.
    private var lastSignature: ScreenSignature?
    /// A copy of the last frame that wasn't blank, for Mark This and to keep. The stream's own buffers go back to it
    /// as soon as each sample is read.
    private var latest: HeldFrame?
    private var pool: CVPixelBufferPool?
    private var poolSize = (0, 0)
    private var problemReported = false
    /// What the person stopped from the menu bar: it isn't watched again, through any number of pauses, until
    /// something else is asked for.
    private var stoppedTarget: ScreenShareTarget?

    /// Owns the images and the index, so encoding never holds up the stream.
    private let writer = DispatchQueue(label: "gob.lin.screens.writer", qos: .utility)
    private var screens: [MeetingScreen]
    /// The id written for each screen the selector kept, in its order; nil where writing failed.
    private var ids: [Int?] = []
    /// Held for each write to disk, and to close: once `closed` is set (by `stop` or `abandon`) nothing more is written.
    private let writeLock = NSLock()
    private var closed = false

    private let lock = NSLock()
    private var count: Int
    private var stopped = false
    private var capturing = false
    private var keepOnceTasks: [UUID: Task<Void, Never>] = [:]

    public init(directory: URL, sessionStart: Date, source: String,
                onKept: @escaping @Sendable (MeetingScreen) -> Void, onEvent: @escaping @Sendable (String) -> Void) {
        self.directory = directory
        self.source = source
        self.onKept = onKept
        self.onEvent = onEvent
        hostStart = HostClock.now - Date().timeIntervalSince(sessionStart)
        screens = MeetingScreens.load(from: directory)
        count = screens.count
    }

    public var keptCount: Int { lock.withLock { count } }

    /// A stream is running: it started, and hasn't stopped or been lost since. Not while it's starting or retrying.
    public var isCapturing: Bool { lock.withLock { capturing } }

    private var isStopped: Bool { lock.withLock { stopped } }

    private var isClosed: Bool { writeLock.withLock { closed } }

    private var now: Double { max(0, HostClock.now - hostStart) }

    /// Starts watching `target` for `sharer`, switches to a new one, or with nil stops watching. The screen showing
    /// so far is ended first. Cheap to call every second with the same value: nothing restarts, and a call
    /// window's changing title doesn't count as a new target.
    public func watch(_ target: ScreenShareTarget?, sharer: String?) {
        queue.async { [self] in
            guard !isStopped else { return }
            if target == nil ? self.target == nil : target!.watchesSame(as: self.target) {
                let retitled = target != self.target
                self.target = target
                if target == nil { goneWindow = nil }
                // A start under way finishes and then checks the title (below); a retry reads the new title when it runs; a
                // running stream checks it now. Restarting a start on every title change would let a browser's changing
                // badge count hold capture off.
                if retitled, isCapturing { recheck(generation) }
                guard sharer != self.sharer else { return }
                endScreen()
                self.sharer = sharer
                return
            }
            if case .window(let id)? = target, id == goneWindow { return }
            endScreen()
            self.target = target
            self.sharer = sharer
            generation += 1
            windowID = nil
            goneWindow = nil
            problemReported = false
            guard let target else { return stopStream() }
            if let stoppedTarget {
                if target.watchesSame(as: stoppedTarget) { return stopStream() }
                self.stoppedTarget = nil
            }
            // A stream still starting can't be moved: it's started afresh for the new target instead.
            if stream != nil, isCapturing, !switching {
                move(to: target, generation)
            } else {
                stopStream()
                startStream(generation)
            }
        }
    }

    /// Mark This: keeps what's on screen now (`marked` true), right away, even mid-change. Does nothing when not watching.
    public func keepNow() {
        queue.async { [self] in
            guard target != nil, let latest else { return }
            deliver(selector.keepNow(at: now) { latest })
        }
    }

    /// Keeps one frame of `target` right now (marked), whether or not anything is being watched: the manual rescue for
    /// a share that wasn't detected. It's written and indexed like any other screen, always as a new one.
    public func keepOnce(_ target: ScreenShareTarget, sharer: String?) async {
        let id = UUID()
        let task: Task<Void, Never>? = lock.withLock {
            guard !stopped else { return nil }
            let task = Task { await captureOnce(target, sharer: sharer) }
            keepOnceTasks[id] = task
            return task
        }
        await task?.value
        lock.withLock { keepOnceTasks[id] = nil }
    }

    private func captureOnce(_ target: ScreenShareTarget, sharer: String?) async {
        let time = now
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            // Asked for by hand, so a call window whose title went stale (another tab on show) can still be the app's
            // only window. Never a guess between several.
            var found = Self.filter(for: target, in: content, window: nil)
            if found == nil, case .callWindow(let pid, _?, let crop) = target {
                found = Self.filter(for: .callWindow(pid: pid, title: nil, crop: crop), in: content, window: nil)
            }
            guard let found else {
                onEvent("screens: nothing to keep, couldn't tell which window to keep")
                return
            }
            let configuration = Self.configuration(for: found.filter, crop: found.crop)
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
            let image = try await SCScreenshotManager.captureImage(contentFilter: found.filter, configuration: configuration)
            let source = source
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                writer.async { [self] in
                    _ = add(image, span: .init(start: time, end: time), marked: true, sharer: sharer, source: source)
                    done.resume()
                }
            }
        } catch {
            onEvent("screens: couldn't keep the screen: \(error.localizedDescription)")
        }
    }

    /// Ends the screen showing, waits for any `keepOnce` under way, stops the stream and writes screens.json for the last
    /// time. Nothing is written after it returns.
    public func stop() async {
        let pending = lock.withLock {
            stopped = true
            return Array(keepOnceTasks.values)
        }
        for task in pending { await task.value }
        let stopping: SCStream? = await withCheckedContinuation { done in
            queue.async { [self] in
                self.endScreen()
                nonisolated(unsafe) let handOver = self.stream
                self.forgetStream()
                self.target = nil
                self.generation += 1
                done.resume(returning: handOver)
            }
        }
        nonisolated(unsafe) let stoppingStream = stopping
        try? await stoppingStream?.stopCapture()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            writer.async { [self] in
                self.save()
                self.writeLock.withLock { self.closed = true }
                done.resume()
            }
        }
    }

    /// Stops all writing at once, for when `stop` is taking too long: nothing reaches the meeting folder after this
    /// returns (a write under way finishes first), whatever the stream and the writer are still doing.
    public func abandon() {
        lock.withLock { stopped = true }
        writeLock.withLock { closed = true }
    }

    // MARK: - Watching (on `queue`)

    /// Ends the screen showing now: its latest version is written and its span closed.
    private func endScreen() {
        deliver(selector.finish(at: now))
    }

    private func stopStream() {
        if let stream {
            nonisolated(unsafe) let stopping = stream
            Task { try? await stopping.stopCapture() }
        }
        forgetStream()
    }

    private func forgetStream() {
        stream = nil
        output = nil
        crop = nil
        latest = nil
        lastSignature = nil
        switching = false
        lock.withLock { capturing = false }
    }

    private func startStream(_ generation: Int) {
        guard let target else { return }
        let remembered = windowID
        Task { [self] in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let found = Self.filter(for: target, in: content, window: remembered) else { throw NotFound() }
                let output = StreamOutput(recorder: self)
                let stream = SCStream(filter: found.filter, configuration: Self.configuration(for: found.filter, crop: found.crop),
                                      delegate: output)
                try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
                nonisolated(unsafe) let starting = stream
                let window = found.window, crop = found.crop
                // Taken on before it starts, so a stop that comes at once is heard by `lost`.
                let current: Bool = await withCheckedContinuation { done in
                    queue.async { [self] in
                        guard generation == self.generation, self.stream == nil else { return done.resume(returning: false) }
                        self.stream = starting
                        self.output = output
                        windowID = window
                        self.crop = crop
                        done.resume(returning: true)
                    }
                }
                guard current else { return }
                do {
                    try await starting.startCapture()
                } catch {
                    queue.async { [self] in
                        guard output === self.output else { return }
                        forgetStream()
                        failed(error.localizedDescription, generation)
                    }
                    return
                }
                queue.async { [self] in
                    guard output === self.output else {
                        Task { try? await starting.stopCapture() }
                        return
                    }
                    lock.withLock { capturing = true }
                    problemReported = false
                    onEvent(Self.watching(target))
                    // The title changed while this was starting: make sure the window still has it.
                    if self.target != target { recheck(generation) }
                }
            } catch {
                let gone = error is NotFound
                let reason = gone ? "the window wasn't found" : error.localizedDescription
                queue.async { [self] in
                    if gone, case .window(let id) = target, generation == self.generation { return windowGone(id) }
                    failed(reason, generation)
                }
            }
        }
    }

    /// Couldn't start watching: says so once, then quietly tries again.
    private func failed(_ reason: String, _ generation: Int) {
        guard generation == self.generation else { return }
        if !problemReported {
            problemReported = true
            onEvent("screens: can't watch yet, \(reason); trying again")
        }
        retry(generation)
    }

    private func retry(_ generation: Int) {
        queue.asyncAfter(deadline: .now() + Self.retryInterval) { [self] in
            guard generation == self.generation, stream == nil, stoppedTarget == nil else { return }
            startStream(generation)
        }
    }

    /// A call window found by its title is then watched by its id: on a new title, makes sure that window still has it,
    /// and moves to the one that does (the call's tab dragged into a window of its own). When no single window has the
    /// title any more, the old window can't be trusted to show the share: its stream stops, and the usual retry finds
    /// the window once only one has the title. A share that moved within the window (`crop`) is followed there.
    private func recheck(_ generation: Int) {
        guard let target, case .callWindow = target, isCapturing, !switching, let remembered = windowID,
              let stream else { return }
        nonisolated(unsafe) let current = stream
        let applied = crop
        Task { [self] in
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else {
                // Couldn't list the windows: tried again shortly, so a new crop isn't left unapplied.
                queue.asyncAfter(deadline: .now() + Self.retryInterval) { [self] in
                    if generation == self.generation { recheck(generation) }
                }
                return
            }
            let found = Self.filter(for: target, in: content, window: remembered)
            if let found, found.window == remembered {
                let moved = found.crop
                guard moved != applied else { return }
                // Held as a switch while the stream is reconfigured, so no move or other target touches it meanwhile: a
                // new target in that time gets a fresh stream (`watch`), and this update lands on the old one only.
                let claimed: Bool = await withCheckedContinuation { done in
                    queue.async { [self] in
                        // A crop asked for since (even the one already applied) has its own recheck.
                        guard current === self.stream, generation == self.generation, !switching, self.target == target,
                              windowID == remembered else { return done.resume(returning: false) }
                        switching = true
                        done.resume(returning: true)
                    }
                }
                guard claimed else { return }
                let updated = (try? await current.updateConfiguration(Self.configuration(for: found.filter, crop: moved))) != nil
                queue.async { [self] in
                    guard current === self.stream else { return }
                    switching = false
                    guard generation == self.generation else { return }
                    if updated {
                        crop = moved
                        // Frames from before the move aren't the share's any more.
                        latest = nil
                        lastSignature = nil
                    }
                    // A newer crop came while this one was applied: look again, so the last word is the latest crop's.
                    // One that failed is tried again shortly.
                    if self.target != target {
                        recheck(generation)
                    } else if !updated {
                        queue.asyncAfter(deadline: .now() + Self.retryInterval) { [self] in recheck(generation) }
                    }
                }
                return
            }
            let resolved = found != nil
            queue.async { [self] in
                // Only for the title this lookup was for: a newer title has its own recheck.
                guard generation == self.generation, self.target == target, windowID == remembered, isCapturing, !switching else { return }
                if resolved {
                    move(to: target, generation)
                } else {
                    // The screen on show ends here, and the retry must find exactly one window with the title.
                    endScreen()
                    stopStream()
                    windowID = nil
                    failed("couldn't tell which window shows the share", generation)
                }
            }
        }
    }

    /// Moves the running stream to `target`, falling back to a fresh stream if it won't move.
    private func move(to target: ScreenShareTarget, _ generation: Int) {
        guard let stream else { return }
        switching = true
        latest = nil
        lastSignature = nil
        nonisolated(unsafe) let moving = stream
        let remembered = windowID
        Task { [self] in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let found = Self.filter(for: target, in: content, window: remembered) else { throw NotFound() }
                try await moving.updateContentFilter(found.filter)
                try await moving.updateConfiguration(Self.configuration(for: found.filter, crop: found.crop))
                let window = found.window, crop = found.crop
                queue.async { [self] in
                    guard moving === self.stream, generation == self.generation else { return }
                    switching = false
                    windowID = window
                    self.crop = crop
                    onEvent(Self.watching(target))
                    // A new crop or title that came during the move was skipped (`recheck` waits out a switch).
                    if self.target != target { recheck(generation) }
                }
            } catch {
                let gone = error is NotFound
                queue.async { [self] in
                    guard moving === self.stream, generation == self.generation else { return }
                    stopStream()
                    if gone, case .window(let id) = target { return windowGone(id) }
                    startStream(generation)
                }
            }
        }
    }

    /// The shared window no longer exists: stop watching, once, until something else is asked for.
    private func windowGone(_ id: UInt32) {
        onEvent("screens: the shared window is gone; stopped watching")
        endScreen()
        stopStream()
        target = nil
        sharer = nil
        generation += 1
        goneWindow = id
    }

    private static func watching(_ target: ScreenShareTarget) -> String {
        switch target {
        case .callWindow: "screens: watching the call window"
        case .sharedTab: "screens: watching the tab you're sharing"
        case .window: "screens: watching the window you're sharing"
        case .display: "screens: watching the screen you're sharing"
        }
    }

    /// The stream ended: the window closed, it stopped with an error, or the person stopped it from the menu bar. A
    /// stop by the person holds until `watch` asks for a different target; anything else is looked for again.
    fileprivate func lost(_ output: StreamOutput, error: (any Error)?) {
        queue.async { [self] in
            guard output === self.output else { return }
            endScreen()
            forgetStream()
            if let error = error as NSError?, error.domain == SCStreamErrorDomain,
               error.code == SCStreamError.userStopped.rawValue {
                stoppedTarget = target
                onEvent("screens: stopped from the menu bar")
                return
            }
            if !problemReported {
                problemReported = true
                onEvent("screens: lost the shared screen\(error.map { ", \($0.localizedDescription)" } ?? ""); looking again")
            }
            retry(generation)
        }
    }

    /// One sample from the stream, on `queue`. An idle frame (nothing changed) repeats the last signature at its new
    /// time with no pixel work, so a still screen settles; a blank one is read but never kept or copied.
    fileprivate func handle(_ sample: CMSampleBuffer, from output: StreamOutput) {
        guard output === self.output, !switching,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first, let raw = info[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return }
        let host = (info[.displayTime] as? UInt64) ?? 0
        let time = host > 0 ? max(0, HostClock.seconds(host) - hostStart) : now
        if status == .idle {
            if let lastSignature { deliver(selector.observe(lastSignature, at: time) { latest }) }
            return
        }
        guard status == .complete || status == .started, let buffer = sample.imageBuffer,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { return }
        let crop = Self.contentPixels(info, buffer)
        guard let signature = signature(of: buffer, crop: crop) else { return }
        if !signature.isBlank {
            guard let copy = copy(buffer, crop: crop) else {
                onEvent("screens: couldn't copy a frame")
                return
            }
            latest = copy
        }
        lastSignature = signature
        deliver(selector.observe(signature, at: time) { latest })
    }

    private func signature(of buffer: CVPixelBuffer, crop: CGRect) -> ScreenSignature? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let lumaRowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let chromaRowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let x = Int(crop.minX), y = Int(crop.minY)
        return reader.read(luma: luma + y * lumaRowBytes + x, lumaRowBytes: lumaRowBytes,
                           chroma: chroma + y / 2 * chromaRowBytes + x, chromaRowBytes: chromaRowBytes,
                           width: Int(crop.width), height: Int(crop.height))
    }

    /// Copies the stream's frame into a buffer of our own, from a pool so the same few buffers go round, with its
    /// colour attachments so the saved image's colours stay right.
    private func copy(_ buffer: CVPixelBuffer, crop: CGRect) -> HeldFrame? {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        if pool == nil || poolSize != (width, height) {
            let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: CVPixelBufferGetPixelFormatType(buffer),
                                               kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height]
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
            poolSize = (width, height)
        }
        var made: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let copy = made else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        CVPixelBufferLockBaseAddress(copy, [])
        defer {
            CVPixelBufferUnlockBaseAddress(copy, [])
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        }
        for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
            guard let from = CVPixelBufferGetBaseAddressOfPlane(buffer, plane),
                  let to = CVPixelBufferGetBaseAddressOfPlane(copy, plane) else { return nil }
            let fromRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane), toRow = CVPixelBufferGetBytesPerRowOfPlane(copy, plane)
            let rowLength = min(fromRow, toRow)
            for row in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
                memcpy(to + row * toRow, from + row * fromRow, rowLength)
            }
        }
        CVBufferPropagateAttachments(buffer, copy)
        return HeldFrame(buffer: copy, crop: crop)
    }

    /// Where the content sits in the frame, in pixels, at even coordinates: the stream only scales down, so a window
    /// smaller than the frame leaves a margin around it.
    private static func contentPixels(_ info: [SCStreamFrameInfo: Any], _ buffer: CVPixelBuffer) -> CGRect {
        let full = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        guard let dictionary = info[.contentRect] as? NSDictionary,
              let points = CGRect(dictionaryRepresentation: dictionary as CFDictionary) else { return full }
        let scale = (info[.scaleFactor] as? NSNumber)?.doubleValue ?? 1
        let pixels = CGRect(x: points.minX * scale, y: points.minY * scale,
                            width: points.width * scale, height: points.height * scale).integral.intersection(full)
        guard !pixels.isNull, pixels.width >= 2, pixels.height >= 2 else { return full }
        let x = Double(Int(pixels.minX) & ~1), y = Double(Int(pixels.minY) & ~1)
        return CGRect(x: x, y: y, width: Double(Int(pixels.maxX - x) & ~1), height: Double(Int(pixels.maxY - y) & ~1))
    }

    private func deliver(_ decisions: [ShareFrameSelector<HeldFrame?>.Decision]) {
        guard !decisions.isEmpty else { return }
        let sharer = sharer, source = source
        writer.async { [self] in
            for decision in decisions {
                guard !isClosed else { return }
                switch decision {
                case .keep(let frame, _, let span, let marked):
                    let image = frame?.image()
                    if image == nil { onEvent("screens: couldn't make an image of a frame to keep") }
                    ids.append(image.flatMap { add($0, span: span, marked: marked, sharer: sharer, source: source) })
                case .replace(let index, let frame, _):
                    guard index < ids.count, let id = ids[index],
                          let position = screens.firstIndex(where: { $0.id == id }), let image = frame?.image() else { continue }
                    do {
                        try write(image, to: MeetingScreens.imageURL(screens[position], in: directory))
                    } catch {
                        onEvent("screens: couldn't update screen \(id): \(error.localizedDescription)")
                        continue
                    }
                    screens[position].width = image.width
                    screens[position].height = image.height
                    save()
                    onKept(screens[position])
                case .extend(let index, let span, let marked):
                    guard index < ids.count, let id = ids[index],
                          let position = screens.firstIndex(where: { $0.id == id }) else { continue }
                    if let last = screens[position].spans.last, span.start <= last.end + Self.spanJoinGap {
                        screens[position].spans[screens[position].spans.count - 1].end = max(last.end, span.end)
                    } else {
                        screens[position].spans.append(span)
                    }
                    if marked { screens[position].marked = true }
                    save()
                }
            }
        }
    }

    // MARK: - Writing (on `writer`)

    /// Writes `image` as the next screen and indexes it; its id, or nil when it couldn't be written.
    private func add(_ image: CGImage, span: MeetingScreen.Span, marked: Bool, sharer: String?, source: String) -> Int? {
        guard !isClosed else { return nil }
        let id = (screens.map(\.id).max() ?? 0) + 1
        let screen = MeetingScreen(id: id, file: MeetingScreen.fileName(for: id), spans: [span], sharer: sharer,
                                   source: source, width: image.width, height: image.height, marked: marked ? true : nil)
        do {
            try write(image, to: MeetingScreens.imageURL(screen, in: directory))
        } catch {
            onEvent("screens: couldn't save screen \(id): \(error.localizedDescription)")
            return nil
        }
        screens.append(screen)
        lock.withLock { count = screens.count }
        save()
        onKept(screen)
        return id
    }

    /// Encodes `image` as HEIC and writes it whole, so a reader sees the old image or the new one, never half of one.
    private func write(_ image: CGImage, to url: URL) throws {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        try writeLock.withLock {
            guard !closed else { throw CancellationError() }
            try FileManager.default.createDirectory(at: MeetingScreens.folderURL(in: directory), withIntermediateDirectories: true)
            try (data as Data).write(to: url, options: .atomic)
        }
    }

    /// Writes the index; a meeting nobody shared in gets none.
    private func save() {
        guard !screens.isEmpty else { return }
        do {
            try writeLock.withLock {
                guard !closed else { return }
                try MeetingScreens.save(screens, to: directory)
            }
        } catch {
            onEvent("screens: couldn't save the index: \(error.localizedDescription)")
        }
    }

    // MARK: - Finding what to capture

    private struct NotFound: Error {}

    /// The filter for `target`, and for a call window the window it found and the part of it to keep. `window`, when
    /// given and still the app's, is used again while it has the title asked for; otherwise the one window with that
    /// title, and with no title the app's only window. None is found when no window, or several, fit, or when the crop
    /// asked for isn't inside the window: it's looked for again rather than guessed.
    private static func filter(for target: ScreenShareTarget, in content: SCShareableContent, window remembered: CGWindowID?)
        -> (filter: SCContentFilter, window: CGWindowID?, crop: CGRect?)? {
        switch target {
        case .callWindow(let pid, let title, let crop):
            let same = remembered.flatMap { id in
                content.windows.first { $0.windowID == id && $0.owningApplication?.processID == pid }
            }
            let windows = windows(of: pid, in: content)
            guard let found = same.flatMap({ title == nil || $0.title == title ? $0 : nil })
                ?? only(title.map { title in windows.filter { $0.title == title } } ?? windows) else { return nil }
            var part: CGRect?
            if let crop {
                guard let inside = sourceRect(crop, in: found.frame) else { return nil }
                part = inside
            }
            return (SCContentFilter(desktopIndependentWindow: found), found.windowID, part)
        case .sharedTab(let pid, let title):
            return only(windows(of: pid, in: content).filter { $0.title == title })
                .map { (SCContentFilter(desktopIndependentWindow: $0), nil, nil) }
        case .window(let id):
            return content.windows.first { $0.windowID == id }.map { (SCContentFilter(desktopIndependentWindow: $0), nil, nil) }
        case .display(let id):
            guard let display = content.displays.first(where: { $0.displayID == id }) else { return nil }
            let own = content.applications.filter { $0.processID == getpid() }
            return (SCContentFilter(display: display, excludingApplications: own, exceptingWindows: []), nil, nil)
        }
    }

    /// `crop` (screen points) as a part of the window at `window` (screen points), in the window's own points; nil
    /// unless nearly all of it (95%) is inside the window, so a share half scrolled away isn't kept as a sliver.
    static func sourceRect(_ crop: CGRect, in window: CGRect) -> CGRect? {
        let inside = crop.intersection(window)
        guard !inside.isNull, inside.width >= 2, inside.height >= 2,
              inside.width * inside.height >= crop.width * crop.height * 0.95 else { return nil }
        return inside.offsetBy(dx: -window.minX, dy: -window.minY)
    }

    /// The app's normal-layer windows big enough to hold a call.
    private static func windows(of pid: pid_t, in content: SCShareableContent) -> [SCWindow] {
        content.windows.filter {
            $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.width >= 160 && $0.frame.height >= 90
        }
    }

    /// The window when there's exactly one.
    private static func only(_ windows: [SCWindow]) -> SCWindow? {
        windows.count == 1 ? windows[0] : nil
    }

    /// `crop`, in the content's points, keeps only that part of it.
    static func configuration(for filter: SCContentFilter, crop: CGRect? = nil) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        let size = crop?.size ?? filter.contentRect.size
        if let crop { configuration.sourceRect = crop }
        let width = max(size.width * scale, 2), height = max(size.height * scale, 2)
        let fit = min(1, maximumSize.width / width, maximumSize.height / height)
        configuration.width = max(2, Int(width * fit) & ~1)
        configuration.height = max(2, Int(height * fit) & ~1)
        configuration.scalesToFit = false
        configuration.minimumFrameInterval = CMTime(seconds: frameInterval, preferredTimescale: 600)
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        configuration.queueDepth = 3
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.ignoreGlobalClipSingleWindow = true
        configuration.capturesAudio = false
        return configuration
    }
}

/// A copied frame and where its content sits in it. Never the stream's own buffer.
private struct HeldFrame: @unchecked Sendable {
    let buffer: CVPixelBuffer
    let crop: CGRect

    func image() -> CGImage? {
        var image: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image) == noErr else { return nil }
        return image?.cropping(to: crop)
    }
}

/// Receives the stream's frames on the recorder's queue and its stops on any.
private final class StreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    weak var recorder: ScreenShareRecorder?

    init(recorder: ScreenShareRecorder) {
        self.recorder = recorder
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        recorder?.handle(sampleBuffer, from: self)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        recorder?.lost(self, error: error)
    }

    func streamDidBecomeInactive(_ stream: SCStream) {
        recorder?.lost(self, error: nil)
    }
}
#endif
