import AppKit
import CoreAudio
import os
import Testing
@testable import GoblinMeetings

private let zoom: AudioObjectID = 10, music: AudioObjectID = 11, helper: AudioObjectID = 12, us: AudioObjectID = 13
private let zoomApp = AudioClientApp.Running(bundleID: "us.zoom.xos", name: "zoom.us", pid: 100_100)

@Test func onlyCallAppsAreAskedAboutTheMicAndNobodyAboutSound() {
    let audio = FakeAudio()
    audio.change { $0.input = [zoom, music]; $0.output = [zoom, music] }
    let apps = read(audio)
    #expect(apps.flatMap(\.processes).map(\.objectID).sorted() == [zoom, music, helper], "this app is left out")
    #expect(apps.filter(\.isUsingMicrophone).map(\.bundleID) == ["us.zoom.xos"])
    #expect(apps.filter(\.isPlayingAudio).isEmpty)
    #expect(audio.takeAsked() == [zoom])
}

@Test func theDebugLogHasEveryAppsMicAndSound() {
    let audio = FakeAudio()
    audio.change { $0.input = [music]; $0.output = [zoom, helper] }
    let processes = read(audio, everyApp: true).flatMap(\.processes)
    #expect(processes.filter(\.isRunningInput).map(\.objectID) == [music])
    #expect(processes.filter(\.isRunningOutput).map(\.objectID).sorted() == [zoom, helper])
}

/// Processes come and go, their objects are reused by other apps, some can't be read, and mics start and stop. On every
/// poll the call apps must look exactly as they do when every process is asked, and the others the same but for the mic.
@Test func callAppsReadTheSameAsWhenEveryProcessIsAsked() {
    var random = Seeded(state: 42)
    let bundles: [String?] = [nil, "us.zoom.xos", "us.zoom.xos.helper", "com.google.Chrome", "com.google.Chrome.helper.Renderer",
                              "com.apple.WebKit.GPU", "company.thebrowser.browser.helper", "com.tinyspeck.slackmacgap.helper",
                              "com.example.music", "com.example.music.helper", "com.apple.controlcenter"]
    let running = ["us.zoom.xos", "com.google.Chrome", "company.thebrowser.dia", "com.example.music"].enumerated().map {
        AudioClientApp.Running(bundleID: $1, name: $1, pid: 100_000 + pid_t($0))
    }
    let audio = FakeAudio()
    var onMic = 0
    for _ in 0..<2_000 {
        audio.change { state in
            let object = AudioObjectID.random(in: 10..<40, using: &random)
            switch Int.random(in: 0..<5, using: &random) {
            case 0: state.processes[object] = nil
            case 1: state.unreadable.formSymmetricDifference([object])
            case 2: state.input.formSymmetricDifference([object])
            default: state.processes[object] = (100_000 + pid_t.random(in: 0..<120, using: &random), bundles.randomElement(using: &random)!)
            }
        }
        let every = read(audio, running: running, everyApp: true), calls = read(audio, running: running)
        #expect(calls.filter { $0.callApp != nil } == every.filter { $0.callApp != nil })
        #expect(calls.map { "\($0.bundleID) \($0.name) \($0.pid ?? 0) \($0.processes.map(\.objectID))" }
                == every.map { "\($0.bundleID) \($0.name) \($0.pid ?? 0) \($0.processes.map(\.objectID))" })
        if calls.contains(where: \.isUsingMicrophone) { onMic += 1 }
    }
    #expect(onMic > 500, "the mic was in use often enough to mean something")
}

@Test func appsWithTheSameNameKeepTheirOrder() {
    let ids = (10..<30).map { "com.example.app\($0)" }
    let running = ids.enumerated().map { AudioClientApp.Running(bundleID: $1, name: "Player", pid: 100_000 + pid_t($0)) }
    let audio = FakeAudio()
    audio.change { state in
        state.processes = [:]
        for (index, app) in running.enumerated() { state.processes[AudioObjectID(10 + index)] = (app.pid, app.bundleID) }
    }
    #expect(read(audio, running: running).map(\.bundleID) == ids)
}

@MainActor @Test func theRunningAppsAreReadAgainWhenTheyChangeAndEveryThirtiethPoll() {
    var reads = 0
    let list = RunningAppList { reads += 1; return [.init(bundleID: "com.example.app\(reads)", name: nil, pid: 1)] }
    for _ in 0..<5 { #expect(list.current().map(\.bundleID) == ["com.example.app1"]) }
    NSWorkspace.shared.willChangeValue(for: \.runningApplications)
    NSWorkspace.shared.didChangeValue(for: \.runningApplications)
    #expect(list.current().map(\.bundleID) == ["com.example.app2"])
    for _ in 0..<(RunningAppList.refreshInterval - 1) { #expect(list.current().map(\.bundleID) == ["com.example.app2"]) }
    #expect(list.current().map(\.bundleID) == ["com.example.app3"])
    list.readAgain()
    #expect(list.current().map(\.bundleID) == ["com.example.app4"])
}

@MainActor @Test func theDetectorReportsACallAppOnAndOffTheMicAndNothingElse() async {
    let audio = FakeAudio()
    let detector = MeetingDetector(debugLog: false, processes: audio,
                                   runningApps: RunningAppList { [.init(bundleID: "us.zoom.xos", name: "zoom.us", pid: 100_100)] })
    var changes = 0
    detector.onChange = { changes += 1 }
    // The detector's own timer runs too, so a poll may be out already with an older reading.
    func poll() async {
        while detector.polling { await Task.yield() }
        detector.poll()
        while detector.polling { await Task.yield() }
    }
    detector.start()
    defer { detector.stop() }
    while detector.polling { await Task.yield() }
    #expect(changes == 1 && detector.candidates.isEmpty)
    // Another app playing, or recording, isn't a change.
    audio.change { $0.output = [music]; $0.input = [music] }
    await poll()
    #expect(changes == 1)
    audio.change { $0.input = [zoom] }
    await poll()
    #expect(changes > 1)
    #expect(detector.candidates.map(\.id) == ["us.zoom.xos"])
    #expect(detector.apps.filter(\.isUsingMicrophone).map(\.bundleID) == ["us.zoom.xos"])
    let since = detector.candidates.first?.since
    await poll()
    #expect(detector.candidates.first?.since == since)
    let before = changes
    audio.change { $0.input = [] }
    await poll()
    #expect(changes == before + 1 && detector.candidates.isEmpty && !detector.apps.contains(where: \.isUsingMicrophone))
    // Asked to, it reports once more though nothing changed.
    await poll()
    #expect(changes == before + 1)
    detector.reportNextPoll()
    await poll()
    #expect(changes == before + 2)
}

@MainActor @Test func anAppOpenedUnnoticedIsKnownByThePollAfterItsAudioShows() async {
    let audio = FakeAudio()
    audio.change { $0.processes[zoom] = nil }
    var running: [AudioClientApp.Running] = []
    let detector = MeetingDetector(debugLog: false, processes: audio, runningApps: RunningAppList { running })
    func poll() async {
        while detector.polling { await Task.yield() }
        detector.poll()
        while detector.polling { await Task.yield() }
    }
    detector.start()
    defer { detector.stop() }
    for _ in 0..<3 { await poll() }
    // Its helper records, and nothing said the app itself had opened.
    running = [zoomApp]
    audio.change { $0.processes[20] = (100_200, "us.zoom.xos.helper"); $0.input = [20] }
    await poll()
    await poll()
    #expect(detector.candidates.first?.app.pid == zoomApp.pid)
}

private func read(_ audio: FakeAudio, running: [AudioClientApp.Running] = [zoomApp], everyApp: Bool = false) -> [AudioClientApp] {
    AudioClientApp.current(running: running, everyApp: everyApp, from: audio, excludingPID: 100_099)
}

private struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Zoom, a music player, a helper and this app (pid 100_099), none recording or playing. macOS never assigns process IDs
/// this high, so nothing here can match a real process.
private final class FakeAudio: AudioProcessSource {
    struct State {
        var processes: [AudioObjectID: (pid: pid_t, bundleID: String?)] = [
            zoom: (100_100, "us.zoom.xos"), music: (100_101, "com.example.music"), helper: (100_102, nil),
            us: (100_099, "app.goblin.dictation"),
        ]
        var input: Set<AudioObjectID> = []
        var output: Set<AudioObjectID> = []
        var unreadable: Set<AudioObjectID> = []
        var asked: Set<AudioObjectID> = []
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    func change(_ body: (inout State) -> Void) { state.withLockUnchecked { body(&$0) } }
    private func with<T>(_ body: (inout State) -> T) -> T { state.withLockUnchecked { body(&$0) } }

    /// The processes asked whether they record or play since this was last called.
    func takeAsked() -> Set<AudioObjectID> { with { state in defer { state.asked = [] }; return state.asked } }

    func processes() -> [AudioObjectID] { with { $0.processes.keys.sorted() } }
    func pid(_ process: AudioObjectID) -> pid_t? { with { $0.unreadable.contains(process) ? nil : $0.processes[process]?.pid } }
    func bundleID(_ process: AudioObjectID) -> String? { with { $0.processes[process]?.bundleID } }
    func isRunningInput(_ process: AudioObjectID) -> Bool { with { $0.asked.insert(process); return $0.input.contains(process) } }
    func isRunningOutput(_ process: AudioObjectID) -> Bool { with { $0.asked.insert(process); return $0.output.contains(process) } }
}
