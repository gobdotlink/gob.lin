import Foundation

/// One screen kept from a share during a call: a frame of what someone showed (a page, a demo, code, a video, a
/// slide), saved as an image in the meeting folder's screens/ and listed in screens.json.
public struct MeetingScreen: Codable, Sendable, Equatable, Hashable, Identifiable {
    /// 1, 2, 3… in the order kept. The notes cite a screen by it, and the image is named after it.
    public var id: Int
    /// The image's name inside screens/ ("001.heic").
    public var file: String
    /// When it was on screen, in seconds on the session's clock, first showing first. A screen shown again later, such
    /// as a slide gone back to in questions, adds a span instead of a second image.
    public var spans: [Span]
    /// Who shared it, as the call app names them; "You" for your own share; nil when the call app didn't say.
    public var sharer: String?
    /// Where it was seen: the call app's name ("Zoom", "Google Meet").
    public var source: String?
    /// The image's size in pixels.
    public var width: Int
    public var height: Int
    /// Kept because the person pressed Mark This while it was showing.
    public var marked: Bool? = nil
    /// The text on the screen, read on this Mac after the call; nil until then.
    public var text: String? = nil

    public init(id: Int, file: String, spans: [Span], sharer: String?, source: String?, width: Int, height: Int,
                marked: Bool? = nil, text: String? = nil) {
        self.id = id
        self.file = file
        self.spans = spans
        self.sharer = sharer
        self.source = source
        self.width = width
        self.height = height
        self.marked = marked
        self.text = text
    }

    /// When it first showed.
    public var at: Double { spans.first?.start ?? 0 }

    public struct Span: Codable, Sendable, Equatable, Hashable {
        public var start: Double
        public var end: Double

        public init(start: Double, end: Double) {
            self.start = start
            self.end = end
        }
    }

    /// The image file for screen `id`: "001.heic".
    public static func fileName(for id: Int) -> String { String(format: "%03d.heic", id) }
}

/// The screens kept in one meeting folder: the images in screens/ and their index, screens.json. A meeting nobody
/// shared in has neither.
public enum MeetingScreens {
    public static let folder = "screens"
    public static let indexFile = "screens.json"

    /// The meeting's screens in the order kept; empty when there are none or the index can't be read.
    public static func load(from directory: URL) -> [MeetingScreen] {
        decode(try? Data(contentsOf: directory.appendingPathComponent(indexFile)))
    }

    /// `data` is the index's; nil when there is none.
    static func decode(_ data: Data?) -> [MeetingScreen] {
        guard let data, let screens = try? JSONDecoder().decode([MeetingScreen].self, from: data) else { return [] }
        return screens.sorted { $0.id < $1.id }
    }

    /// Writes the whole index at once, so a reader never sees half of it.
    public static func save(_ screens: [MeetingScreen], to directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(screens.sorted { $0.id < $1.id }).write(to: directory.appendingPathComponent(indexFile), options: .atomic)
    }

    /// Where screen images are saved in a meeting folder.
    public static func folderURL(in directory: URL) -> URL { directory.appendingPathComponent(folder, isDirectory: true) }

    public static func imageURL(_ screen: MeetingScreen, in directory: URL) -> URL {
        folderURL(in: directory).appendingPathComponent(screen.file)
    }
}

/// What the call app shows about screen sharing, read from its window about once a second.
public struct CallShare: Sendable, Equatable {
    /// Someone is sharing, by the call app's own words.
    public var active: Bool
    /// The person sharing, as the call app names them; nil when it doesn't say.
    public var sharer: String?
    /// You are the one sharing: the call window shows only a preview, so the shared display is watched instead.
    public var isSelf: Bool
    /// The title of the call window the share shows in, to find the same window to watch; nil when unknown.
    public var windowTitle: String?
    /// The call page or window could be read on the last pass. False while it can't be, such as when you've switched
    /// your browser to another tab: the share's state is then carried over from the last pass that could read it.
    public var callVisible: Bool
    /// A browser tab you're sharing, as the browser's own sharing bar says; nil when you aren't sharing a tab.
    public var sharedTab: SharedTab?
    /// The call page shows someone else's share in a tile of its own (Meet's presentation), so only that tile is kept,
    /// never the whole browser window.
    public var inTile: Bool
    /// Where that tile is, in screen points, as last found; nil before it's been found.
    public var tile: CGRect?

    public init(active: Bool, sharer: String? = nil, isSelf: Bool = false, windowTitle: String? = nil, callVisible: Bool = true,
                sharedTab: SharedTab? = nil, inTile: Bool = false, tile: CGRect? = nil) {
        self.active = active
        self.sharer = sharer
        self.isSelf = isSelf
        self.windowTitle = windowTitle
        self.callVisible = callVisible
        self.sharedTab = sharedTab
        self.inTile = inTile
        self.tile = tile
    }

    public static let none = CallShare(active: false)

    /// The tab a browser is sharing, read from its sharing bar: "Sharing this tab" in the tab itself, or "Sharing
    /// <title>" with "Share This Tab" in the browser's other tabs.
    public struct SharedTab: Sendable, Equatable {
        /// The browser window the bar was read in, by its title, to find the same window to watch.
        public var windowTitle: String
        /// The shared tab is the one on show in that window, so the window shows what's shared. False while another tab
        /// is on show: a background tab can't be captured from outside the browser, so capture pauses.
        public var visible: Bool
        /// The shared tab's title, when the bar names it.
        public var title: String?

        public init(windowTitle: String, visible: Bool, title: String? = nil) {
            self.windowTitle = windowTitle
            self.visible = visible
            self.title = title
        }
    }
}

/// What an app is capturing through ScreenCaptureKit, as the system log names it: one window, or a whole display.
public enum CapturedSurface: Sendable, Equatable, Hashable {
    case window(UInt32)
    case display(UInt32)
}
