import CryptoKit
import FluidAudio
import Foundation
import GoblinEngines
import os

/// The after-call speaker model on one track. However its audio is cut up, it gives the same spans.
/// Only one caller at a time may use it.
final class SpeakerPass: @unchecked Sendable {
    /// A minute at a time: `processComplete` gives the same spans, but holds the whole track's features, a third of a
    /// gigabyte per recorded hour.
    private static let stride = 960_000

    /// Gives the model the next samples, or with nil the end, and returns how likely each of eight voices is to be
    /// talking in each 10 ms it has now decided.
    private let model: ([Float]?) throws -> [Float]
    /// The samples heard so far, and their hash.
    private(set) var heard = 0
    private var hash = SHA256()
    /// Whether each voice is talking in each 10 ms: all that spans are made from, a quarter the size of the likelihoods.
    private var talking: [Bool] = []

    init(model: @escaping ([Float]?) throws -> [Float]) { self.model = model }

    /// The model from gob.lin's folder, downloaded and checked by now.
    static func load(preset: String) async throws -> SpeakerPass {
        let config = MeetingSpeakerModel.config(preset: preset)
        let models = try await Nemotron3Models.load(config: config, directory: MeetingSpeakerModel.files(preset: preset).directory,
                                                    computeUnits: MeetingSpeakerModel.computeUnits)
        let diarizer = Nemotron3Diarizer(config: config, models: models)
        return SpeakerPass { samples in
            guard let samples else { return try diarizer.finishStream().flatMap(\.probabilities) }
            diarizer.appendAudio(samples)
            return try diarizer.processBufferedAudio().flatMap(\.probabilities)
        }
    }

    func hear(_ samples: [Float]) throws {
        talking += try model(samples).map { $0 > 0.5 }
        samples.withUnsafeBytes { hash.update(bufferPointer: $0) }
        heard += samples.count
    }

    /// Everything heard so far is, bit for bit, how `track` begins.
    func began(_ track: [Float]) -> Bool {
        heard <= track.count && track.withUnsafeBytes {
            SHA256.hash(data: UnsafeRawBufferPointer(rebasing: $0[..<(heard * MemoryLayout<Float>.stride)]))
        } == hash.finalize()
    }

    /// Hears the rest of `track`, then says who spoke when in all of it.
    func finish(_ track: [Float], pause: RecordingPause = {}) async throws -> [DiarizedSpan] {
        while heard < track.count {
            try await pause()
            try hear(Array(track[heard..<min(heard + Self.stride, track.count)]))
        }
        talking += try model(nil).map { $0 > 0.5 }
        return Nemotron3Diarizer.segments(probabilities: talking.map { $0 ? 1 : 0 }, frameCount: talking.count / 8, threshold: 0.5)
            .map { DiarizedSpan(speaker: $0.speakerIndex, start: Double($0.startSeconds), end: Double($0.endSeconds)) }
    }
}

/// The after-call speaker pass, begun while the recording runs, so little of it is left at Stop. It hears the tracks
/// that pass will read, half a minute at a time, each a background job on the speech gate: none starts during a
/// dictation, and never two at once.
///
/// After Stop a track carries on from where this got to, if everything heard is exactly how the saved track begins. How
/// far that is changes only the wait. Any other track is heard from its start, as it is without this.
public final class EarlySpeakerPass: Sendable {
    /// One step of the `offline` model, so a turn on the gate runs it once at most.
    static let piece = 435_200
    /// Sound waiting for its turn on one track, five minutes of it. Past that the rest is left for after Stop.
    static let mostWaiting = 300 * Int(MeetingAudio.sampleRate)

    private struct State {
        var waiting: [MeetingTrack: [Float]] = [:]
        var passes: [MeetingTrack: SpeakerPass] = [:]
        var worker: Task<Void, Never>?
        var stopped = false
    }

    let preset: String
    private let gate: SpeechPriorityGate
    private let load: @Sendable () async throws -> SpeakerPass
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Nil where the speaker model doesn't fit beside a recording or isn't downloaded yet.
    public convenience init?(gate: SpeechPriorityGate) {
        guard MeetingSpeakerModel.fitsAlongside else { return nil }
        let preset = MeetingPostProcessOptions.defaultPreset
        self.init(gate: gate, preset: preset) {
            _ = try await MeetingSpeakerModel.files(preset: preset).ensureAvailable()
            return try await SpeakerPass.load(preset: preset)
        }
    }

    init(gate: SpeechPriorityGate, preset: String, load: @escaping @Sendable () async throws -> SpeakerPass) {
        self.gate = gate
        self.preset = preset
        self.load = load
    }

    /// How much of each track the model has heard.
    var heard: [MeetingTrack: Int] { state.withLock { $0.passes.mapValues(\.heard) } }

    /// The track from the recording's start, exactly as processing will read it.
    func append(_ samples: [Float], to track: MeetingTrack) {
        state.withLock { state in
            guard !state.stopped else { return }
            state.waiting[track, default: []] += samples
            let waiting = state.waiting[track]?.count ?? 0
            if waiting > Self.mostWaiting {
                state.stopped = true
                state.waiting = [:]
            } else if waiting >= Self.piece, state.worker == nil {
                state.worker = Task(priority: .utility) { await self.listen() }
            }
        }
    }

    /// Hears no more. What it has heard is kept for `continuing`, and goes with this object.
    func stop() {
        state.withLock {
            $0.stopped = true
            $0.waiting = [:]
            $0.worker?.cancel()
        }
    }

    /// `diarizer`, but a track this has begun to hear carries on from there.
    func continuing(_ diarizer: @escaping MeetingDiarizer) -> MeetingDiarizer {
        { samples, log in
            self.stop()
            await self.state.withLock { $0.worker }?.value
            guard let pass = self.take(samples) else { return try await diarizer(samples, log) }
            log("telling voices apart from \(pass.heard / Int(MeetingAudio.sampleRate)) s on, the rest was done while recording")
            let start = Date()
            do {
                return DiarizationResult(spans: try await pass.finish(samples), diarizeSeconds: Date().timeIntervalSince(start))
            } catch where !(error is CancellationError) {
                log("starting the voices again: \(error.localizedDescription)")
                return try await diarizer(samples, log)
            }
        }
    }

    /// The pass that has heard the most of how `samples` begins, for one caller only.
    private func take(_ samples: [Float]) -> SpeakerPass? {
        let passes = state.withLock { $0.passes }
        guard let track = passes.filter({ $0.value.began(samples) }).max(by: { $0.value.heard < $1.value.heard })?.key else { return nil }
        return state.withLock { $0.passes.removeValue(forKey: track) }
    }

    private func listen() async {
        do {
            while let (track, samples) = next() {
                var pass = state.withLock { $0.passes[track] }
                if pass == nil {
                    try await gate.waitForQuiet()
                    let made = try await load()
                    state.withLock { $0.passes[track] = made }
                    pass = made
                }
                try await gate.runBackground { try pass?.hear(samples) }
            }
        } catch is CancellationError {
        } catch {
            // The model may have failed halfway through a step, so nothing it heard is used.
            stop()
            state.withLock { $0.passes = [:] }
        }
    }

    /// The next piece, or nil, with the worker over, when no track has a whole one.
    private func next() -> (MeetingTrack, [Float])? {
        state.withLock { state in
            guard let track = state.waiting.first(where: { $0.value.count >= Self.piece })?.key else {
                state.worker = nil
                return nil
            }
            defer { state.waiting[track]?.removeFirst(Self.piece) }
            return state.waiting[track].map { (track, Array($0.prefix(Self.piece))) }
        }
    }
}
