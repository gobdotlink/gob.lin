import Testing
@testable import GoblinMeetings

private let tab = CallShare.SharedTab(windowTitle: "Roadmap - Dia", visible: true)

@Test func ownWindowOrDisplayFromTheLogIsWatchedEvenWithoutThePagesWords() {
    // The page said nothing about presenting, and the call page isn't on show: the log alone decides.
    let unread = CallShare(active: false, callVisible: false)
    #expect(unread.watchTarget(callPID: 7, includeOwn: true, surface: .window(11239)) == .window(11239))
    #expect(unread.watchTarget(callPID: 7, includeOwn: true, surface: .display(3)) == .display(3))
    #expect(unread.isOwn(surface: .display(3)))
    // A live surface wins over a tab the bar names.
    let both = CallShare(active: true, isSelf: true, sharedTab: tab)
    #expect(both.watchTarget(callPID: 7, includeOwn: true, surface: .window(5)) == .window(5))
}

@Test func ownSharedTabIsWatchedOnlyWhileOnShow() {
    let shown = CallShare(active: true, isSelf: true, windowTitle: "Meet - abc", sharedTab: tab)
    #expect(shown.watchTarget(callPID: 7, includeOwn: true, surface: nil) == .sharedTab(pid: 7, title: "Roadmap - Dia"))
    var hidden = tab
    hidden.visible = false
    let background = CallShare(active: true, isSelf: true, sharedTab: hidden)
    #expect(background.watchTarget(callPID: 7, includeOwn: true, surface: nil) == nil)
}

@Test func ownTabAndTheCallWindowAreDifferentTargets() {
    // A call window's title changes with every badge and keeps the stream; moving to or from your own tab doesn't.
    let call = ScreenShareTarget.callWindow(pid: 7, title: "Meet - abc")
    #expect(call.watchesSame(as: .callWindow(pid: 7, title: "(1) Meet - abc")))
    #expect(!call.watchesSame(as: .sharedTab(pid: 7, title: "Meet - abc")))
    #expect(!ScreenShareTarget.sharedTab(pid: 7, title: "Roadmap").watchesSame(as: call))
}

@Test func ownShareWithNothingFoundIsNeverGuessed() {
    let presenting = CallShare(active: true, isSelf: true, windowTitle: "Meet - abc")
    #expect(presenting.isOwn(surface: nil))
    #expect(presenting.watchTarget(callPID: 7, includeOwn: true, surface: nil) == nil)
}

@Test func ownSharesAreLeftAloneWhenNotKept() {
    let shown = CallShare(active: true, isSelf: true, sharedTab: tab)
    #expect(shown.watchTarget(callPID: 7, includeOwn: false, surface: .window(5)) == nil)
    #expect(shown.watchTarget(callPID: 7, includeOwn: false, surface: nil) == nil)
}

@Test func someoneElsesShareIsWatchedOnlyWhileTheCallShows() {
    let visible = CallShare(active: true, sharer: "Sam Okafor", windowTitle: "Meet - abc", callVisible: true)
    #expect(!visible.isOwn(surface: nil))
    #expect(visible.watchTarget(callPID: 7, includeOwn: false, surface: nil) == .callWindow(pid: 7, title: "Meet - abc"))
    let hidden = CallShare(active: true, sharer: "Sam Okafor", windowTitle: "Meet - abc", callVisible: false)
    #expect(hidden.watchTarget(callPID: 7, includeOwn: true, surface: nil) == nil)
}

@Test func nothingIsWatchedWithoutAShare() {
    #expect(CallShare.none.watchTarget(callPID: 7, includeOwn: true, surface: nil) == nil)
}
