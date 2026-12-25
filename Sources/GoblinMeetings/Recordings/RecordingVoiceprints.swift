import Foundation

/// What Who's This? offers for a recording's voices.
public struct RecordingVoiceHints: Sendable, Equatable {
    /// Who a voice still waiting for a name sounds like, by the name it's shown under.
    public var suggestions: [String: [SpeakerSuggestion]] = [:]
    /// Voices close enough that a meeting would name them. A recording only asks.
    public var likely: [String: String] = [:]
    /// Names to pick from: everyone in People, then the ones given in other recordings.
    public var people: [String] = []
    /// Voices in recordings are remembered, so a name given here is learned.
    public var remembered = false
    /// Remember voices is on, so recordings can have it too.
    public var canRemember = false

    public init() {}

    /// `people` without what this recording taught.
    init(_ voices: [MeetingVoice], names: [String: String], people: [Person]) {
        let open = voices.filter { VoiceMatching.waitsForName($0.label, names: names) }
        // Everyone in People can be in a recording, you included, as in the room. Only what counts as sounding alike is
        // offered: a recording's voices are often strangers, who are all a little like somebody.
        let close = VoiceMatching.match(open, people: people, participants: MeetingParticipants(), inPerson: true, inRecording: true)
        var matches = VoiceMatching.bestPerLane(close, names: names)
            .filter { $0.value.similarity >= VoiceMatching.suggestThreshold }
        for (label, match) in matches where match.named {
            likely[names[label] ?? label] = match.name
            matches[label]?.named = false
        }
        suggestions = VoiceSuggestions.suggestions(MeetingVoices(voices: voices, matches: matches), names: names, people: people, in: "recording")
    }
}

enum RecordingVoiceprints {
    /// Remembering was turned off while they were being made.
    private struct TurnedOff: Error {}

    /// Makes a recording's voiceprints from its transcript and media, once, while voices in recordings are remembered. The
    /// ones there stay until these are saved.
    static func make(_ id: UUID, in store: RecordingStore, pause: @escaping RecordingPause) async throws {
        guard store.remembering != nil, let transcript = await store.transcriptForVoices(id) else { return }
        // shortcut: holds the whole track, as telling the voices apart does and with the same limit. Reading only the
        // stretches used would do, if memory ever matters here.
        let limit = Int(RecordingTranscriber.longestForVoices * MeetingAudio.sampleRate)
        var audio = try await RecordingAudioReader.open(try await store.mediaURL(id))
        var samples: [Float] = []
        while let block = try audio.next() {
            guard samples.count + block.count <= limit else { return }
            samples += block
            try await pause()
        }
        do {
            let voices = try await VoiceStretches.voices(in: transcript.turns, audio: [.system: samples], inPerson: false, spreading: true) { stretch in
                try await pause()
                // Asked again for every voice: after a no, no more voiceprints are made, not even to be dropped.
                guard let options = store.remembering else { throw TurnedOff() }
                return try await options.embed(stretch)
            }
            try Task.checkCancellation()
            try await store.save(voices, from: transcript, for: id)
        } catch is TurnedOff {}
    }
}
