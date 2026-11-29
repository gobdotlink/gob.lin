import Foundation
import Testing
@testable import GoblinMeetings

// Lines in the shape of `log stream --style compact` output from a real call; times, pids and pointers are made up.
struct ShareLogTests {
    static let browser: pid_t = 5100
    static let callApp: pid_t = 5200
    static let own: pid_t = 900

    /// "12:00:05.250" on a fixed day, as a log line's timestamp and as a date to ask at.
    static func stamp(_ time: String) -> String { "2026-11-29 \(time)" }
    static func date(_ time: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter.date(from: stamp(time))!
    }

    static func daemon(_ time: String, _ message: String) -> String {
        "\(stamp(time)) Df replayd[300:15626db] [com.apple.SkyLight:default] \(message)"
    }
    static func windowFilter(_ time: String, _ filter: String, window: String) -> String {
        daemon(time, "-[SLContentFilter initWithDesktopIndependentWindow:]: self = \(filter), windowID = \(window)")
    }
    static func displayFilter(_ time: String, _ filter: String, display: String) -> String {
        daemon(time, "-[SLContentFilter initWithDisplay:shareAll:includedWindows:includedApplications:includedPIDS:excludedWindows:excludedApplications:excludedPIDS:]: self = \(filter), displayID = \(display), shareAll = YES")
    }
    /// The daemon's stream lines: init (both of its lines) and start.
    static func streamStart(_ time: String, _ stream: String, filter: String) -> [String] {
        [daemon(time, "-[SLContentStream initWithFilter:properties:queue:handler:error:]: self = \(stream), properties = <private>"),
         daemon(time, "-[SLContentStream initWithFilter:properties:queue:handler:error:]: self = \(stream), stream = 0x8b0d269c0, filter = \(filter), property = 0x8b01f3520, queue = 0x8b0dded80, handler = 0x8b13a7090"),
         daemon(time, "-[SLContentStream start:]: self = \(stream)")]
    }
    static func streamEnd(_ time: String, _ stream: String) -> [String] {
        [daemon(time, "-[SLContentStream stop:]: self = \(stream)"), daemon(time, "-[SLContentStream dealloc]: self = \(stream)")]
    }
    static func client(_ time: String, _ name: String, _ pid: pid_t, _ verb: String, _ pointer: String) -> String {
        let line = verb == "start" ? 816 : 852
        return "\(stamp(time)) Df \(name)[\(pid):949733] (ScreenCaptureKit)  [INFO] -[SCStream \(verb)CaptureWithCompletionHandler:]:\(line) \(pointer) streamID=<private>"
    }
    static func access(_ time: String, _ bundleID: String, _ pid: pid_t, responsible: (String, pid_t)? = nil) -> String {
        let owner = responsible.map { "responsible={TCCDProcess: identifier=\($0.0), pid=\($0.1), auid=501, euid=501, responsible_path=/Applications/X.app/Contents/MacOS/X, binary_path=/x}, " } ?? ""
        return "\(stamp(time)) Df tccd[411:1566422] [com.apple.TCC:access] AUTHREQ_ATTRIBUTION: msgID=300.960, attribution={\(owner)accessing={TCCDProcess: identifier=\(bundleID), pid=\(pid), auid=501, euid=501, binary_path=/x}, requesting={TCCDProcess: identifier=com.apple.replayd, pid=300, auid=501, euid=501, binary_path=/usr/libexec/replayd}, },"
    }

    /// The share picker's noise before a window share: thumbnail filters, then a 25 ms probe stream, then the share.
    static func browserSharesWindow(at second: Int = 4, window: String = "0x2be7", stream: String = "0x8b1835310") -> [String] {
        let s = String(format: "12:00:%02d", second)
        return [access("\(s).000", "company.example.browser", browser)]
            + (0..<20).map { windowFilter("\(s).0\(String(format: "%02d", $0))", "0x8b0c4\(String(format: "%04x", $0))", window: "0x\(String(1000 + $0, radix: 16))") }
            + [windowFilter("\(s).200", "0x8b0c421c0", window: window),
               client("\(s).269", "Browser", browser, "start", "0x12428504d00")]
            + streamStart("\(s).314", "0x8b1835400", filter: "0x8b0c421c0")
            + [client("\(s).339", "Browser", browser, "stop", "0x12428504d00")]
            + streamEnd("\(s).339", "0x8b1835400")
            // The pointer of a thumbnail's filter is reused for the real one.
            + [windowFilter("\(s).400", "0x8b0c40001", window: window),
               client("\(s).472", "Browser", browser, "start", "0x12447b5a660")]
            + streamStart("\(s).496", stream, filter: "0x8b0c40001")
    }

    static func log(_ lines: [String], own: pid_t = ShareLogTests.own) -> ShareLog {
        let log = ShareLog(excluding: own)
        log.startWithoutReading()
        lines.forEach(log.ingest)
        return log
    }

    @Test func aWindowShareIsKeptAndAttributedToItsApp() {
        let log = Self.log(Self.browserSharesWindow())
        #expect(log.surface(capturedBy: Self.browser, bundleID: nil, at: Self.date("12:00:10.000")) == .window(0x2be7))
        #expect(log.surface(capturedBy: Self.callApp, bundleID: nil, at: Self.date("12:00:10.000")) == nil)
        // Found by bundle when the pid isn't the capturing process's.
        #expect(log.surface(capturedBy: 1, bundleID: "company.example.browser", at: Self.date("12:00:10.000")) == .window(0x2be7))
    }

    @Test func probesThumbnailsAndYoungStreamsAreIgnored() {
        let log = Self.log(Array(Self.browserSharesWindow().dropLast(3)))
        #expect(log.surface(capturedBy: Self.browser, bundleID: nil, at: Self.date("12:00:10.000")) == nil)
        // The real stream counts only once it has stayed open about a second.
        let full = Self.log(Self.browserSharesWindow())
        #expect(full.surface(capturedBy: Self.browser, bundleID: nil, at: Self.date("12:00:04.900")) == nil)
        #expect(full.surface(capturedBy: Self.browser, bundleID: nil, at: Self.date("12:00:05.600")) == .window(0x2be7))
    }

    @Test func aSwitchFromOneWindowToAnotherShowsTheNewOneAtOnce() {
        var lines = Self.browserSharesWindow()
        lines += [windowFilterB, Self.client("12:01:00.441", "Browser", Self.browser, "start", "0x1242204aea0")]
        lines += Self.streamStart("12:01:00.463", "0x8b18362b0", filter: "0x8b0c40f60")
        let log = Self.log(lines)
        #expect(log.surface(capturedBy: Self.browser, bundleID: nil, at: Self.date("12:01:00.480")) == .window(0x47da))
        Self.streamEnd("12:01:00.495", "0x8b1835310").forEach(log.ingest)
        #expect(log.surface(capturedBy: Self.browser, bundleID: nil, at: Self.date("12:01:00.500")) == .window(0x47da))
    }
    private var windowFilterB: String { Self.windowFilter("12:01:00.400", "0x8b0c40f60", window: "0x47da") }

    @Test func aDisplayShareEndsWhenTheAppStops() {
        var lines = [Self.displayFilter("12:00:07.452", "0x8b0c42640", display: "0x00000003"),
                     Self.client("12:00:07.440", "Browser", Self.browser, "start", "0x12447b5a7c0")]
        lines += Self.streamStart("12:00:07.454", "0x8b1834910", filter: "0x8b0c42640")
        let log = Self.log(lines)
        #expect(log.surface(capturedBy: Self.browser, bundleID: nil, at: Self.date("12:00:15.000")) == .display(3))
        // The app's stop comes well before the daemon's; the share is over at the app's.
        log.ingest(Self.client("12:00:17.672", "Browser", Self.browser, "stop", "0x12447b5a7c0"))
        #expect(log.surface(capturedBy: Self.browser, bundleID: nil, at: Self.date("12:00:18.000")) == nil)
    }

    @Test func ownStreamsAreNeverAnyonesShare() {
        var lines = [Self.access("12:00:01.000", "link.gob.app", Self.own),
                     Self.windowFilter("12:00:01.100", "0x8b0c50000", window: "0x100"),
                     Self.client("12:00:01.150", "gob.lin", Self.own, "start", "0x1300")]
        lines += Self.streamStart("12:00:01.170", "0x8b1900000", filter: "0x8b0c50000")
        let log = Self.log(lines)
        #expect(log.surface(capturedBy: Self.own, bundleID: nil, at: Self.date("12:00:10.000")) == nil)
        #expect(log.surface(capturedBy: Self.browser, bundleID: "link.gob.app", at: Self.date("12:00:10.000")) == nil)
    }

    @Test func twoAppsCapturingAtOnceEachKeepTheirOwn() {
        var lines = Self.browserSharesWindow()
        lines += [Self.access("12:00:06.000", "us.example.call", Self.callApp),
                  Self.displayFilter("12:00:06.100", "0x8b0c60000", display: "0x00000001"),
                  Self.client("12:00:06.120", "Call App", Self.callApp, "start", "0x1400")]
        lines += Self.streamStart("12:00:06.160", "0x8b1a00000", filter: "0x8b0c60000")
        let log = Self.log(lines)
        #expect(log.surface(capturedBy: Self.browser, bundleID: nil, at: Self.date("12:00:10.000")) == .window(0x2be7))
        #expect(log.surface(capturedBy: Self.callApp, bundleID: nil, at: Self.date("12:00:10.000")) == .display(1))
    }

    @Test func aHelperProcessCountsForTheAppItWorksFor() {
        let safari: pid_t = 6000, helper: pid_t = 6001
        var lines = [Self.access("12:00:02.000", "com.apple.WebKit.GPU", helper, responsible: ("com.apple.Safari", safari)),
                     Self.windowFilter("12:00:02.100", "0x8b0c70000", window: "0x200"),
                     Self.client("12:00:02.130", "com.apple.WebKit.GPU", helper, "start", "0x1500")]
        lines += Self.streamStart("12:00:02.160", "0x8b1b00000", filter: "0x8b0c70000")
        let log = Self.log(lines)
        #expect(log.surface(capturedBy: safari, bundleID: "com.apple.Safari", at: Self.date("12:00:10.000")) == .window(0x200))
        #expect(log.surface(capturedBy: 1, bundleID: "com.apple.Safari", at: Self.date("12:00:10.000")) == .window(0x200))
    }

    @Test func stoppingMakesTheShareUnavailable() {
        let log = Self.log(Self.browserSharesWindow())
        log.stop()
        #expect(log.surface(capturedBy: Self.browser, bundleID: nil, at: Self.date("12:00:10.000")) == nil)
        #expect(!log.available)
    }

    @Test func aReaderThatCantReadTheLogForgetsTheShareItSaw() {
        let log = Self.log(Self.browserSharesWindow())
        #expect(log.surface(capturedBy: Self.browser, bundleID: nil, at: Self.date("12:00:10.000")) == .window(0x2be7))
        log.refused(generation: 0)
        #expect(log.surface(capturedBy: Self.browser, bundleID: nil, at: Self.date("12:00:10.000")) == nil)
    }

    @Test func aShareSeenBeforeTheLinesStopMatchingIsNotKeptLive() {
        var lines = Self.browserSharesWindow()
        // Three apps' start lines no daemon stream follows, then time moves on: the daemon's lines no longer match.
        lines += (0..<3).map { Self.client("12:00:20.00\($0)", "Browser", Self.browser, "start", "0x150\($0)") }
        let log = Self.log(lines)
        #expect(log.surface(capturedBy: Self.browser, bundleID: nil, at: Self.date("12:00:21.000")) == .window(0x2be7))
        log.ingest(Self.access("12:00:23.000", "us.example.call", Self.callApp))
        #expect(log.surface(capturedBy: Self.browser, bundleID: nil, at: Self.date("12:00:24.000")) == nil)
        #expect(!log.available)
    }
}
