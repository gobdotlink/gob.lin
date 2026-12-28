import AVKit
import Combine
import GoblinMeetings
import Observation
import SwiftUI

/// Plays a recording, sound or video, from one playhead that the video, the strip, the transcript, the pictures and the
/// summary share. It opens paused and only connects to YouTube when asked to play.
@Observable @MainActor final class RecordingPlayer {
    /// A point in the summary, a picture or a match plays from this much before it, so there's a moment to catch on.
    static let lead = 1.5

    /// Seconds into the recording, ten times a second while it plays. Only small leaf views read it.
    private(set) var time = 0.0
    private(set) var playing = false
    private(set) var isLoaded = false
    private(set) var youTubeID: String?
    private(set) var youTube: RecordingYouTube?
    private(set) var youTubeFailed = false
    /// YouTube played to its own end, which can be a little off the saved length.
    @ObservationIgnored private(set) var youTubeEnded = false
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
    /// Where YouTube was last sent, until it says it's there or had a second to be.
    @ObservationIgnored private var settling: (target: Double, until: ContinuousClock.Instant)?
    /// A time from elsewhere, held back until then.
    @ObservationIgnored private var late: Task<Void, Never>?
    @ObservationIgnored private var lines: [Stretch<UUID>] = []
    @ObservationIgnored private var visits: [Stretch<Int>] = []

    struct Stretch<ID> {
        var id: ID
        var start: Double
        var end: Double
    }

    /// Opens the media, paused at `start`, or where it was when its media was fetched again or went. The same file again
    /// changes nothing.
    func load(_ url: URL?, youTubeID: String? = nil, at start: Double = 0) {
        guard url != self.url || youTubeID != self.youTubeID else { return }
        let wasStarted = started, start = wasStarted ? time : start
        close()
        started = wasStarted
        guard let url else {
            self.youTubeID = youTubeID
            if youTubeID != nil || wasStarted, start < Double(Int.max) { time = max(0, start) }
            if wasStarted { place() }
            return
        }
        self.url = url
        av.replaceCurrentItem(with: AVPlayerItem(asset: RecordingMedia.asset(url)))
        ticker = av.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] now in
            MainActor.assumeIsolated { self?.tick(now.seconds) }
        }
        status = av.publisher(for: \.timeControlStatus).receive(on: RunLoop.main).sink { [weak self] status in
            MainActor.assumeIsolated {
                let now = status != .paused
                if let self, self.url == url, self.playing != now { self.playing = now }
            }
        }
        isLoaded = true
        if start > 0 { seek(start) } else if wasStarted { place() }
    }

    /// Where YouTube starts once it's asked to play. This doesn't contact it.
    func cue(_ seconds: Double) {
        guard youTubeID != nil, youTube == nil, seconds.isFinite else { return }
        time = max(0, seconds)
        // The very start counts too.
        started = true
        place()
    }

    /// Stops and lets go of the file.
    func close() {
        youTube?.close()
        youTube = nil
        settle()
        youTubeID = nil
        youTubeFailed = false
        youTubeEnded = false
        if url != nil {
            if let ticker { av.removeTimeObserver(ticker) }
            ticker = nil
            status = nil
            av.pause()
            av.replaceCurrentItem(with: nil)
            url = nil
        }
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
        if let youTubeID, !youTubeFailed {
            settle()
            updateYouTube(max(0, seconds), playing: true)
            settling = (time, .now + .seconds(1))
            if let youTube { return youTube.play(from: time) }
            youTube = RecordingYouTube(videoID: youTubeID, start: time, onTime: { [weak self] time, playing, ended in
                self?.updateYouTube(time, playing: playing, ended: ended)
            }, onFailure: { [weak self] in self?.failYouTube() })
            return
        }
        guard isLoaded else { return }
        seek(seconds)
        av.play()
    }

    func updateYouTube(_ seconds: Double, playing: Bool, ended: Bool = false) {
        guard youTubeID != nil, !youTubeFailed, seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return }
        late?.cancel()
        // Just after a seek it can still say where it was, and a second skip would count from there. Nothing more comes
        // when that's really where it stopped, as at the end, so it still counts a little later.
        if let settling, abs(seconds - settling.target) >= 1.5, .now < settling.until {
            late = Task { [weak self] in
                try? await Task.sleep(until: settling.until)
                if !Task.isCancelled { self?.updateYouTube(seconds, playing: playing, ended: ended) }
            }
            return
        }
        settle()
        youTubeEnded = ended
        self.playing = playing
        time = seconds
        place()
    }

    private func settle() {
        late?.cancel()
        late = nil
        settling = nil
    }

    func failYouTube() {
        youTube?.close()
        youTube = nil
        settle()
        playing = false
        youTubeFailed = true
    }

    func toggle() {
        if playing { return pause() }
        guard isLoaded else { return }
        // Play at the very end starts over, as every player does.
        if let end = av.currentItem?.duration.seconds, end.isFinite, time >= end - 0.15 { seek(0) }
        av.play()
    }

    func pause() {
        if let youTube {
            youTube.pause()
            playing = false
        } else if isLoaded { av.pause() }
    }

    func skip(_ seconds: Double) {
        // Before YouTube is loaded, this moves where it starts.
        if youTubeID != nil, youTube == nil, !youTubeFailed { cue(time + seconds) } else { seek(time + seconds) }
    }

    /// Moves the playhead, playing on if it was playing. `exact` is off while scrubbing, where keeping up matters more.
    func seek(_ seconds: Double, exact: Bool = true) {
        if youTube != nil {
            // Send a drag only on release. Playing a new time also resumes a paused web player.
            guard exact else { return }
            let resume = playing
            play(from: seconds)
            if !resume { pause() }
            return
        }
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
        guard url != nil, seeking == 0, now.isFinite, abs(now - time) > 0.01 else { return }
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
