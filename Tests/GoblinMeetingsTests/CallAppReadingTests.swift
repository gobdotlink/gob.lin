import CoreAudio
import Foundation
import Testing
@testable import GoblinMeetings

// Lines as AccessibilityProbe logs them: "<depth> <role>: <text>". Names are made up.

@Test func zoomSelfTileDecidesMuteWhenTheToolbarIsHidden() {
    let selfMuted = ["3 AXStaticText: Sam Rivera (Host, me)", "4 AXTabGroup: Sam Rivera, Computer audio muted",
                     "4 AXTabGroup: Alex Kim, Computer audio unmuted"]
    #expect(AccessibilityProbe.muteState(selfMuted) == true)
    // Someone else's muted tile says nothing about this person.
    let otherMuted = ["3 AXStaticText: Sam Rivera (Host, me)", "4 AXTabGroup: Sam Rivera, Computer audio unmuted",
                      "4 AXTabGroup: Alex Kim, Computer audio muted"]
    #expect(AccessibilityProbe.muteState(otherMuted) == false)
    #expect(AccessibilityProbe.muteState(["4 AXTabGroup: Alex Kim, Computer audio muted"]) == nil)
    // The account button names this person when no tile says "(me)".
    #expect(AccessibilityProbe.muteState(["2 AXButton: Zoom, Sam Rivera, In a Zoom Meeting",
                                          "4 AXTabGroup: Sam Rivera, Computer audio muted"]) == true)
}

@Test func aNameThatReadsLikeAMuteStateDoesNotCrashTheSelfTileCheck() {
    // The "(me)" element names this person "alex, computer audio muted"; the state is looked for after that name.
    #expect(AccessibilityProbe.muteState(["4 AXTabGroup: Alex, Computer audio muted (me)"]) == nil)
    #expect(AccessibilityProbe.muteState(["4 AXTabGroup: Alex, Computer audio muted (me)",
                                          "4 AXTabGroup: Alex, Computer audio muted, Computer audio unmuted"]) == false)
}

@Test func zoomToolbarButtonNamesTheOppositeOfTheState() {
    #expect(AccessibilityProbe.muteState(["6 AXButton: Unmute my audio"]) == true)
    #expect(AccessibilityProbe.muteState(["6 AXButton: Mute my audio"]) == false)
    #expect(AccessibilityProbe.muteState(["5 AXStaticText: You are muted now"]) == true)
    // The toolbar wins over a tile.
    #expect(AccessibilityProbe.muteState(["6 AXButton: Mute my audio", "3 AXStaticText: Sam Rivera (Host, me)",
                                          "4 AXTabGroup: Sam Rivera, Computer audio muted"]) == false)
}

@Test func meetMicrophoneButtonGivesTheState() {
    #expect(AccessibilityProbe.muteState(["9 AXButton: Turn on microphone"]) == true)
    #expect(AccessibilityProbe.muteState(["9 AXButton: Turn off microphone"]) == false)
    #expect(AccessibilityProbe.muteState(["9 AXButton: Turn on camera", "8 AXStaticText: Daily standup"]) == nil)
}

@Test func participantsComeFromTilesAndOptionsButtons() throws {
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let log = """
    {"t":1,"kind":"full","ms":12,"lines":["3 AXStaticText: Sam Rivera (Host, me)","4 AXTabGroup: Sam Rivera, Computer audio unmuted","4 AXTabGroup: Alex Kim, Computer audio muted","5 AXButton: More options for Jordan Lee","5 AXButton: More options for Sam Rivera's Zoom Meeting"]}
    {"t":2,"kind":"diff","ms":9,"added":["4 AXTabGroup: Priya Shah, No audio connected","4 AXTabGroup: Alex Kim, Computer audio unmuted"],"removed":[]}
    garbage
    """
    try log.write(to: directory.appendingPathComponent(MeetingStorage.accessibilityFile), atomically: true, encoding: .utf8)
    let participants = MeetingParticipants.read(directory)
    #expect(participants.all == ["Sam Rivera", "Alex Kim", "Jordan Lee", "Priya Shah"])
    #expect(participants.me == "Sam Rivera")
    #expect(participants.others == ["Alex Kim", "Jordan Lee", "Priya Shah"])

    // A fixture without the raw log falls back to participants.json.
    try FileManager.default.removeItem(at: directory.appendingPathComponent(MeetingStorage.accessibilityFile))
    try JSONEncoder().encode(participants).write(to: directory.appendingPathComponent(MeetingStorage.participantsFile))
    #expect(MeetingParticipants.read(directory) == participants)
}

@Test func roleSuffixesAreNotPartOfANameAndSelfIsListed() {
    let parsed = MeetingParticipants.parse("""
    {"t":1,"lines":["4 AXTabGroup: Sam Rivera (Host, me), Computer audio muted","4 AXTabGroup: Alex Kim (Co-host), Computer audio muted"]}
    """)
    #expect(parsed.all == ["Sam Rivera", "Alex Kim"])
    #expect(parsed.me == "Sam Rivera")
    #expect(parsed.others == ["Alex Kim"])
}

@Test func meetingTitlesLoseBrowserAndIndicatorSuffixes() {
    #expect(MeetingDetector.cleanTitle("Meet – abc-defg-hij – Microphone recording - Google Chrome – Sam") == "Meet – abc-defg-hij")
    #expect(MeetingDetector.cleanTitle("Meet - Design review - Audio playing - Arc") == "Meet - Design review")
    #expect(MeetingDetector.cleanTitle("Meet - Design review - Microphone recording - Helium") == "Meet - Design review")
    // The memory warning carries its size as a part of its own: "High memory usage - 974 MB".
    #expect(MeetingDetector.cleanTitle("Meet – Labs Standup – Camera and microphone recording - High memory usage - 974 MB - Helium – You")
            == "Meet – Labs Standup")
    #expect(MeetingDetector.cleanTitle("Meet – Labs Standup - High memory usage - 1.0 GB - Google Chrome") == "Meet – Labs Standup")
    #expect(MeetingDetector.cleanTitle("Zoom Meeting") == "Zoom Meeting")
    #expect(MeetingDetector.cleanTitle("Meet – Dia standup - Google Chrome") == "Meet – Dia standup")
    #expect(MeetingDetector.cleanTitle("Meet – Safari review – Microphone recording - Google Chrome – Sam") == "Meet – Safari review")
    #expect(MeetingDetector.cleanTitle("  Weekly sync | Microsoft Teams ") == "Weekly sync | Microsoft Teams")
}

@Test func onlyMeetingLikeWindowTitlesCount() {
    for title in ["Meet - abc-defg-hij", "Meet – Design review", "meet.google.com/abc-defg-hij", "Zoom Meeting", "Zoom Webinar",
                  "Weekly sync | Microsoft Teams", "Huddle with Alex Kim", "FaceTime"] {
        #expect(MeetingDetector.looksLikeMeeting(title), "\(title)")
    }
    for title in ["Inbox - Gmail - Google Chrome", "Zoom", "Meeting notes.md", "Google Meet pricing - Google Search", ""] {
        #expect(!MeetingDetector.looksLikeMeeting(title), "\(title)")
    }
}

@Test func aWAVWithAStaleHeaderStillReadsInFull() throws {
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("system.wav")
    let samples = (0..<8_000).map { Float(sin(Double($0) * 0.05)) * 0.5 }
    try Fixtures.writeWAV(samples, to: url, finished: false)
    let read = try WAVFile.readSamples(url)
    #expect(read.count == samples.count)
    #expect(zip(read, samples).allSatisfy { abs($0 - $1) < 1e-3 })
    // Header-only and empty files read as silence-free empties instead of failing.
    try WAVFile.header(dataBytes: 0).write(to: url)
    #expect(try WAVFile.readSamples(url).isEmpty)
}

@Test func repairingAHeaderUsesTheFileLengthAndDropsAHalfSample() throws {
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("microphone.wav")
    try Fixtures.writeWAV(Fixtures.silence(seconds: 1), to: url, finished: false)
    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data([0x7F]))
    try handle.close()
    #expect(try WAVFile.repairHeader(url) == 16_000)
    let data = try Data(contentsOf: url)
    #expect(data.count == 44 + 32_000)
    func uint32(at offset: Int) -> UInt32 { data[offset..<offset + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) } }
    #expect(uint32(at: 4) == 36 + 32_000)
    #expect(uint32(at: 40) == 32_000)
}

@Test func storageRootCanBeMovedAndRestored() {
    let original = MeetingStorage.root
    defer { MeetingStorage.root = original }
    let elsewhere = FileManager.default.temporaryDirectory.appendingPathComponent("goblin-meetings-root-test", isDirectory: true)
    MeetingStorage.root = elsewhere
    #expect(MeetingStorage.root == elsewhere.standardizedFileURL)
    #expect(MeetingStorage.defaultRoot.path.hasSuffix("Application Support/gob.lin/Meetings"))
}

@Test func newMeetingFoldersNeverCollide() throws {
    let root = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    let first = try MeetingStorage.newDirectory(title: "Design/review: v2", date: date, in: root)
    let second = try MeetingStorage.newDirectory(title: "Design/review: v2", date: date, in: root)
    #expect(first != second)
    #expect(first.lastPathComponent.hasSuffix(" Design-review- v2"))
    #expect(second.lastPathComponent == first.lastPathComponent + " 2")
    #expect(MeetingStorage.title(fromFolderName: first.lastPathComponent) == "Design-review- v2")
    #expect(MeetingStorage.date(fromFolderName: first.lastPathComponent) == date)
    #expect(MeetingStorage.safeName("..") == "Meeting")
    #expect(MeetingStorage.safeName("a\nb") == "a-b")
}

@Test func zoomSelfTileWithRoleSuffixGivesMuteState() {
    let account = "1 AXButton: Zoom, Sam Rivera, In a Zoom Meeting, Basic account"
    #expect(AccessibilityProbe.muteState([account, "1 AXTabGroup: Sam Rivera (Host, me), Computer audio muted"]) == true)
    #expect(AccessibilityProbe.muteState([account, "1 AXTabGroup: Sam Rivera (Host, me), Computer audio unmuted"]) == false)
    // Someone else's tile with a role suffix says nothing about the person's own mute.
    #expect(AccessibilityProbe.muteState([account, "1 AXTabGroup: Sam Riverside (Co-host), Computer audio muted"]) == nil)
}

@Test func aMeetTileReadAsOneGroupDoesNotAddADoubledName() {
    var collector = MeetingParticipants.Collector()
    collector.add([
        "22 AXPopUpButton: More options for Jordan Lee | More options for Jordan Lee",
        "17 AXGroup: Pin Jordan Lee to your main screen Mute Jordan Lee's microphone More options for Jordan Lee Jordan Lee | Pin Jordan Lee to your main screen Mute Jordan Lee's microphone More options for Jordan Lee Jordan Lee",
        "17 AXGroup: Pin Alex Kim to your main screen Mute Alex Kim's microphone More options for Alex Kim Alex Kim",
    ])
    // Someone whose button was never read is still listed, once, from their tile.
    #expect(collector.participants.all == ["Jordan Lee", "Alex Kim"])

    // A tile and a button give the same name when it has a comma, and a name that reads like the tile's own
    // wording is still just a name.
    collector = MeetingParticipants.Collector()
    collector.add([
        "17 AXGroup: Pin Priya Shah, PhD to your main screen Mute Priya Shah, PhD's microphone More options for Priya Shah, PhD Priya Shah, PhD",
        "22 AXPopUpButton: More options for Priya Shah, PhD",
        "17 AXGroup: Pin to your main screen Sam to your main screen Mute to your main screen Sam's microphone More options for to your main screen Sam",
    ])
    #expect(collector.participants.all == ["Priya Shah", "to your main screen Sam"])
}

@Test func meetNamesComeFromTheTilesAndYouAreTheOneWithYourOwnControls() {
    let page = [
        "2 AXWebArea: Meet – abc-defg-hij",
        "5 AXStaticText: Priya Shah has joined",
        "13 AXButton: Meeting details | Meeting details",
        "14 AXPopUpButton: People",
        "15 AXStaticText: You are presenting",
        "11 AXGroup: Jordan Lee | Jordan Lee",
        "17 AXStaticText: Jordan Lee",
        "18 AXStaticText: Sam Personal",
        "15 AXComboBox: Meeting language | Meeting language | English",
        "17 AXStaticText: English",
        "13 AXGroup/AXLandmarkRegion: Captions | Captions",
        "16 AXStaticText: I'll ask Morgan Patel",
        "11 AXGroup/AXEmptyGroup: Side panel | Side panel",
    ]
    var collector = MeetingParticipants.Collector()
    collector.add(page, snapshot: page)
    #expect(collector.participants.all == ["Jordan Lee", "Sam Personal"])
    // The pointer over your own tile: its controls say which name is yours, whatever this Mac's user is called.
    // A pass cut short had already read the first of them, so only the second is new.
    let controls = ["16 AXButton: Reframe | Reframe", "16 AXButton: Backgrounds and effects | Backgrounds and effects",
                    "17 AXPopUpButton: More options for Sam Personal | More options for Sam Personal"]
    collector.add([controls[2]], snapshot: Array(page.prefix(8)) + controls + page.dropFirst(8))
    #expect(collector.participants.me == "Sam Personal")
    #expect(collector.participants.others == ["Jordan Lee"])

    // The same tile read as one group; someone else's controls say nothing about you.
    collector = MeetingParticipants.Collector()
    collector.add(["16 AXPopUpButton: More options for Jordan Lee | More options for Jordan Lee",
                   "11 AXGroup: Reframe Backgrounds and effects More options for Sam Personal Sam Personal"])
    #expect(collector.participants.me == "Sam Personal")

    // Cut short, the page has no end to read up to, and nobody is named from it.
    collector = MeetingParticipants.Collector()
    collector.add(Array(page.prefix(8)))
    #expect(collector.participants.all.isEmpty)
}

@Test func participantsGatheredLiveMatchTheLogReading() {
    var collector = MeetingParticipants.Collector()
    collector.add(["3 AXStaticText: Sam Rivera (Host, me)", "4 AXTabGroup: Alex Kim, Computer audio muted"])
    collector.add(["5 AXButton: More options for Jordan Lee", "6 AXButton: Mute my audio"])
    collector.add(["4 AXTabGroup: Alex Kim, Computer audio unmuted"])
    let parsed = MeetingParticipants.parse("""
    {"t":1,"lines":["3 AXStaticText: Sam Rivera (Host, me)","4 AXTabGroup: Alex Kim, Computer audio muted"]}
    {"t":2,"added":["5 AXButton: More options for Jordan Lee","6 AXButton: Mute my audio","4 AXTabGroup: Alex Kim, Computer audio unmuted"]}
    """)
    #expect(collector.participants == parsed)
    #expect(collector.participants.all == ["Sam Rivera", "Alex Kim", "Jordan Lee"])
    #expect(collector.participants.me == "Sam Rivera")
}

@Test func teamsTilesNameEveryoneOnlyOnTeamsPages() {
    let tiles = [
        "8 AXWebArea: Weekly sync | Microsoft Teams",
        "19 AXMenuItem: Robin Hale",
        "24 AXStaticText: Robin Hale",
        "19 AXMenuItem: Casey Moreau More options",
        "24 AXStaticText: Casey Moreau",
        // Teams' own menus: a label beside the same text isn't a person.
        "19 AXMenuItem: Gallery",
        "24 AXStaticText: Gallery",
    ]
    var collector = MeetingParticipants.Collector()
    collector.add(tiles, site: .teams)
    #expect(collector.participants.all == ["Robin Hale", "Casey Moreau"])

    // The same lines on another site name nobody.
    collector = MeetingParticipants.Collector()
    collector.add(tiles)
    #expect(collector.participants.all.isEmpty)

    // A tile's halves can arrive in different passes: the window as it stands pairs them.
    collector = MeetingParticipants.Collector()
    collector.add(["24 AXStaticText: Robin Hale"], snapshot: ["24 AXStaticText: Robin Hale"], site: .teams)
    collector.add(["19 AXMenuItem: Robin Hale"], snapshot: ["24 AXStaticText: Robin Hale", "19 AXMenuItem: Robin Hale"], site: .teams)
    #expect(collector.participants.all == ["Robin Hale"])
}

@Test func teamsNamesComeFromProfilePicturesAndJoinLines() {
    var collector = MeetingParticipants.Collector()
    collector.add([
        "23 AXImage: /defaultProfilePictureV2?displayName=Robin%20Hale&size=HR196x196",
        "23 AXImage: /defaultProfilePictureV2?displayName=Dana%20O%27Neill&size=HR196x196",
        "11 AXStaticText: 3 participants joined the call",
        "11 AXStaticText: Casey Moreau joined the call",
        "11 AXStaticText: Morgan Patel left the call",
        "11 AXStaticText: You left the call",
        "14 AXStaticText: ok I joined the call",
        "14 AXStaticText: She left the call",
        "23 AXImage: /defaultProfilePictureV2?displayName=Jamie%20Tr…",
        "18 AXButton: Casey Moreau see you soon Mute these notifications",
        // A name with no letter case, and a picture link pasted in the chat, which names nobody.
        "11 AXStaticText: 王芳 joined the call",
        "14 AXStaticText: /defaultProfilePictureV2?displayName=Alex%20Stone&size=HR196x196",
    ], site: .teams)
    #expect(collector.participants.all == ["Robin Hale", "Dana O'Neill", "Casey Moreau", "Morgan Patel", "王芳"])
}

@Test func aLobbyGreetingQuotedInTheChatDoesntNameYou() {
    var collector = MeetingParticipants.Collector()
    collector.add(["14 AXStaticText: Hi, Alex Stone. Someone will let you in shortly."], site: .teams)
    #expect(collector.participants.me == nil)
}

@Test func aTeamsReplayNamesPeopleInAFullSnapshotsOrder() {
    let parsed = MeetingParticipants.parse("""
    {"t":1,"kind":"full","lines":["8 AXWebArea: Weekly sync | Microsoft Teams","19 AXMenuItem: Robin Hale","24 AXStaticText: Robin Hale","19 AXMenuItem: Casey Moreau","24 AXStaticText: Casey Moreau","19 AXMenuItem: Morgan Patel","24 AXStaticText: Morgan Patel","19 AXMenuItem: Dana Vale","24 AXStaticText: Dana Vale"]}
    """)
    #expect(parsed.all == ["Robin Hale", "Casey Moreau", "Morgan Patel", "Dana Vale"])
}

@Test func aReplayKeepsTheGuestNameSavedBeforeTheRawLogBegan() throws {
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try JSONEncoder().encode(MeetingParticipants(all: ["Robin Hale", "Casey Moreau"], me: "Robin Hale"))
        .write(to: directory.appendingPathComponent(MeetingStorage.participantsFile))
    try """
    {"t":1,"kind":"full","lines":["8 AXWebArea: Weekly sync | Microsoft Teams","19 AXMenuItem: Casey Moreau","24 AXStaticText: Casey Moreau"]}

    """.write(to: directory.appendingPathComponent(MeetingStorage.accessibilityFile), atomically: true, encoding: .utf8)
    let read = MeetingParticipants.read(directory)
    #expect(read.me == "Robin Hale")
    #expect(read.all == ["Robin Hale", "Casey Moreau"])
}

@Test func aTeamsGuestsLobbyGreetingNamesThemOverThePagesOwnMarker() {
    let lines = [
        "11 AXHeading: Hi, Robin Hale. Someone will let you in shortly. | Hi, Robin Hale. Someone will let you in shortly.",
        "11 AXTextField: Type your name | Robin Hale",
    ]
    var collector = MeetingParticipants.Collector()
    collector.add(lines, site: .teams)
    #expect(collector.participants.me == "Robin Hale")
    #expect(collector.participants.all == ["Robin Hale"])

    // The greeting beats a "(me)" the page might show, and once in the call their own tile isn't listed twice.
    collector.add(["3 AXStaticText: Robin H (me)", "19 AXMenuItem: Robin Hale", "24 AXStaticText: Robin Hale",
                   "19 AXMenuItem: Casey Moreau", "24 AXStaticText: Casey Moreau"], site: .teams)
    #expect(collector.participants.me == "Robin Hale")
    #expect(collector.participants.all == ["Robin Hale", "Casey Moreau"])
    #expect(collector.participants.others == ["Casey Moreau"])
}

@Test func aTeamsLogIsReadWithTeamsRules() {
    // An older log has no hosts: the page's own title line says it's Teams. A diff pairs with the window as it stood.
    let older = MeetingParticipants.parse("""
    {"t":1,"kind":"full","lines":["8 AXWebArea: Weekly sync | Microsoft Teams","24 AXStaticText: Robin Hale"]}
    {"t":2,"kind":"diff","added":["19 AXMenuItem: Robin Hale"],"removed":[]}
    """)
    #expect(older.all == ["Robin Hale"])
    // A newer log keeps the hosts it read; a pass with none isn't Teams.
    let newer = MeetingParticipants.parse("""
    {"t":1,"kind":"full","lines":["19 AXMenuItem: Robin Hale","24 AXStaticText: Robin Hale"],"hosts":["teams.cloud.microsoft"]}
    {"t":2,"kind":"full","lines":["19 AXMenuItem: Casey Moreau","24 AXStaticText: Casey Moreau"],"hosts":[]}
    """)
    #expect(newer.all == ["Robin Hale"])
    #expect(AccessibilityScope.site(host: "teams.microsoft.com") == .teams)
    #expect(AccessibilityScope.site(host: "Teams.Live.com") == .teams)
    #expect(AccessibilityScope.site(host: "teams.cloud.microsoft") == .teams)
    #expect(AccessibilityScope.site(host: "meet.google.com") == nil)
}

@Test func teamsMicButtonGivesTheStateOnlyOnTeamsPages() throws {
    #expect(AccessibilityProbe.muteState(["15 AXButton: Unmute mic | Unmute mic"], site: .teams) == true)
    #expect(AccessibilityProbe.muteState(["15 AXButton: Mute mic | Mute mic"], site: .teams) == false)
    #expect(AccessibilityProbe.muteState(["15 AXButton: Mute mic (⇧ ⌘ M)"], site: .teams) == false)
    #expect(AccessibilityProbe.muteState(["15 AXButton: Unmute mic"]) == nil)
    // The lobby's switch keeps its label whichever way it's set, and a notification's button isn't the mic.
    #expect(AccessibilityProbe.muteState(["16 AXCheckBox/AXSwitch: Mute mic (⇧ ⌘ M) | Mute mic (⇧ ⌘ M)"], site: .teams) == nil)
    #expect(AccessibilityProbe.muteState(["18 AXButton: Casey Moreau hi Mute these notifications"], site: .teams) == nil)
    #expect(AccessibilityProbe.muteState(["7 AXStaticText: Unmute mic"], site: .teams) == nil)

    // A log replayed into mute.jsonl knows it's Teams from its hosts.
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try """
    {"t":1005,"lines":["15 AXButton: Unmute mic"],"hosts":["teams.microsoft.com"]}
    {"t":1009,"added":["15 AXButton: Mute mic"],"removed":["15 AXButton: Unmute mic"],"hosts":["teams.microsoft.com"]}

    """.write(to: directory.appendingPathComponent(MeetingStorage.accessibilityFile), atomically: true, encoding: .utf8)
    #expect(try AccessibilityProbe.rebuildMuteLog(directory: directory, sessionStart: Date(timeIntervalSince1970: 1_000)) == 2)
    #expect(try String(contentsOf: directory.appendingPathComponent(MeetingStorage.muteFile), encoding: .utf8)
        == "{\"t\":5.00,\"muted\":true}\n{\"t\":9.00,\"muted\":false}\n")
}

@Test func theRawCallWindowLogIsOnlyKeptWhenAskedFor() throws {
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = AccessibilityProbe(pid: 1, isBrowser: false, directory: directory, sessionStart: Date(), rawLog: false)
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(MeetingStorage.accessibilityFile).path))
    #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent(MeetingStorage.muteFile).path))
    _ = AccessibilityProbe(pid: 1, isBrowser: false, directory: directory, sessionStart: Date(), rawLog: true)
    #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent(MeetingStorage.accessibilityFile).path))
}

@Test func rebuildingMuteLeavesARecordingWithoutTheRawLogAlone() throws {
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let start = Date(timeIntervalSince1970: 1_000)
    let muteURL = directory.appendingPathComponent(MeetingStorage.muteFile)
    try "{\"t\":3.00,\"muted\":true}\n".write(to: muteURL, atomically: true, encoding: .utf8)
    #expect(try AccessibilityProbe.rebuildMuteLog(directory: directory, sessionStart: start) == nil)
    #expect(try String(contentsOf: muteURL, encoding: .utf8) == "{\"t\":3.00,\"muted\":true}\n")

    try "{\"t\":1005,\"lines\":[\"6 AXButton: Unmute my audio\"]}\n{\"t\":1009,\"added\":[\"6 AXButton: Mute my audio\"],\"removed\":[\"6 AXButton: Unmute my audio\"]}\n"
        .write(to: directory.appendingPathComponent(MeetingStorage.accessibilityFile), atomically: true, encoding: .utf8)
    #expect(try AccessibilityProbe.rebuildMuteLog(directory: directory, sessionStart: start) == 2)
    #expect(try String(contentsOf: muteURL, encoding: .utf8) == "{\"t\":5.00,\"muted\":true}\n{\"t\":9.00,\"muted\":false}\n")
}

@Test func theDetectionLogGoesAtLaunchUnlessDebugging() throws {
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let log = directory.appendingPathComponent("detection.jsonl")
    try "{}\n".write(to: log, atomically: true, encoding: .utf8)
    MeetingDetector.removeLog(at: log, unless: true)
    #expect(FileManager.default.fileExists(atPath: log.path))
    MeetingDetector.removeLog(at: log, unless: false)
    #expect(!FileManager.default.fileExists(atPath: log.path))
}

@Test func toolbarPhrasesCountOnlyOnControls() {
    // Someone in the chat, or a caption, saying the words isn't the button.
    #expect(AccessibilityProbe.muteState(["7 AXStaticText: Alex Kim: can you turn on microphone please"]) == nil)
    #expect(AccessibilityProbe.muteState(["7 AXGroup: turn on microphone | Chat message"]) == nil)
    #expect(AccessibilityProbe.muteState(["7 AXStaticText: Unmute my audio"]) == nil)
    #expect(AccessibilityProbe.muteState(["7 AXStaticText: Alex Kim: you are muted now, by the way"]) == nil)
    // The controls themselves, as buttons, toggles or switches.
    #expect(AccessibilityProbe.muteState(["9 AXCheckBox/AXToggle: Turn on microphone (⌘ + d)"]) == true)
    #expect(AccessibilityProbe.muteState(["9 AXCheckBox/AXSwitch: Turn off microphone"]) == false)
    #expect(AccessibilityProbe.muteState(["9 AXButton: Turn off microphone | mic"]) == false)
    // A chat line beside the real button doesn't change what the button says.
    #expect(AccessibilityProbe.muteState(["7 AXStaticText: turn on microphone", "9 AXButton: Turn off microphone"]) == false)
}

@Test func aParticipantNamedLikeAControlIsNotTheControl() {
    // Zoom's own button, as it reads.
    #expect(AccessibilityProbe.muteState(["6 AXButton: Mute my audio | audio"]) == false)
    // Someone who calls themselves "Unmute my audio" gets a menu button with that name in it.
    #expect(AccessibilityProbe.muteState(["5 AXPopUpButton: More options for Unmute my audio",
                                          "6 AXButton: Mute my audio | audio"]) == false)
    #expect(AccessibilityProbe.muteState(["5 AXPopUpButton: More options for Unmute my audio"]) == nil)
    // Or a tile's button named just that: controls that disagree say nothing, and the self tile decides.
    #expect(AccessibilityProbe.muteState(["5 AXButton: Unmute my audio", "6 AXButton: Mute my audio | audio"]) == nil)
    #expect(AccessibilityProbe.muteState(["5 AXButton: Unmute my audio", "6 AXButton: Mute my audio | audio",
                                          "3 AXStaticText: Sam Rivera (Host, me)", "4 AXTabGroup: Sam Rivera, Computer audio unmuted"]) == false)
    // A name with brackets isn't a shortcut.
    #expect(AccessibilityProbe.muteState(["5 AXButton: Unmute my audio (Guest)"]) == nil)
}

@Test func aMuteNobodyCanSeeAnyMoreGoesUnknown() throws {
    let directory = try Fixtures.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let start = Date(timeIntervalSince1970: 1_000)
    // Muted at 5 s; the meeting's tab is left at 10 s, and nothing says either way until 70 s.
    try """
    {"t":1005,"kind":"full","lines":["9 AXButton: Turn on microphone"]}
    {"t":1010,"kind":"diff","added":["3 AXStaticText: Inbox"],"removed":["9 AXButton: Turn on microphone"]}
    {"t":1070,"kind":"full","lines":["3 AXStaticText: Inbox"]}
    {"t":1080,"kind":"diff","added":["9 AXButton: Turn on microphone"],"removed":["3 AXStaticText: Inbox"]}
    """.write(to: directory.appendingPathComponent(MeetingStorage.accessibilityFile), atomically: true, encoding: .utf8)
    #expect(try AccessibilityProbe.rebuildMuteLog(directory: directory, sessionStart: start) == 3)
    let text = try String(contentsOf: directory.appendingPathComponent(MeetingStorage.muteFile), encoding: .utf8)
    #expect(text == "{\"t\":5.00,\"muted\":true}\n{\"t\":40.00,\"muted\":false,\"unknown\":true}\n{\"t\":80.00,\"muted\":true}\n")
    // The words between 40 and 80 s are kept: the mute had expired.
    let timeline = MuteTimeline(jsonl: text)
    #expect(timeline.isMuted(at: 20))
    #expect(!timeline.isMuted(at: 60))
    #expect(timeline.isMuted(at: 90))
}

@Test func theSystemTrackHearsOnlyTheTapsOwnStream() {
    // The output device's two-channel input stream comes first, then the tap's mono stream, one frame shorter.
    let device: [Float] = [0.9, 0.9, 0.9, 0.9, 0.9, 0.9, 0.9, 0.9]
    let tap: [Float] = [0.1, 0.2, 0.3]
    let list = AudioBufferList.allocate(maximumBuffers: 2)
    defer { free(list.unsafeMutablePointer) }
    device.withUnsafeBufferPointer { devicePointer in
        tap.withUnsafeBufferPointer { tapPointer in
            list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(device.count * 4),
                                  mData: UnsafeMutableRawPointer(mutating: devicePointer.baseAddress))
            list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(tap.count * 4),
                                  mData: UnsafeMutableRawPointer(mutating: tapPointer.baseAddress))
            #expect(SystemAudioTap.mixTap(list, skipping: 1) == [0.1, 0.2, 0.3])
            // No device streams: the same.
            #expect(SystemAudioTap.mixTap(UnsafeMutableAudioBufferListPointer(list.unsafeMutablePointer), skipping: 5) == [0.1, 0.2, 0.3])
        }
    }
    // Two buffers of different lengths mix only as far as the shorter one.
    let long: [Float] = [1, 1, 1, 1], short: [Float] = [0, 0]
    long.withUnsafeBufferPointer { a in
        short.withUnsafeBufferPointer { b in
            let mixed = SystemAudioTap.mix([AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: UnsafeMutableRawPointer(mutating: a.baseAddress)),
                                            AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: UnsafeMutableRawPointer(mutating: b.baseAddress))])
            #expect(mixed == [0.5, 0.5])
        }
    }
}
