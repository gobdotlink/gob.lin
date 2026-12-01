import Foundation

/// A meeting shortcut as a key event: Control and Option held, no Command or Shift, and the key that types its letter
/// in the current layout. Caps Lock, fn and the numeric-pad flag don't matter.
public enum MeetingShortcut {
    // NSEvent.ModifierFlags raw values, kept here so the rule is testable without AppKit events.
    public static let shift: UInt = 1 << 17
    public static let control: UInt = 1 << 18
    public static let option: UInt = 1 << 19
    public static let command: UInt = 1 << 20

    /// `letterKeyCode` is the key that types `letter` in the current layout; `characters` is the event's characters
    /// with no modifiers applied, which also catches the letter on a layout whose key code differs.
    public static func matches(keyCode: UInt16, charactersIgnoringModifiers characters: String?, modifierFlags: UInt,
                               letter: String, letterKeyCode: UInt16) -> Bool {
        let held = modifierFlags & (shift | control | option | command)
        guard held == control | option else { return false }
        return keyCode == letterKeyCode || characters?.lowercased() == letter
    }
}

/// ⌃⌥M, Mark This.
public enum MeetingMarkShortcut {
    public static let shift = MeetingShortcut.shift
    public static let control = MeetingShortcut.control
    public static let option = MeetingShortcut.option
    public static let command = MeetingShortcut.command
    /// ANSI M, for a layout that can't be read.
    public static let ansiKeyCode: UInt16 = 46

    public static func matches(keyCode: UInt16, charactersIgnoringModifiers characters: String?, modifierFlags: UInt,
                               mKeyCode: UInt16 = ansiKeyCode) -> Bool {
        MeetingShortcut.matches(keyCode: keyCode, charactersIgnoringModifiers: characters, modifierFlags: modifierFlags,
                                letter: "m", letterKeyCode: mKeyCode)
    }
}

/// ⌃⌥R, which starts or stops a recording from any app.
public enum MeetingRecordShortcut {
    /// ANSI R, for a layout that can't be read.
    public static let ansiKeyCode: UInt16 = 15

    public enum Action: Equatable, Sendable {
        case stop
        /// The call app on the mic.
        case recordCall
        /// The room, from the mic alone.
        case recordConversation
        /// A recording is starting or still closing, or Meetings is off.
        case nothing
    }

    /// A press stops what records; otherwise it records the call on the mic, else the room. `canStart` carries
    /// Meetings being on and nothing starting or closing.
    public static func action(isRecording: Bool, canStart: Bool, callOnMic: Bool) -> Action {
        if isRecording { return .stop }
        guard canStart else { return .nothing }
        return callOnMic ? .recordCall : .recordConversation
    }

    public static func matches(keyCode: UInt16, charactersIgnoringModifiers characters: String?, modifierFlags: UInt,
                               rKeyCode: UInt16 = ansiKeyCode) -> Bool {
        MeetingShortcut.matches(keyCode: keyCode, charactersIgnoringModifiers: characters, modifierFlags: modifierFlags,
                                letter: "r", letterKeyCode: rKeyCode)
    }
}
