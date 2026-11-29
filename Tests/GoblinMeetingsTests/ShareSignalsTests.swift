import Foundation
import Testing
@testable import GoblinMeetings

// Lines are made up in the probe's shape, "<depth> <role>/<subrole>: <text>"; names are invented.

private func share(_ lines: [String], _ phrases: ShareSignals.Phrases = ShareSignals.meet, me: String? = nil,
                   title: String = "Meet - abc-defg-hij") -> CallShare {
    ShareSignals.share(in: [(title, lines, phrases)], me: me)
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
    #expect(ShareSignals.phrases(for: .meetingPages, pageHost: "teams.microsoft.com") == nil)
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
    #expect(ShareSignals.share(in: Array(windows.prefix(1)) + [(title: "Zoom", lines: [], phrases: zoom)], me: nil).windowTitle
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
    tracker.update(.none, at: start + 1)
    tracker.update(.none, at: start + 2)
    #expect(tracker.share == alex)
    // Back in time: it carries on, and the clock starts again from there.
    tracker.update(alex, at: start + 2.5)
    tracker.update(.none, at: start + 5)
    #expect(tracker.share == alex)
    tracker.update(.none, at: start + 5.5)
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
