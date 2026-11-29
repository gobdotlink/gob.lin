import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import VideoToolbox

/// What to watch for shared screens.
public enum ScreenShareTarget: Sendable, Equatable {
    /// The call app's window showing someone else's share; `title` narrows down which of the app's windows.
    case callWindow(pid: pid_t, title: String?)
    /// Your own share: the display holding the frontmost window, gob.lin's own windows aside. The call app isn't
    /// skipped as a whole, since in a browser you may present another of its windows or tabs: only its window titled
    /// `callTitle` is passed over, and only when another window is on screen.
    case sharedDisplay(callPID: pid_t, callTitle: String? = nil)

    /// The same thing to watch, whatever the titles say now: a browser window's title changes with every tab, badge
    /// and "Audio playing", and that mustn't restart anything.
    func watchesSame(as other: ScreenShareTarget?) -> Bool {
        switch (self, other) {
        case (.callWindow(let pid, _), .callWindow(let otherPID, _)?): pid == otherPID
        case (.sharedDisplay(let pid, _), .sharedDisplay(let otherPID, _)?): pid == otherPID
        default: false
        }
    }
}

/// Watches a shared window or display during a call, keeps the frames that matter (`ShareFrameSelector`) and writes
/// them to the meeting folder: screens/NNN.heic and the screens.json index. Nothing here touches audio recording, and
/// a capture or write problem is reported through `onEvent` and otherwise carries on.
public final class ScreenShareRecorder: @unchecked Sendable {
    /// Frames are looked at about this often while watching, in seconds.
    static let frameInterval: Double = 1
    /// The largest frame, in pixels; bigger windows and displays are scaled down, keeping their shape.
    static let maximumSize = CGSize(width: 2560, height: 1440)
    /// Your own share: how often to check which display the frontmost window is on, in seconds.
    static let displayCheckInterval: Double = 3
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
    private var sharer: String?
    private var generation = 0
    private var stream: SCStream?
    private var output: StreamOutput?
    private var display: CGDirectDisplayID?
    /// The call window being watched, kept by its id once found so a new title never moves to another window.
    private var windowID: CGWindowID?
    /// The last frame's signature, given again for each idle frame: the stream sends those while nothing changes.
    private var lastSignature: ScreenSignature?
    /// A copy of the last frame that wasn't blank, for Mark This and to hold. The stream's own buffers go back to it
    /// as soon as each sample is read.
    private var latest: HeldFrame?
    private var pool: CVPixelBufferPool?
    private var poolSize = (0, 0)
    private var problemReported = false
    private var stoppedByPerson = false

    /// Owns the images and the index, so encoding never holds up the stream.
    private let writer = DispatchQueue(label: "gob.lin.screens.writer", qos: .utility)
    private var screens: [MeetingScreen]
    /// The id written for each screen the selector kept, in its order; nil where writing failed.
    private var ids: [Int?] = []
    /// Set once `stop` has written the index for the last time; nothing is written after.
    private var closed = false

    private let lock = NSLock()
    private var count: Int
    private var stopped = false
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

    private var isStopped: Bool { lock.withLock { stopped } }

    private var now: Double { max(0, HostClock.now - hostStart) }

    /// Starts watching `target` for `sharer`, switches to a new one, or with nil stops watching. The frame held back
    /// so far is committed first. Cheap to call every second with the same value: nothing restarts, and a call
    /// window's changing title doesn't count as a new target.
    public func watch(_ target: ScreenShareTarget?, sharer: String?) {
        queue.async { [self] in
            guard !isStopped else { return }
            if target == nil ? self.target == nil : target!.watchesSame(as: self.target) {
                self.target = target
                guard sharer != self.sharer else { return }
                commitHeld()
                self.sharer = sharer
                return
            }
            commitHeld()
            stopStream()
            self.target = target
            self.sharer = sharer
            generation += 1
            windowID = nil
            problemReported = false
            stoppedByPerson = false
            guard let target else { return }
            startStream(generation)
            if case .sharedDisplay = target { checkDisplay(generation) }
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
            guard let found = Self.filter(for: target, in: content, window: nil) else {
                onEvent("screens: nothing to keep, the window or display wasn't found")
                return
            }
            let configuration = Self.configuration(for: found.filter)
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

    /// Commits what's held, waits for any `keepOnce` under way, stops the stream and writes screens.json for the last
    /// time. Nothing is written after it returns.
    public func stop() async {
        let pending = lock.withLock {
            stopped = true
            return Array(keepOnceTasks.values)
        }
        for task in pending { await task.value }
        let stopping: SCStream? = await withCheckedContinuation { done in
            queue.async { [self] in
                commitHeld()
                nonisolated(unsafe) let handOver = stream
                stream = nil
                output = nil
                latest = nil
                lastSignature = nil
                target = nil
                generation += 1
                done.resume(returning: handOver)
            }
        }
        nonisolated(unsafe) let stream = stopping
        try? await stream?.stopCapture()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            writer.async { [self] in
                save()
                closed = true
                done.resume()
            }
        }
    }

    // MARK: - Watching (on `queue`)

    private func commitHeld() {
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
        latest = nil
        lastSignature = nil
        display = nil
    }

    private func startStream(_ generation: Int) {
        guard let target else { return }
        let remembered = windowID
        Task { [self] in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let found = Self.filter(for: target, in: content, window: remembered) else { throw NotFound() }
                let output = StreamOutput(recorder: self)
                let stream = SCStream(filter: found.filter, configuration: Self.configuration(for: found.filter), delegate: output)
                try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
                nonisolated(unsafe) let starting = stream
                let display = found.display, window = found.window
                // Taken on before it starts, so a stop that comes at once is heard by `lost`.
                let current: Bool = await withCheckedContinuation { done in
                    queue.async { [self] in
                        guard generation == self.generation, self.stream == nil else { return done.resume(returning: false) }
                        self.stream = starting
                        self.output = output
                        self.display = display
                        if let window { windowID = window }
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
                    problemReported = false
                    onEvent(display == nil ? "screens: watching the call window" : "screens: watching your shared display")
                }
            } catch {
                let reason = error is NotFound ? "the window or display wasn't found" : error.localizedDescription
                queue.async { [self] in failed(reason, generation) }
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
            guard generation == self.generation, stream == nil, !stoppedByPerson else { return }
            startStream(generation)
        }
    }

    /// Your own share: watches whichever display the frontmost window moves to, restarting only when it changes.
    private func checkDisplay(_ generation: Int) {
        queue.asyncAfter(deadline: .now() + Self.displayCheckInterval) { [self] in
            guard generation == self.generation, case .sharedDisplay(let pid, let title)? = target else { return }
            if stream != nil, let display, let frontmost = Self.frontmostDisplay(callPID: pid, callTitle: title),
               frontmost != display {
                commitHeld()
                stopStream()
                startStream(generation)
            }
            checkDisplay(generation)
        }
    }

    /// The stream ended: the window closed, it stopped with an error, or the person stopped it from the menu bar. A
    /// stop by the person is left alone until the next `watch` with a new target; anything else is looked for again.
    fileprivate func lost(_ output: StreamOutput, error: (any Error)?) {
        queue.async { [self] in
            guard output === self.output else { return }
            commitHeld()
            forgetStream()
            if let error = error as NSError?, error.domain == SCStreamErrorDomain,
               error.code == SCStreamError.userStopped.rawValue {
                stoppedByPerson = true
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
        guard output === self.output,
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
            guard !closed else { return }
            for decision in decisions {
                switch decision {
                case .keep(let frame, _, let span, let marked):
                    let image = frame?.image()
                    if image == nil { onEvent("screens: couldn't make an image of a frame to keep") }
                    ids.append(image.flatMap { add($0, span: span, marked: marked, sharer: sharer, source: source) })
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
        guard !closed else { return nil }
        let id = (screens.map(\.id).max() ?? 0) + 1
        let screen = MeetingScreen(id: id, file: MeetingScreen.fileName(for: id), spans: [span], sharer: sharer,
                                   source: source, width: image.width, height: image.height, marked: marked ? true : nil)
        let url = MeetingScreens.imageURL(screen, in: directory)
        do {
            try FileManager.default.createDirectory(at: MeetingScreens.folderURL(in: directory), withIntermediateDirectories: true)
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? FileManager.default.removeItem(at: url)
            onEvent("screens: couldn't save screen \(id): \(error.localizedDescription)")
            return nil
        }
        screens.append(screen)
        lock.withLock { count = screens.count }
        save()
        onKept(screen)
        return id
    }

    /// Writes the index; a meeting nobody shared in gets none.
    private func save() {
        guard !closed, !screens.isEmpty else { return }
        do {
            try MeetingScreens.save(screens, to: directory)
        } catch {
            onEvent("screens: couldn't save the index: \(error.localizedDescription)")
        }
    }

    // MARK: - Finding what to capture

    private struct NotFound: Error {}

    /// The filter for `target`; for a display, the display it's on; for a call window, its id. `window`, when given
    /// and still the app's, is used again whatever its title says now.
    private static func filter(for target: ScreenShareTarget, in content: SCShareableContent, window remembered: CGWindowID?)
        -> (filter: SCContentFilter, display: CGDirectDisplayID?, window: CGWindowID?)? {
        switch target {
        case .callWindow(let pid, let title):
            let same = remembered.flatMap { id in
                content.windows.first { $0.windowID == id && $0.owningApplication?.processID == pid }
            }
            return (same ?? window(pid: pid, title: title, in: content)).map {
                (SCContentFilter(desktopIndependentWindow: $0), nil, $0.windowID)
            }
        case .sharedDisplay(let pid, let title):
            let id = frontmostDisplay(callPID: pid, callTitle: title) ?? CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == id }) ?? content.displays.first else { return nil }
            let own = content.applications.filter { $0.processID == getpid() }
            return (SCContentFilter(display: display, excludingApplications: own, exceptingWindows: []), display.displayID, nil)
        }
    }

    /// The app's on-screen, normal-layer window titled `title`, else its largest such window, else its largest window.
    private static func window(pid: pid_t, title: String?, in content: SCShareableContent) -> SCWindow? {
        let windows = content.windows.filter {
            $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.width >= 160 && $0.frame.height >= 90
        }
        let shown = windows.filter(\.isOnScreen)
        if let title, let match = shown.first(where: { $0.title == title }) { return match }
        return (shown.isEmpty ? windows : shown).max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    /// The display under the middle of the frontmost visible normal window, gob.lin's own skipped, and the call window
    /// passed over when anything else is on screen. Front to back is the window list's own order.
    static func frontmostDisplay(callPID: pid_t, callTitle: String?) -> CGDirectDisplayID? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        let own = getpid()
        let windows: [(pid: pid_t, title: String?, bounds: CGRect)] = list.compactMap { info in
            guard (info[kCGWindowLayer as String] as? Int) == 0, ((info[kCGWindowAlpha as String] as? Double) ?? 1) > 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != own,
                  let bounds = (info[kCGWindowBounds as String] as? NSDictionary)
                    .flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) }),
                  bounds.width >= 100, bounds.height >= 100 else { return nil }
            return (pid, info[kCGWindowName as String] as? String, bounds)
        }
        let isCallWindow = { (window: (pid: pid_t, title: String?, bounds: CGRect)) in
            callTitle != nil && window.pid == callPID && window.title == callTitle
        }
        guard let front = windows.first(where: { !isCallWindow($0) }) ?? windows.first else { return nil }
        var display: CGDirectDisplayID = 0, found: UInt32 = 0
        guard CGGetDisplaysWithPoint(CGPoint(x: front.bounds.midX, y: front.bounds.midY), 1, &display, &found) == .success,
              found > 0 else { return nil }
        return display
    }

    static func configuration(for filter: SCContentFilter) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        let width = max(filter.contentRect.width * scale, 2), height = max(filter.contentRect.height * scale, 2)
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
