import Foundation
import Testing
@testable import GoblinMeetings

// Lines are made up in the probe's shape, "<depth> <role>/<subrole>: <text>"; names are invented.

private func share(_ lines: [String], _ phrases: ShareSignals.Phrases = ShareSignals.meet, me: String? = nil,
                   title: String = "Meet - abc-defg-hij") -> CallShare {
    // Every caller gives lines, so the window can be read and there's always a reading. With no share it also names
    // the window, which its own test checks; here it's left out so `.none` reads as "no share".
    guard let found = ShareSignals.share(in: [(title, lines, phrases)], me: me) else { return CallShare(active: false, sharer: "unreadable") }
    return found.active ? found : .none
}

@Test func meetNamesSomeoneElsePresenting() {
    #expect(share(["12 AXStaticText: Alex Kim is presenting"]) == CallShare(active: true, sharer: "Alex Kim", windowTitle: "Meet - abc-defg-hij"))
    #expect(share(["14 AXGroup: Alex Kim (Presentation)"]).sharer == "Alex Kim")
    #expect(share(["14 AXHeading: Alex Kim's presentation"]).sharer == "Alex Kim")
    // Curly apostrophes and names outside ASCII come back as written.
    #expect(share(["14 AXHeading: Siobhán O’Brien’s presentation"]).sharer == "Siobhán O’Brien")
    #expect(share(["12 AXStaticText: 王小明 is presenting"]).sharer == "王小明")
    #expect(share(["14 AXStaticText: Alex Kim (Presenting)"]).sharer == "Alex Kim")
    // A tile's buttons put their verb before the name; the name alone is the sharer.
    #expect(share(["15 AXButton: Pin Alex Kim's presentation"]).sharer == "Alex Kim")
    #expect(share(["15 AXButton: More options for Alex Kim's presentation"]).sharer == "Alex Kim")
    #expect(share(["15 AXButton: Unpin Alex Kim's presentation | Pin Alex Kim's presentation"]).sharer == "Alex Kim")
}

@Test func meetNamesThePresenterNotTheMuteButton() {
    // Lines from a real Meet presentation: the mute button names nobody, the heading and pin button do.
    let mute = "15 AXButton: You can't unmute someone else's presentation | You can't unmute someone else's presentation"
    #expect(share([mute]) == .none)
    #expect(share([mute, "14 AXHeading: Alex Kim (Presenting, annotating)"]).sharer == "Alex Kim")
    #expect(share([mute, "15 AXPopUpButton: Unpin Alex Kim's presentation from your main screen"]).sharer == "Alex Kim")
}

@Test func theShareTileIsTheNearestHolderWellBeyondTheControl() {
    let control = CGRect(x: 1200, y: 160, width: 40, height: 40)
    let bar = CGRect(x: 1100, y: 160, width: 140, height: 40)
    let strip = CGRect(x: 250, y: 150, width: 1040, height: 60)
    let tile = CGRect(x: 250, y: 150, width: 1040, height: 610)
    let stage = CGRect(x: 240, y: 140, width: 1060, height: 1200)
    #expect(ShareSignals.tile(control: control, holders: [bar, strip, tile, stage]) == tile)
    #expect(ShareSignals.tile(control: control, holders: [bar, strip]) == nil)
    // A small control's small overlay is never the tile: too small to read, it would keep nothing.
    let dot = CGRect(x: 1200, y: 160, width: 10, height: 10)
    #expect(ShareSignals.tile(control: dot, holders: [CGRect(x: 1180, y: 150, width: 120, height: 60), tile]) == tile)
}

@Test func aMissedTileIsKeptBrieflyThenDropped() {
    let tile = CGRect(x: 250, y: 150, width: 1040, height: 610)
    let start = Date(timeIntervalSince1970: 1_000)
    var tracker = ShareSignals.Tracker()
    tracker.update(CallShare(active: true, sharer: "Alex Kim", inTile: true, tile: tile), at: start)
    tracker.update(CallShare(active: true, sharer: "Alex Kim", inTile: true), at: start + 1)
    #expect(tracker.share.tile == tile)
    // Someone else presenting now: the last presenter's tile isn't theirs.
    var other = tracker
    other.update(CallShare(active: true, sharer: "Sam Rivera", inTile: true), at: start + 2)
    #expect(other.share.tile == nil)
    // Moved or popped out: past the grace, nothing is cropped to where it used to be.
    tracker.update(CallShare(active: true, sharer: "Alex Kim", inTile: true), at: start + 4)
    #expect(tracker.share.tile == nil)
}

@Test func meetSaysYourOwnPresentation() {
    let yours = CallShare(active: true, sharer: "You", isSelf: true, windowTitle: "Meet - abc-defg-hij")
    #expect(share(["9 AXButton: Stop presenting"]) == yours)
    #expect(share(["11 AXStaticText: You're presenting to everyone"]) == yours)
    #expect(share(["11 AXStaticText: You are presenting"]) == yours)
    #expect(share(["11 AXStaticText: You’re presenting Q3 roadmap - Google Slides"]) == yours)
    // Meet may name you in your own tile by a name the call hasn't said is yours; your share's words still win.
    #expect(share(["14 AXGroup: Sam Rivera (Presentation)", "9 AXButton: Stop presenting"], me: nil) == yours)
    #expect(share(["14 AXGroup: Sam Rivera (Presentation)", "11 AXStaticText: You are presenting"], me: "Sam R") == yours)
    #expect(share(["14 AXGroup: You (Presentation)"]) == yours)
    // Your own name, as the call knows it, is you.
    #expect(share(["12 AXStaticText: Sam Rivera is presenting"], me: "Sam Rivera") == yours)
    // Your own share wins over someone else's on the same page.
    #expect(share(["12 AXStaticText: Alex Kim is presenting", "9 AXButton: Stop presenting"]) == yours)
}

@Test func meetWithNobodyPresentingSaysNothing() {
    #expect(share(["9 AXButton: Present now", "9 AXButton: Turn off microphone", "12 AXStaticText: Alex Kim"]) == .none)
    #expect(ShareSignals.share([], phrases: ShareSignals.meet, me: nil) == nil)
}

@Test func onlyTheCallAppsOwnPhrasesCount() {
    // Slack's "<name> is sharing" in a Meet chat line, or Zoom's "<name>'s screen" in Meet, says nothing.
    #expect(share(["20 AXStaticText: Alex Kim is sharing"]) == .none)
    #expect(share(["20 AXStaticText: Alex Kim's screen"]) == .none)
    #expect(share(["20 AXStaticText: Alex Kim is presenting"], ShareSignals.slack) == .none)
    #expect(ShareSignals.phrases(for: .meetingPages, pageHost: "meet.google.com")?.own == ShareSignals.meet.own)
    #expect(ShareSignals.phrases(for: .meetingPages, pageHost: "acme.zoom.us")?.own == ShareSignals.zoom.own)
    #expect(ShareSignals.phrases(for: .meetingPages, pageHost: "app.slack.com")?.own == ShareSignals.slack.own)
    #expect(ShareSignals.phrases(for: .meetingPages, pageHost: "example.com") == nil)
    #expect(ShareSignals.phrases(for: .meetingPages, pageHost: nil) == nil)
    #expect(ShareSignals.phrases(for: .wholeApp, pageHost: nil)?.own == ShareSignals.zoom.own)
    #expect(ShareSignals.phrases(for: .callWindows(.slackHuddle), pageHost: nil)?.own == ShareSignals.slack.own)
    #expect(ShareSignals.phrases(for: .nothing, pageHost: nil) == nil)
}

@Test func chatThatMentionsPresentingSaysNothing() {
    #expect(share(["20 AXStaticText: Alex Kim: Sam is presenting next"]) == .none)
    #expect(share(["20 AXStaticText: who is presenting today?"]) == .none)
    #expect(share(["20 AXStaticText: Jordan said Sam is presenting after lunch, so let's wait for that one, ok"]) == .none)
    // A control phrase in plain text, or in a draft, isn't the control.
    #expect(share(["20 AXStaticText: Stop presenting"]) == .none)
    #expect(share(["20 AXTextArea: Alex Kim is presenting"]) == .none)
    #expect(share(["9 AXButton: Stop presenting to Alex"]) == .none)
}

@Test func zoomNamesTheSharerAndSaysYourOwnShare() {
    #expect(share(["5 AXStaticText: You are viewing Alex Kim's screen"], ShareSignals.zoom, title: "Zoom Meeting")
            == CallShare(active: true, sharer: "Alex Kim", windowTitle: "Zoom Meeting"))
    #expect(share(["5 AXStaticText: Alex Kim's screen"], ShareSignals.zoom).sharer == "Alex Kim")
    // "View Options" shows while viewing a share; the name comes from another element when there is one.
    #expect(share(["6 AXMenuButton: View Options"], ShareSignals.zoom) == CallShare(active: true, windowTitle: "Meet - abc-defg-hij"))
    #expect(share(["6 AXMenuButton: View Options", "5 AXStaticText: Alex Kim's screen"], ShareSignals.zoom).sharer == "Alex Kim")
    #expect(share(["6 AXStaticText: View Options"], ShareSignals.zoom) == .none)
    for line in ["4 AXStaticText: You are screen sharing", "6 AXButton: Stop Share", "6 AXButton: Pause Share"] {
        #expect(share([line], ShareSignals.zoom).isSelf, "\(line)")
    }
    #expect(share(["6 AXButton: Share Screen", "6 AXButton: Mute my audio"], ShareSignals.zoom) == .none)
}

@Test func slackNamesTheSharerAndSaysYourOwnShare() {
    #expect(share(["8 AXStaticText: Alex Kim is sharing their screen"], ShareSignals.slack).sharer == "Alex Kim")
    #expect(share(["8 AXStaticText: Alex Kim is sharing"], ShareSignals.slack).sharer == "Alex Kim")
    #expect(share(["8 AXStaticText: You’re sharing your screen"], ShareSignals.slack).isSelf)
    #expect(share(["8 AXButton: Stop sharing"], ShareSignals.slack).isSelf)
    #expect(share(["8 AXButton: Share screen", "8 AXStaticText: Huddle"], ShareSignals.slack) == .none)
}

@Test func theWindowThatSaidItIsNamedAndYourOwnShareWinsAcrossWindows() {
    let zoom = ShareSignals.zoom
    let windows = [(title: "Zoom Meeting", lines: ["5 AXStaticText: Alex Kim's screen"], phrases: zoom),
                   (title: "Zoom", lines: ["2 AXButton: Stop Share"], phrases: zoom)]
    #expect(ShareSignals.share(in: windows, me: nil) == CallShare(active: true, sharer: "You", isSelf: true, windowTitle: "Zoom"))
    #expect(ShareSignals.share(in: Array(windows.prefix(1)) + [(title: "Zoom", lines: [], phrases: zoom)], me: nil)?.windowTitle
            == "Zoom Meeting")
}

@Test func aShareEndsOnlyAfterItsWordsAreGoneAWhile() {
    let start = Date(timeIntervalSince1970: 1_000)
    let alex = CallShare(active: true, sharer: "Alex Kim", windowTitle: "Meet")
    var tracker = ShareSignals.Tracker()
    #expect(tracker.share == .none)
    tracker.update(alex, at: start)
    #expect(tracker.share == alex)
    // One or two passes that miss the words keep the share.
    tracker.update(CallShare.none, at: start + 1)
    tracker.update(CallShare.none, at: start + 2)
    #expect(tracker.share == alex)
    // Back in time: it carries on, and the clock starts again from there.
    tracker.update(alex, at: start + 2.5)
    tracker.update(CallShare.none, at: start + 5)
    #expect(tracker.share == alex)
    tracker.update(CallShare.none, at: start + 5.5)
    #expect(tracker.share == .none)
    // A new share shows at once.
    let yours = CallShare(active: true, sharer: "You", isSelf: true, windowTitle: "Meet")
    tracker.update(yours, at: start + 6)
    #expect(tracker.share == yours)
}

@Test func meetPresentingAsSeenInARealCall() {
    // The lines Meet in a Chromium browser showed while you presented, from a raw accessibility log (name replaced).
    let lines = ["13 AXButton: Share screen | Share screen",
                 "12 AXGroup/AXLandmarkRegion: Presentation | Presentation",
                 "12 AXStaticText: Picture-in-picture is open because you're screen sharing",
                 "15 AXPopUpButton: You are presenting | You are presenting",
                 "13 AXButton: Stop presenting",
                 "16 AXStaticText: Sam Rivera (You, presenting, annotating)"]
    #expect(share(lines) == CallShare(active: true, sharer: "You", isSelf: true, windowTitle: "Meet - abc-defg-hij"))
    // While Meet is still starting the presentation, nothing is shared yet.
    #expect(share(["14 AXButton: Presentation is starting… | Presentation is starting…", "13 AXButton: Share screen | Share screen"]) == .none)
}

@Test func aCallThatCantBeReadSaysNothingAboutTheShare() {
    // A browser showing another tab exposes no meeting page, and a page with no lines hasn't been read either.
    #expect(ShareSignals.share(in: [], me: nil) == nil)
    #expect(ShareSignals.share(in: [(title: "Meet - abc-defg-hij", lines: [], phrases: ShareSignals.meet)], me: nil) == nil)
    #expect(ShareSignals.share(in: [(title: "Meet - abc-defg-hij", lines: ["9 AXButton: Present now"], phrases: ShareSignals.meet)],
                               me: nil) == CallShare(active: false, windowTitle: "Meet - abc-defg-hij"))
}

@Test func withNoShareTheCallWindowIsNamedOnlyWhenItsTheOneRead() {
    let idle = ["9 AXButton: Present now"]
    #expect(ShareSignals.share(in: [(title: "Meet - abc", lines: idle, phrases: ShareSignals.meet),
                                    (title: "Docs", lines: [], phrases: ShareSignals.meet)], me: nil)?.windowTitle == "Meet - abc")
    // Two meeting pages read at once: which one is the call isn't known, so neither is named.
    let two = ShareSignals.share(in: [(title: "Meet - abc", lines: idle, phrases: ShareSignals.meet),
                                      (title: "Meet - xyz", lines: idle, phrases: ShareSignals.meet)], me: nil)
    #expect(two == CallShare.none)
    // The tracker carries the title with no share, and it says nothing is shared.
    var tracker = ShareSignals.Tracker()
    tracker.update(CallShare(active: false, windowTitle: "Meet - abc"), at: Date())
    #expect(tracker.share == CallShare(active: false, windowTitle: "Meet - abc"))
}

@Test func aShareCarriesOnWhileTheCallCantBeRead() {
    let start = Date(timeIntervalSince1970: 1_000)
    for shown in [CallShare(active: true, sharer: "Alex Kim", windowTitle: "Meet"),
                  CallShare(active: true, sharer: "You", isSelf: true, windowTitle: "Meet")] {
        var tracker = ShareSignals.Tracker()
        tracker.update(shown, at: start)
        // A minute switched to the tab being presented: the share is as it was, with the call out of sight.
        for second in 1...60 { tracker.update(nil, at: start + Double(second)) }
        var hidden = shown
        hidden.callVisible = false
        #expect(tracker.share == hidden)
        // Back on the call with no share's words: one readable pass isn't enough to end it, a few seconds of them are.
        // Until its words are read again it stays out of sight, so the plain call isn't kept under the old sharer.
        tracker.update(CallShare.none, at: start + 61)
        #expect(tracker.share == hidden)
        tracker.update(CallShare.none, at: start + 62)
        #expect(tracker.share.active && !tracker.share.callVisible)
        tracker.update(CallShare.none, at: start + 64)
        #expect(tracker.share == .none)
    }
    // Back on the call with the share still on: the next pass that reads its words shows it again.
    var back = ShareSignals.Tracker()
    let alex = CallShare(active: true, sharer: "Alex Kim", windowTitle: "Meet")
    back.update(alex, at: start)
    back.update(nil, at: start + 30)
    back.update(CallShare.none, at: start + 31)
    #expect(back.share.active && !back.share.callVisible)
    back.update(alex, at: start + 32)
    #expect(back.share == alex)
    // With nothing shared, a call out of sight stays unshared and says so.
    var tracker = ShareSignals.Tracker()
    tracker.update(nil, at: start)
    #expect(!tracker.share.active && !tracker.share.callVisible)
    tracker.update(CallShare.none, at: start + 1)
    #expect(tracker.share == .none)
}

// The browser's own sharing bar, as Dia showed it in a real call (the tab's title kept, it names no one).
private let sharedHere = ["0 AXWindow/AXStandardWindow: Quarterly Plan | Example Docs",
                          "1 AXStaticText: Sharing this tab", "1 AXButton: Stop Sharing"]
private let sharedElsewhere = ["1 AXStaticText: Sharing Quarterly Plan | Example Docs — docs.example.com",
                               "1 AXButton: Share This Tab"]

@Test func diasSharingBarSaysWhichTabYouShare() {
    #expect(ShareSignals.sharedTab(in: [("Quarterly Plan | Example Docs", sharedHere)])
            == CallShare.SharedTab(windowTitle: "Quarterly Plan | Example Docs", visible: true))
    #expect(ShareSignals.sharedTab(in: [("Meet - abc-defg-hij", sharedElsewhere)])
            == CallShare.SharedTab(windowTitle: "Meet - abc-defg-hij", visible: false, title: "Quarterly Plan"))
    // The window showing the shared tab wins over one that only names it.
    #expect(ShareSignals.sharedTab(in: [("Meet - abc-defg-hij", sharedElsewhere), ("Docs", sharedHere)])?.windowTitle == "Docs")
    #expect(ShareSignals.sharedTab(in: [("Meet - abc-defg-hij", ["3 AXButton: Present now"])]) == nil)
    #expect(ShareSignals.sharedTab(in: []) == nil)
}

@Test func chromiumsStockSharingBarCountsToo() {
    #expect(ShareSignals.sharedTab(in: [("Docs", ["5 AXStaticText: Sharing this tab to meet.google.com", "5 AXButton: Stop sharing"])])?
            .visible == true)
    #expect(ShareSignals.sharedTab(in: [("Meet", ["5 AXStaticText: Sharing docs.example.com to meet.google.com",
                                                  "5 AXButton: Share this tab instead"])])
            == CallShare.SharedTab(windowTitle: "Meet", visible: false))
    #expect(ShareSignals.sharedTab(in: [("Meet", ["5 AXButton: View tab: Q3 roadmap"])])
            == CallShare.SharedTab(windowTitle: "Meet", visible: false, title: "Q3 roadmap"))
}

@Test func aTabMerelyTitledSharingSaysNothing() {
    // The bar's words need the bar's own button beside them.
    #expect(ShareSignals.sharedTab(in: [("W", ["4 AXRadioButton/AXTabButton: Sharing ideas for the offsite"])]) == nil)
    #expect(ShareSignals.sharedTab(in: [("W", ["4 AXStaticText: Sharing this tab"])]) == nil)
    #expect(ShareSignals.sharedTab(in: [("W", ["4 AXStaticText: View tab: Q3 roadmap"])]) == nil)
    #expect(ShareSignals.sharedTab(in: [("W", ["4 AXStaticText: Sharing this tab", "4 AXStaticText: Stop Sharing"])]) == nil)
}

@Test func aTabShareIsYourOwnShareWhetherOrNotTheCallCanBeRead() {
    let start = Date(timeIntervalSince1970: 1_000)
    let here = CallShare.SharedTab(windowTitle: "Docs", visible: true)
    var tracker = ShareSignals.Tracker()
    // On the shared tab, Meet's page can't be read, and the bar alone says it's your share.
    tracker.update(nil, tab: here, at: start)
    #expect(tracker.share == CallShare(active: true, sharer: "You", isSelf: true, callVisible: false, sharedTab: here))
    // Back on Meet: the bar names the tab elsewhere, and the call is in sight.
    let elsewhere = CallShare.SharedTab(windowTitle: "Meet - abc-defg-hij", visible: false, title: "Docs")
    tracker.update(CallShare(active: true, sharer: "You", isSelf: true, windowTitle: "Meet - abc-defg-hij"), tab: elsewhere,
                   at: start + 1)
    #expect(tracker.share.sharedTab == elsewhere && tracker.share.callVisible && tracker.share.windowTitle == "Meet - abc-defg-hij")
    // The bar gone ends the share a few seconds later even while the call can't be read.
    tracker.update(nil, at: start + 2)
    #expect(tracker.share.active)
    tracker.update(nil, at: start + 4)
    #expect(!tracker.share.active && !tracker.share.callVisible)
    // A tab share stopped while Meet still says you present (a window or screen now) carries on as Meet's.
    tracker.update(nil, tab: here, at: start + 10)
    let meet = CallShare(active: true, sharer: "You", isSelf: true, windowTitle: "Meet - abc-defg-hij")
    tracker.update(meet, at: start + 11)
    #expect(tracker.share == meet)
}

// Teams in a browser, in a real call's shape: the toolbar's "Share" reads "Stop sharing" while you share.
@Test func teamsPagesSayYourOwnShare() {
    for host in ["teams.microsoft.com", "Teams.Live.com", "teams.cloud.microsoft"] {
        #expect(ShareSignals.phrases(for: .meetingPages, pageHost: host)?.ownControls == ShareSignals.teams.ownControls)
    }
    let title = "Weekly sync | Microsoft Teams"
    let yours = CallShare(active: true, sharer: "You", isSelf: true, windowTitle: title)
    #expect(share(["14 AXButton: Stop sharing | Stop sharing", "12 AXGroup/AXLandmarkMain: Shared content view"],
                  ShareSignals.teams, title: title) == yours)
    // The landmark is there whether or not anyone shares, and the plain "Share" button says nothing.
    #expect(share(["14 AXButton: Share | Share", "12 AXGroup/AXLandmarkMain: Shared content view | Shared content view"],
                  ShareSignals.teams, title: title) == .none)
    // Words only a control may say, and someone else's share, whose wording isn't known yet, say nothing.
    #expect(share(["20 AXStaticText: Stop sharing"], ShareSignals.teams, title: title) == .none)
    #expect(share(["20 AXStaticText: Alex Kim is sharing"], ShareSignals.teams, title: title) == .none)
}

@Test func teamsOwnTabShareIsOneShareFromTheBarAndThePage() {
    let start = Date(timeIntervalSince1970: 1_000)
    let title = "Weekly sync | Microsoft Teams"
    var tracker = ShareSignals.Tracker()
    // On the Teams tab the page says "Stop sharing" and the browser's bar names the shared tab elsewhere.
    let page = ShareSignals.share(in: [(title, ["14 AXButton: Stop sharing"], ShareSignals.teams)], me: nil)
    let tab = CallShare.SharedTab(windowTitle: title, visible: false, title: "Roadmap")
    tracker.update(page, tab: tab, at: start)
    #expect(tracker.share == CallShare(active: true, sharer: "You", isSelf: true, windowTitle: title, sharedTab: tab))
    // Your own share is watched as the tab, never as someone else's share in the call window as well.
    #expect(tracker.share.watchTarget(callPID: 7, includeOwn: true, surface: nil) == nil)
    #expect(tracker.share.watchTarget(callPID: 7, includeOwn: false, surface: nil) == nil)
    var shown = tab
    shown.visible = true
    tracker.update(nil, tab: shown, at: start + 1)
    #expect(tracker.share.watchTarget(callPID: 7, includeOwn: true, surface: nil) == .sharedTab(pid: 7, title: title))
}

// The bar walk over a made-up tree, in the shape a browser window gives.
private final class Element {
    let role: String, subrole: String, text: String
    var children: [Element]
    init(_ role: String, _ subrole: String = "", _ text: String = "", _ children: [Element] = []) {
        (self.role, self.subrole, self.text, self.children) = (role, subrole, text, children)
    }
}

/// A chain of plain groups `levels` deep, ending in `leaf`.
private func nested(_ levels: Int, _ leaf: [Element]) -> [Element] {
    levels == 0 ? leaf : [Element("AXGroup", "", "", nested(levels - 1, leaf))]
}

private func bar(_ window: Element, depth: Int = AccessibilityProbe.barDepth, budget: Int = AccessibilityProbe.barBudget,
                 stopAt: String? = nil) -> [String] {
    AccessibilityProbe.readBar(window, depth: depth, budget: budget) { element in
        if element.text == stopAt { return .stop }
        return .element(role: element.role, subrole: element.subrole, text: element.text, children: element.children)
    }
}

/// Helium's window as a real call logged it: the infobar holding the sharing bar sits at depth 5, the bar and its
/// button at depth 8, beside the page; the vertical tab strip's tabs, each with a close button, at depth 11.
private func heliumWindow(tabs: Int = 60) -> Element {
    let infobar = Element("AXGroup", "AXApplicationGroup", "Infobar Container | Infobar Container", [
        Element("AXGroup", "AXApplicationAlertDialog", "Infobar", [
            Element("AXGroup", "", "", [
                Element("AXGroup", "AXApplicationGroup", "Sharing this tab to teams.microsoft.com | Sharing this tab to teams.microsoft.com",
                        [Element("AXButton", "", "")]),
                Element("AXButton", "", "Stop sharing | Stop sharing"),
            ]),
        ]),
    ])
    let page = Element("AXWebArea", "", "Roadmap", [Element("AXButton", "", "Stop sharing")])
    let toolbar = nested(2, [Element("AXGroup", "", "", [Element("AXButton", "", "Back"), page])])
    let tabStrip = nested(5, [Element("AXGroup", "", "", (0..<tabs).map { index in
        Element("AXRadioButton", "AXTabButton", "Tab \(index)", [Element("AXButton", "", "Close")])
    })])
    return Element("AXWindow", "AXStandardWindow", "Roadmap - Helium", [
        Element("AXGroup", "", "Roadmap - Helium", nested(3, [infobar] + toolbar + tabStrip)),
    ])
}

@Test func heliumsSharingBarAtDepthEightIsRead() {
    let lines = bar(heliumWindow())
    #expect(lines.contains("8 AXGroup/AXApplicationGroup: Sharing this tab to teams.microsoft.com | Sharing this tab to teams.microsoft.com"))
    #expect(lines.contains("8 AXButton: Stop sharing | Stop sharing"))
    #expect(ShareSignals.sharedTab(in: [("Roadmap - Helium", lines)])
            == CallShare.SharedTab(windowTitle: "Roadmap - Helium", visible: true))
    // The page is never entered, and the tabs, past the depth read, stay out.
    #expect(!lines.contains { $0.hasPrefix("9 ") && $0.contains("Stop sharing") })
    #expect(!lines.contains { $0.contains("Tab ") })
    // The old depth (0–7) missed it, as in the call that kept no screens.
    #expect(ShareSignals.sharedTab(in: [("Roadmap - Helium", bar(heliumWindow(), depth: 8))]) == nil)
}

@Test func aLongTabStripAboveTheBarDoesntUseUpTheBudget() {
    // Tabs shallower than the bar, as a horizontal tab strip may be: each costs one element, its close button none.
    let tabs = (0..<300).map { Element("AXRadioButton", "AXTabButton", "Tab \($0)", [Element("AXButton", "", "Close")]) }
    let window = Element("AXWindow", "AXStandardWindow", "Docs", [Element("AXGroup", "", "", tabs)] + heliumWindow().children)
    let lines = bar(window)
    #expect(lines.contains("2 AXRadioButton/AXTabButton: Tab 299"))
    #expect(!lines.contains { $0.contains("Close") })
    #expect(ShareSignals.sharedTab(in: [("Docs", lines)])?.visible == true)
}

@Test func theBarWalkStopsWhenTheAppStopsAnswering() {
    #expect(bar(heliumWindow(), stopAt: "Infobar") == ["0 AXWindow/AXStandardWindow: Roadmap - Helium", "1 AXGroup: Roadmap - Helium",
                                                       "5 AXGroup/AXApplicationGroup: Infobar Container | Infobar Container"])
    #expect(bar(heliumWindow(), budget: 3) == ["0 AXWindow/AXStandardWindow: Roadmap - Helium", "1 AXGroup: Roadmap - Helium"])
}
