import CoreAudio
import Foundation
import Testing
@testable import GoblinMeetings

// MARK: Which processes a call app's tap hears

@Test func theCallAppsProcessesAreGroupedFromTheSnapshotGivenNotTheOnesTheCallStartedWith() {
    let helium = AudioClientApp.Running(bundleID: "net.imput.helium", name: "Helium", pid: 100)
    let main = process(10, pid: helium.pid, bundleID: helium.bundleID)
    // The helper that held the mic when the call was found has ended; a new one plays the call once you're let in.
    let newHelper = process(31, pid: 131, bundleID: "net.imput.helium.helper", playing: true)
    let renderer = process(32, pid: 132, bundleID: "net.imput.helium.helper.renderer")
    let otherApp = process(40, pid: 400, bundleID: "com.spotify.client", playing: true)
    let parents: [pid_t: pid_t] = [newHelper.pid: helium.pid, renderer.pid: helium.pid]

    let heard = SystemAudioRecovery.callAppProcesses(bundleIDs: ["net.imput.helium.helper", "net.imput.helium"],
                                                     processes: [otherApp, renderer, newHelper, main],
                                                     running: [helium]) { parents[$0] }

    #expect(heard.map(\.objectID) == [10, 31, 32])
}

@Test func aHelperAnotherBrowserSharesIsHeardOnlyUnderTheAppThatLaunchedIt() {
    let dia = AudioClientApp.Running(bundleID: "company.thebrowser.dia", name: "Dia", pid: 100)
    let diaAudio = process(11, pid: 101, bundleID: "company.thebrowser.browser.helper", playing: true)
    // Arc names its helpers the same way; Arc isn't the call app, so it isn't in `running`.
    let arcShared = process(15, pid: 202, bundleID: "company.thebrowser.browser.helper", playing: true)
    let parents: [pid_t: pid_t] = [diaAudio.pid: dia.pid, arcShared.pid: 200]

    let heard = SystemAudioRecovery.callAppProcesses(bundleIDs: ["company.thebrowser.dia", "company.thebrowser.browser.helper"],
                                                     processes: [diaAudio, arcShared], running: [dia]) { parents[$0] }

    #expect(heard.map(\.objectID) == [11])
}

@Test func anArcCallLeavesOutDiasHelpersThatShareItsBundleID() {
    // Every known browser is listed, so a Dia helper finds Dia as its parent rather than falling to the shared prefix.
    #expect(SystemAudioRecovery.hostBundleIDs(for: ["company.thebrowser.Browser", "company.thebrowser.browser.helper"])
        .contains("company.thebrowser.dia"))
    let arc = AudioClientApp.Running(bundleID: "company.thebrowser.Browser", name: "Arc", pid: 200)
    let dia = AudioClientApp.Running(bundleID: "company.thebrowser.dia", name: "Dia", pid: 100)
    let arcHelper = process(21, pid: 201, bundleID: "company.thebrowser.browser.helper", playing: true)
    let diaRenderer = process(12, pid: 102, bundleID: "company.thebrowser.browser.helper.renderer", playing: true)
    let parents: [pid_t: pid_t] = [arcHelper.pid: arc.pid, diaRenderer.pid: dia.pid]

    let heard = SystemAudioRecovery.callAppProcesses(bundleIDs: ["company.thebrowser.Browser", "company.thebrowser.browser.helper"],
                                                     processes: [arcHelper, diaRenderer], running: [arc, dia]) { parents[$0] }

    #expect(heard.map(\.objectID) == [21])
}

// MARK: What a quiet tap means

@Test func aCallAppPlayingNothingKeepsItsTapHoweverLongItsQuiet() {
    // Waiting in a meeting's lobby: the tap hears the browser, which plays nothing, so nothing arrives.
    let current = [process(10, pid: 100, bundleID: "net.imput.helium"), process(11, pid: 101, bundleID: "net.imput.helium.helper")]
    for quiet in [3.0, 10, 600] {
        #expect(SystemAudioRecovery.verdict(quiet: quiet, lost: false, tapped: [10, 11], current: current) == .appSilent)
    }
    // Even once one of the processes it was built on has gone.
    #expect(SystemAudioRecovery.verdict(quiet: 600, lost: true, tapped: [10, 11, 12], current: current) == .appSilent)
}

@Test func aCallAppPlayingFromAProcessTheTapDoesntHearIsJudgedANewProcessAtOnce() {
    // Let in: the helper the tap was built on has gone and a new one plays the call.
    let current = [process(10, pid: 100, bundleID: "net.imput.helium"),
                   process(31, pid: 131, bundleID: "net.imput.helium.helper", playing: true)]
    #expect(SystemAudioRecovery.verdict(quiet: 0, lost: false, tapped: [10, 11], current: current) == .newProcessPlaying)
    #expect(SystemAudioRecovery.verdict(quiet: 30, lost: true, tapped: [10, 11], current: current) == .newProcessPlaying)
    // Once rebuilt on it, the same processes are fine.
    #expect(SystemAudioRecovery.verdict(quiet: 0, lost: false, tapped: [10, 31], current: current) == .fine)
}

@Test func aTapHeardPlayingThatDeliversNothingIsAStall() {
    let current = [process(11, pid: 101, bundleID: "net.imput.helium.helper", playing: true)]
    #expect(SystemAudioRecovery.verdict(quiet: 2.9, lost: false, tapped: [11], current: current) == .fine)
    #expect(SystemAudioRecovery.verdict(quiet: 3, lost: false, tapped: [11], current: current) == .stalled)
    // Once the controller's been told, a stalled tap is tried less often.
    #expect(SystemAudioRecovery.verdict(quiet: 5, lost: true, tapped: [11], current: current) == .fine)
    #expect(SystemAudioRecovery.verdict(quiet: 10, lost: true, tapped: [11], current: current) == .stalled)
}

@Test func aWholeSystemTapThatDeliversNothingIsAStall() {
    // Tapping everything there's no app to ask; such a tap calls back even in silence.
    #expect(SystemAudioRecovery.verdict(quiet: 1, lost: false, tapped: [], current: nil) == .fine)
    #expect(SystemAudioRecovery.verdict(quiet: 3, lost: false, tapped: [], current: nil) == .stalled)
}

// MARK: Retrying a tap that won't build

@Test func aTapThatWontBuildIsRetriedQuicklyThenEveryTenSecondsAndSaysSoOnce() {
    var outage = SystemAudioRecovery.Outage()
    var now = 0.0
    var delays: [TimeInterval] = []
    var messages: [String] = []
    var losses = 0
    for attempt in 1...8 {
        let failure = outage.failed(attempt: attempt, at: now, error: "Core Audio failed (560947818).")
        delays.append(failure.retryIn)
        messages += failure.message.map { [$0] } ?? []
        if failure.announcesLoss { losses += 1 }
        now += failure.retryIn
    }
    #expect(delays == [0.5, 1, 2, 4, 10, 10, 10, 10])
    #expect(messages == ["tap rebuild failed: Core Audio failed (560947818).; trying every 10 s"])
    #expect(losses == 1)
    #expect(outage.since == 0)
}

@Test func aLongOutageIsReportedAtDoublingIntervalsNotEveryRetry() {
    var outage = SystemAudioRecovery.Outage()
    var reportedAt: [Int] = []
    var now = 0.0
    var attempt = 1
    // Half an hour of retries, the way the recording would make them.
    while now < 1_800 {
        let failure = outage.failed(attempt: attempt, at: now, error: "gone")
        if failure.message != nil { reportedAt.append(Int(now)) }
        now += failure.retryIn
        attempt += 1
    }
    // The first at 7.5 s, then at least a minute, two, four, eight, then every ten.
    #expect(reportedAt == [7, 67, 187, 427, 907, 1_507])
}

@Test func aBuildThatWorksAgainSaysHowLongTheTapWasGone() throws {
    var outage = SystemAudioRecovery.Outage()
    #expect(outage.built(at: 5) == nil)
    var now = 100.0
    for attempt in 1...6 { now += outage.failed(attempt: attempt, at: now, error: "gone").retryIn }
    #expect(outage.built(at: now) == "system tap recovered after 28 s")
    #expect(outage.since == nil)
    // A later outage is announced afresh.
    for attempt in 1...4 { #expect(outage.failed(attempt: attempt, at: 500, error: "gone").message == nil) }
    let again = outage.failed(attempt: 5, at: 510, error: "gone")
    #expect(again.announcesLoss)
    #expect(again.message?.hasPrefix("tap rebuild failed") == true)
}

@Test func anOutageKeepsItsStateWhenANewOutputDeviceRestartsTheAttemptCount() {
    var outage = SystemAudioRecovery.Outage()
    for attempt in 1...5 { _ = outage.failed(attempt: attempt, at: Double(attempt), error: "gone") }
    // AirPods connect mid-outage: the quick attempts start over, still part of the same outage.
    var messages: [String] = []
    for attempt in 1...5 {
        let failure = outage.failed(attempt: attempt, at: 20 + Double(attempt), error: "gone")
        #expect(!failure.announcesLoss)
        messages += failure.message.map { [$0] } ?? []
    }
    #expect(messages.isEmpty)
    #expect(outage.since == 1)
}

// MARK: The track after a recovery

@Test func callAudioThatFirstArrivesLateIsPlacedOnTheSessionsClock() throws {
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = try TrackRecorder(track: .system, directory: directory, sessionStart: 1_000, onChunk: nil, onEvent: { _ in })
    // The first buffer arrives five minutes into the session.
    let first = CapturedBuffer(samples: [Float](repeating: 0, count: 16_000), sampleRate: 16_000, hostSeconds: 1_300)
    recorder.append(first)
    let stats = recorder.finish()
    #expect(stats.paddedLeadSeconds == 300)
    #expect(stats.samples == 301 * 16_000)
    let timing = try String(contentsOf: directory.appendingPathComponent("\(MeetingTrack.system.fileStem).timing.jsonl"), encoding: .utf8)
    #expect(timing == "{\"sample\":4800000,\"host\":300.000000}\n")
}

private func process(_ id: AudioObjectID, pid: pid_t, bundleID: String, playing: Bool = false) -> AudioProcess {
    AudioProcess(objectID: id, pid: pid, bundleID: bundleID, isRunningInput: false, isRunningOutput: playing)
}
