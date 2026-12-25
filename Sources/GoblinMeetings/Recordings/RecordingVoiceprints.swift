import Foundation

/// Who People says a recording's voices are, and what Who's This? offers for the rest.
public struct RecordingVoiceHints: Sendable, Equatable {
    /// Who a voice still waiting for a name sounds like, by the name it's shown under.
    public var suggestions: [String: [SpeakerSuggestion]] = [:]
    /// Voice label → who it is for sure, for voices nobody decided about. Shown as their name, and never saved or learned.
    public var recognized: [String: String] = [:]
    /// Who a voice may well be, by the name it's shown under: close, but not enough to name it without asking.
    public var likely: [String: String] = [:]
    /// Names to pick from: everyone in People, then the ones given in other recordings.
    public var people: [String] = []
    /// Voices in recordings are remembered, so a name given here is learned.
    public var remembered = false
    /// Remember voices is on, so recordings can have it too.
    public var canRemember = false

    public init() {}

    /// `given` is what the person decided, and `people` is without what this recording taught.
    init(_ voices: [MeetingVoice], given: [String: String], people: [Person]) {
        // A voice whose name was taken away names itself, and so keeps guesses off any voice joined to it.
        let open = voices.filter { voice in
            let lane = given[voice.label] ?? voice.label
            return given[lane] != lane && MeetingTimeline.isUnnamed(lane)
        }
        // Everyone in People can be in a recording, you included, as in the room. Only what counts as sounding alike is
        // offered: a recording's voices are often strangers, who are all a little like somebody.
        let close = VoiceMatching.match(open, people: people, participants: MeetingParticipants(), inPerson: true, inRecording: true)
        var matches = VoiceMatching.bestPerLane(close, names: given)
            .filter { $0.value.similarity >= VoiceMatching.suggestThreshold }
        for (label, match) in matches {
            // The lane's own label can have been joined to another since.
            let lane = given[label] ?? label, joined = ([lane] + given.keys).filter { (given[$0] ?? $0) == lane }
            // Only the voice the others were joined to can name them all: joining can be how one of them lost that name.
            guard match.named, joined.contains(lane), let own = close[lane], own.named, own.personID == match.personID else {
                likely[lane] = match.name
                matches[label]?.named = false
                continue
            }
            // Every voice joined to it too, also one that said too little for a voiceprint.
            for joined in joined { recognized[joined] = match.name }
        }
        suggestions = VoiceSuggestions.suggestions(MeetingVoices(voices: voices, matches: matches),
                                                   names: given.merging(recognized) { $1 }, people: people, in: "recording")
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
