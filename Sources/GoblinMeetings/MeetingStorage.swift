import Foundation
import GoblinCore
import os

/// Where meetings live on disk and what each meeting folder holds. One folder per recording,
/// named "<yyyy-MM-dd HHmmss> <title>"; the folder name is the meeting's ID.
public enum MeetingStorage {
    private static let configuredRoot = OSAllocatedUnfairLock<URL?>(initialState: nil)

    /// `~/Library/Application Support/gob.lin/Meetings`.
    public static var defaultRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("gob.lin/Meetings", isDirectory: true)
    }

    /// The folder new meetings are written to. Set it once at launch to move meetings elsewhere;
    /// readers and writers on any thread see the same value.
    public static var root: URL {
        get { configuredRoot.withLock { $0 } ?? defaultRoot }
        set { configuredRoot.withLock { $0 = newValue.standardizedFileURL } }
    }

    /// Hidden defaults key (`defaults write app.goblin.dictation meetingsDebugAccessibilityLog -bool YES`) that keeps the
    /// raw logs test captures need: each meeting's accessibility.jsonl and the detector's detection.jsonl. Off by default,
    /// since they hold call-window text and every app's mic use.
    public static let debugLogKey = "meetingsDebugAccessibilityLog"
    public static var debugLogging: Bool { UserDefaults.standard.bool(forKey: debugLogKey) }

    /// Adds a timestamped line to a meeting's events.log, after the recording has closed its own handle. Best effort:
    /// a log line is never worth failing the work it describes.
    public static func appendEvent(_ message: String, to directory: URL) {
        let path = directory.appendingPathComponent(eventsFile).path
        // O_APPEND puts each whole line at the end in one write, whichever process (the app, the CLI) writes it.
        let descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        let line = Array("\(ISO8601DateFormatter().string(from: Date())) \(message)\n".utf8)
        _ = line.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
    }


    // File names inside a meeting folder.
    public static let sessionFile = "session.json"
    public static let segmentsFile = "segments.jsonl"
    /// A call's microphone lines transcribed after the call from its audio with the call's sound taken out, which stand
    /// in for the live microphone lines of segments.jsonl; one line per segment, like it. postprocess.json says
    /// whether the transcript used them.
    public static let echoCancelledSegmentsFile = "microphone-echo-cancelled.jsonl"
    /// A call's microphone samples with the call's sound taken out, kept by the live canceller until the meeting is
    /// processed (see `CleanedMicrophone`).
    static let cleanedMicrophoneFile = "microphone-cleaned.f32"
    public static let eventsFile = "events.log"
    /// The call window's raw text, written only with `debugLogging` on.
    public static let accessibilityFile = "accessibility.jsonl"
    public static let muteFile = "mute.jsonl"
    /// Turns attributed to their diarized label (or "You"), before speakers.json names are applied.
    public static let attributedFile = "attributed.json"
    public static let transcriptFile = "transcript.json"
    public static let transcriptMarkdownFile = "transcript.md"
    public static let reportFile = "postprocess.json"
    public static let diarizationFile = "diarization.json"
    /// The speaker model's spans on a call's microphone, written only when more than one person was heard on it.
    public static let microphoneDiarizationFile = "diarization-microphone.json"
    /// Diarized label → the name a person gave that speaker.
    public static let speakersFile = "speakers.json"
    /// Voiceprints of the meeting's voices and what People matched them to, kept only while Remember voices is on.
    public static let voicesFile = "voices.json"
    /// A rerun's new attribution and the names carried onto it, as one file, while they replace attributed.json and
    /// speakers.json; one left behind is finished first by the next run or render.
    public static let relabelFile = "relabel.json"
    /// Participant names read from the call window while recording.
    public static let participantsFile = "participants.json"
    /// Dictation spans in meeting seconds; when present the post-processor reads them instead of
    /// the dictation history, so an exported fixture replays the same way on another machine.
    public static let dictationsFile = "dictations.json"
    /// Written by `MeetingSession` during a recording, one take per line.
    public static let liveDictationsFile = "dictations.jsonl"
    /// Moments marked during the call, one per line: `{"t": <seconds from session start>, "label": "<optional>"}`.
    /// Written by the app while recording (see `MeetingMarks`), read by the meeting's review.
    public static let marksFile = "marks.jsonl"
    /// What the person typed in the expanded Sidekick during the call (see `MeetingTypedNotes`); absent when nothing was.
    public static let typedNotesFile = "typed-notes.md"
    /// Speech the live transcript didn't get to (it fell behind, or the speech model couldn't run), one chunk per
    /// line: `{"track": "system", "startSample": 0, "sampleCount": 16000}`. Processing transcribes them from the audio.
    public static let deferredFile = "deferred.jsonl"
    /// What the person changed after recording: title, star, and what the app learned (interrupted, failure).
    public static let metadataFile = "meeting.json"

    public static func audioFile(_ track: MeetingTrack) -> String { "\(track.fileStem).wav" }
    public static func timingFile(_ track: MeetingTrack) -> String { "\(track.fileStem).timing.jsonl" }

    static let folderDateFormat = "yyyy-MM-dd HHmmss"

    static func newDirectory(title: String, date: Date) throws -> URL {
        try newDirectory(title: title, date: date, in: root)
    }

    /// Creates a fresh folder, never reusing one: a second meeting with the same title in the same
    /// second gets " 2" appended. `make` puts the folder there, and throws `fileWriteFileExists` when the name is taken.
    static func newDirectory(title: String, date: Date, in root: URL, make: (URL) throws -> Void = {
        try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: false)
    }) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = folderDateFormat
        let base = "\(formatter.string(from: date)) \(safeName(title))"
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var name = base
        var suffix = 2
        while true {
            let url = root.appendingPathComponent(name, isDirectory: true)
            do {
                try make(url)
                return url
            } catch CocoaError.fileWriteFileExists {
                name = "\(base) \(suffix)"
                suffix += 1
            }
        }
    }

    /// A title made safe as one path component, with room in the 255 bytes a name can have for a date or an extension.
    static func safeName(_ title: String) -> String {
        let cleaned = title.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.newlines).union(.controlCharacters))
            .joined(separator: "-").trimmingCharacters(in: .whitespaces)
        var trimmed = String(cleaned.drop { $0 == "." }.prefix(80))
        while trimmed.utf8.count > 200 { trimmed.removeLast() }
        return trimmed.isEmpty ? "Meeting" : trimmed
    }

    /// The start date encoded in a folder name, for folders whose session.json never got written.
    static func date(fromFolderName name: String) -> Date? {
        guard name.count >= 17 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = folderDateFormat
        return formatter.date(from: String(name.prefix(17)))
    }

    /// The title encoded in a folder name.
    static func title(fromFolderName name: String) -> String {
        name.count > 18 && date(fromFolderName: name) != nil ? String(name.dropFirst(18)) : name
    }

    /// The developer flag that keeps meeting audio past the retention window, for benchmarking:
    /// the Boolean `meetingsKeepAudio` in gob.lin's defaults domain (`app.goblin.dictation`), set with
    /// `defaults write app.goblin.dictation meetingsKeepAudio -bool true`. Deliberately not in Settings.
    public static let keepAudioDefaultsKey = "meetingsKeepAudio"

    public static var keepAudioFlag: Bool { appDefaults.bool(forKey: keepAudioDefaultsKey) }

    /// Settings › Meeting Recording › Keep audio, for every meeting that isn't set to keep its audio forever.
    public static var audioRetention: MeetingAudioRetention {
        MeetingAudioRetention(stored: appDefaults.string(forKey: MeetingAudioRetention.defaultsKey))
    }

    /// The app's own settings, from the app or from the command line tool.
    static var appDefaults: UserDefaults {
        // Inside the app its own domain is `.standard`; a suite named after the app's own bundle ID does not work.
        Bundle.main.bundleIdentifier == GoblinMetadata.bundleIdentifier
            ? .standard : (UserDefaults(suiteName: GoblinMetadata.bundleIdentifier) ?? .standard)
    }
}
