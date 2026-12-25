import AVFoundation
import Foundation

/// A recording's sound as 16 kHz mono samples on its playback clock, decoded a little at a time as it's asked for: sample
/// 0 is where playback starts, whatever the file does before anyone speaks.
struct RecordingAudioReader {
    private let url: URL
    private let reader: AVAssetReader
    private let output: AVAssetReaderOutput
    private var clock = Clock()

    /// How far into the recording it has read.
    var seconds: Double { Double(clock.position) / MeetingAudio.sampleRate }

    static func open(_ url: URL) async throws -> RecordingAudioReader {
        let name = url.lastPathComponent
        let asset = RecordingMedia.asset(url)
        let tracks = try await RecordingMedia.audioTracks(of: asset)
        guard let track = tracks.first else { throw RecordingError.nothingToPlay(name) }
        guard try await track.load(.isDecodable) else { throw RecordingError.unsupported(name, await RecordingMedia.kind(of: track)) }
        let reader = try AVAssetReader(asset: asset)
        // It resamples and mixes the channels down itself, follows the file's edits and fills the ones that hold nothing.
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: MeetingAudio.sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ]
        let output = tracks.count == 1 ? AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            : AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw RecordingError.unsupported(name, await RecordingMedia.kind(of: track)) }
        reader.add(output)
        guard reader.startReading() else { throw RecordingError.damaged(name, at: nil) }
        return RecordingAudioReader(url: url, reader: reader, output: output)
    }

    /// The samples after the ones before, about half a second of them; nil at the end. Throws where a damaged file stops
    /// decoding.
    mutating func next() throws -> [Float]? {
        while true {
            if let samples = clock.next() { return samples }
            let decoded = try autoreleasepool { () -> (samples: [Float], time: Double)? in
                guard let buffer = output.copyNextSampleBuffer() else { return nil }
                let samples = try buffer.withAudioBufferList { list, _ in
                    // Channels mixed together can go past full scale, which the speech engine refuses, and a broken float
                    // file can hold what isn't a number.
                    list.first.map { UnsafeMutableBufferPointer<Float>($0).map { $0.isFinite ? max(-1, min(1, $0)) : 0 } } ?? []
                }
                return (samples, buffer.presentationTimeStamp.seconds)
            }
            guard let decoded else {
                guard reader.status != .completed else { return nil }
                // A disk that was unplugged stops the reading too.
                guard FileManager.default.fileExists(atPath: url.path) else { throw RecordingError.mediaMissing(url.lastPathComponent) }
                throw RecordingError.damaged(url.lastPathComponent, at: seconds)
            }
            clock.place(decoded.samples, at: decoded.time)
        }
    }

    /// Hands decoded samples on at their own times: silence where none came, at most a second of it at once so a long
    /// hole takes no memory, and nothing twice.
    struct Clock {
        /// The next sample's place.
        private(set) var position = 0
        private var held: (start: Int, samples: [Float])?
        /// Times are rounded, so samples this close to their place follow straight on.
        private static let tolerance = 160  // 10 ms

        mutating func place(_ samples: [Float], at seconds: Double) {
            guard !samples.isEmpty else { return }
            // A time that isn't one follows on from the samples before.
            held = (Int(exactly: (seconds * MeetingAudio.sampleRate).rounded()) ?? position, samples)
        }

        mutating func next() -> [Float]? {
            guard let held else { return nil }
            let hole = held.start - position
            var samples = held.samples
            if hole > Self.tolerance {
                samples = [Float](repeating: 0, count: min(hole, Int(MeetingAudio.sampleRate)))
            } else {
                if hole < -Self.tolerance { samples.removeFirst(min(-hole, samples.count)) }
                self.held = nil
            }
            position += samples.count
            return samples
        }
    }
}
