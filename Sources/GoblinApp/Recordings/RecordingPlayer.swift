import AVKit
import Combine
import GoblinMeetings
import Observation
import SwiftUI

/// Plays a recording, sound or video, from one playhead that the video, the strip, the transcript, the pictures and the
/// summary share. It opens paused and only plays when asked. AVKit's own controls drive the same `AVPlayer`, so what's
/// here is read back from it.
@Observable @MainActor final class RecordingPlayer {
    /// A point in the summary, a picture or a match plays from this much before it, so there's a moment to catch on.
    static let lead = 1.5

    /// Seconds into the recording, ten times a second while it plays. Only small leaf views read it.
    private(set) var time = 0.0
    private(set) var playing = false
    private(set) var isLoaded = false
    /// Has been played or moved since it was opened.
    private(set) var started = false
    /// The system shows the video over other windows, so the page needn't.
    var inPictureInPicture = false
    /// The paragraph being said and the picture on show at the playhead. They change every few seconds, so rows watch
    /// these rather than the time. Nil until playback has been somewhere.
    private(set) var line: UUID?
    private(set) var picture: Int?

    @ObservationIgnored private(set) lazy var av = AVPlayer()
    @ObservationIgnored private var url: URL?
    @ObservationIgnored private var ticker: Any?
    @ObservationIgnored private var status: AnyCancellable?
    /// Seeks still on their way; the player reports old times until they land.
    @ObservationIgnored private var seeking = 0
    @ObservationIgnored private var lines: [Stretch<UUID>] = []
    @ObservationIgnored private var visits: [Stretch<Int>] = []

    struct Stretch<ID> {
        var id: ID
        var start: Double
        var end: Double
    }

    /// Opens the media, paused at `start`. The same file again changes nothing.
    func load(_ url: URL?, at start: Double = 0) {
        guard url != self.url else { return }
        close()
        guard let url else { return }
        self.url = url
        av.replaceCurrentItem(with: AVPlayerItem(asset: RecordingMedia.asset(url)))
        ticker = av.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] now in
            MainActor.assumeIsolated { self?.tick(now.seconds) }
        }
        status = av.publisher(for: \.timeControlStatus).receive(on: RunLoop.main).sink { [weak self] status in
            MainActor.assumeIsolated {
                let now = status != .paused
                if let self, self.playing != now { self.playing = now }
            }
        }
        isLoaded = true
        if start > 0 { seek(start) }
    }

    /// Stops and lets go of the file.
    func close() {
        guard url != nil else { return }
        if let ticker { av.removeTimeObserver(ticker) }
        ticker = nil
        status = nil
        av.pause()
        av.replaceCurrentItem(with: nil)
        url = nil
        seeking = 0
        playing = false
        isLoaded = false
        started = false
        inPictureInPicture = false
        time = 0
        line = nil
        picture = nil
    }

    /// What `line` and `picture` are looked up in.
    func follow(_ turns: [TranscriptTurn], _ moments: [RecordingMoment]) {
        // A line stays the current one through a short pause after it.
        lines = turns.map { Stretch(id: $0.id, start: $0.start, end: $0.end + 2) }.sorted { $0.start < $1.start }
        // A picture kept from playback is a point in time, and would hide the one still showing.
        visits = moments.flatMap { moment in
            moment.spans.filter { $0.end > $0.start }.map { Stretch(id: moment.id, start: $0.start, end: $0.end) }
        }.sorted { $0.start < $1.start }
        place()
    }

    func play(from seconds: Double) {
        guard isLoaded else { return }
        seek(seconds)
        av.play()
    }

    func toggle() {
        guard isLoaded else { return }
        if playing { return av.pause() }
        // Play at the very end starts over, as every player does.
        if let end = av.currentItem?.duration.seconds, end.isFinite, time >= end - 0.15 { seek(0) }
        av.play()
    }

    func pause() { av.pause() }

    func skip(_ seconds: Double) { seek(time + seconds) }

    /// Moves the playhead, playing on if it was playing. `exact` is off while scrubbing, where keeping up matters more.
    func seek(_ seconds: Double, exact: Bool = true) {
        guard isLoaded else { return }
        let end = av.currentItem?.duration.seconds ?? .nan
        let target = max(0, end.isFinite && end > 0 ? min(seconds, end) : seconds)
        time = target
        place()
        // Scrubbing drops a step rather than queueing seeks behind a slow one; the last one on release is exact.
        if !exact, seeking > 0 { return }
        let slack = exact ? CMTime.zero : CMTime(value: 1, timescale: 4)
        seeking += 1
        let file = url
        av.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: slack, toleranceAfter: slack) { [weak self] _ in
            Task { @MainActor in if let self, self.url == file { self.seeking = max(0, self.seeking - 1) } }
        }
    }

    private func tick(_ now: Double) {
        guard seeking == 0, now.isFinite, abs(now - time) > 0.01 else { return }
        time = now
        place()
    }

    private func place() {
        if !started, time > 0 || playing { started = true }
        let nowLine = started ? Self.showing(lines, at: time) : nil, nowPicture = started ? Self.showing(visits, at: time) : nil
        if nowLine != line { line = nowLine }
        if nowPicture != picture { picture = nowPicture }
    }

    /// What's on at `time`: the last stretch to start by then, unless it ended. `stretches` are sorted by start.
    static func showing<ID>(_ stretches: [Stretch<ID>], at time: Double) -> ID? {
        var low = 0, high = stretches.count
        while low < high {
            let middle = (low + high) / 2
            // A seek can land a hair before the time it was asked for.
            if stretches[middle].start <= time + 0.05 { low = middle + 1 } else { high = middle }
        }
        return low > 0 && time < stretches[low - 1].end ? stretches[low - 1].id : nil
    }
}
