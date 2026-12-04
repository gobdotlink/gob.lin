#if os(macOS)
import CoreGraphics
import Foundation

/// Whether macOS lets gob.lin record the screen (System Settings › Privacy & Security › Screen & System Audio
/// Recording), which watching a shared screen needs. Like System Audio Recording, a switch turned on in System
/// Settings may only take effect once gob.lin is reopened, so the app offers Quit & Reopen after sending someone there.
public enum ScreenCaptureAccess {
    /// Asks without prompting.
    public static var isGranted: Bool { CGPreflightScreenCaptureAccess() }

    /// Shows macOS's prompt the first time; after that it shows nothing and returns whether access is on.
    @discardableResult
    public static func request() -> Bool { CGRequestScreenCaptureAccess() }

    /// The System Settings pane that holds the switch.
    public static let settingsURL = SystemAudioPermission.settingsURL
}
#endif
