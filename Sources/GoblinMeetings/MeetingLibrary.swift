import Foundation

/// The app's view of `MeetingStore`: every read of a meeting folder goes through the store.
public struct MeetingLibrary: Sendable {
    public let store: MeetingStore
    /// People known by voice, beside the meetings.
    public let people: PeopleStore
    /// Remember voices, the voice model and People: the live names use the same as the after-call pass.
    public let voices: MeetingVoiceOptions

    /// `modelDownload` hears the speaker model's one-time download, as `MeetingPostProcessOptions` describes;
    /// `transcribeLater` transcribes what the live transcript left for after the call; `rememberVoices` is read at each
    /// run, and `voiceModelDownload` hears the voice model's.
    public init(root: URL = MeetingStorage.root, modelDownload: (@Sendable (Double?) -> Void)? = nil,
                transcribeLater: MeetingLateTranscriber? = nil, rememberVoices: @escaping @Sendable () -> Bool = { false },
                voiceModelDownload: (@Sendable (Double?) -> Void)? = nil, exportLedger: LibraryExportLedger? = nil) {
        let people = PeopleStore(meetingsRoot: root)
        self.people = people
        var options = MeetingPostProcessOptions(modelDownload: modelDownload, transcribeLater: transcribeLater)
        voices = MeetingVoiceOptions(enabled: rememberVoices, embed: VoiceprintEmbedder.lazy(download: voiceModelDownload), people: people)
        options.voices = voices
        store = MeetingStore(root: root, options: options, exportLedger: exportLedger)
    }

    public func list() async -> [MeetingSummary] { await store.list() }
}
