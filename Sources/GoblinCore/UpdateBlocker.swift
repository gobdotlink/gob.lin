/// What keeps gob.lin from relaunching into an update right now, so the person is told the one thing to do.
/// Only work a relaunch would lose, or a copy that can't replace itself, blocks an update.
public enum UpdateBlocker: String, Sendable {
    case quitting, dictating, unsavedHistory, notInstalled

    /// The first that applies, in the order the person would deal with them.
    public static func first(quitting: Bool, dictating: Bool, unsavedHistory: Bool, notInstalled: Bool) -> UpdateBlocker? {
        if quitting { return .quitting }
        if notInstalled { return .notInstalled }
        if dictating { return .dictating }
        if unsavedHistory { return .unsavedHistory }
        return nil
    }

    public var message: String {
        switch self {
        case .quitting: "gob.lin is quitting. Open it again to install the update."
        case .dictating: "Finish this dictation, then install the update."
        case .unsavedHistory: "Some dictations haven’t been saved. Retry or copy them in History, then install the update."
        case .notInstalled: "I can’t update myself from this folder. Move gob.lin to Applications, open it from there, and try again."
        }
    }
}
