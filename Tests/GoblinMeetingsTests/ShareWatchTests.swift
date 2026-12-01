import Foundation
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

@Test func someoneElsesShareInATileKeepsOnlyTheTile() {
    let tile = CGRect(x: 250, y: 150, width: 1040, height: 610)
    let found = CallShare(active: true, sharer: "Sam Okafor", windowTitle: "Meet - abc", inTile: true, tile: tile)
    #expect(found.watchTarget(callPID: 7, includeOwn: false, surface: nil) == .callWindow(pid: 7, title: "Meet - abc", crop: tile))
    // Never the whole browser window while the tile isn't found.
    let lost = CallShare(active: true, sharer: "Sam Okafor", windowTitle: "Meet - abc", inTile: true)
    #expect(lost.watchTarget(callPID: 7, includeOwn: false, surface: nil) == nil)
    #expect(lost.unkeptNote(includeOwn: false, surface: nil, target: nil).hasSuffix("couldn't find the shared screen in the call page"))
    // A moved tile is still the same call window to watch, so the stream isn't restarted for it.
    #expect(ScreenShareTarget.callWindow(pid: 7, title: "Meet - abc", crop: tile)
        .watchesSame(as: .callWindow(pid: 7, title: "Meet - abc", crop: tile.offsetBy(dx: 0, dy: 40))))
}

@Test func theCropMustLieInTheWindow() {
    let window = CGRect(x: 100, y: 50, width: 1300, height: 1400)
    #expect(ScreenShareRecorder.sourceRect(CGRect(x: 350, y: 200, width: 1040, height: 610), in: window)
        == CGRect(x: 250, y: 150, width: 1040, height: 610))
    // Mostly scrolled or dragged out of the window: not kept as a sliver.
    #expect(ScreenShareRecorder.sourceRect(CGRect(x: 1000, y: 200, width: 1040, height: 610), in: window) == nil)
}

@Test func nothingIsWatchedWithoutAShare() {
    #expect(CallShare.none.watchTarget(callPID: 7, includeOwn: true, surface: nil) == nil)
}

/// One tick of `unkept`, outside `#expect`, which can't mutate.
private func said(_ unkept: inout UnkeptShare, seen: Bool, capturing: Bool, at date: Date) -> Bool {
    unkept.update(seen: seen, capturing: capturing, at: date)
}

@Test func aShareWithNothingCapturedIsSaidOnce() {
    let start = Date(timeIntervalSince1970: 1_000)
    var unkept = UnkeptShare()
    #expect(!said(&unkept, seen: true, capturing: false, at: start))
    #expect(!said(&unkept, seen: true, capturing: false, at: start + UnkeptShare.after - 1))
    #expect(said(&unkept, seen: true, capturing: false, at: start + UnkeptShare.after))
    #expect(!said(&unkept, seen: true, capturing: false, at: start + 60))
    // A new share is said again.
    #expect(!said(&unkept, seen: false, capturing: false, at: start + 61))
    #expect(!said(&unkept, seen: true, capturing: false, at: start + 62))
    #expect(said(&unkept, seen: true, capturing: false, at: start + 62 + UnkeptShare.after))
}

@Test func aShareThatWasCapturedIsntSaid() {
    let start = Date(timeIntervalSince1970: 1_000)
    var unkept = UnkeptShare()
    #expect(!said(&unkept, seen: true, capturing: false, at: start))
    #expect(!said(&unkept, seen: true, capturing: true, at: start + 2))
    // Lost later in the same share: the recorder says so, not this.
    #expect(!said(&unkept, seen: true, capturing: false, at: start + 30))
    // Nothing seen, nothing said.
    var quiet = UnkeptShare()
    #expect(!said(&quiet, seen: false, capturing: false, at: start))
    #expect(!said(&quiet, seen: false, capturing: false, at: start + 60))
}

@Test func theUnkeptLineSaysWhyAndNamesNoOne() {
    let other = CallShare(active: true, sharer: "Sam Okafor", windowTitle: "Meet - abc", callVisible: false)
    #expect(other.isSeen(surface: nil))
    let line = other.unkeptNote(includeOwn: true, surface: nil, target: nil)
    #expect(line.hasPrefix("shared screens: someone's share") && line.hasSuffix("the call isn't on show") && !line.contains("Sam"))
    var hidden = tab
    hidden.visible = false
    let background = CallShare(active: true, isSelf: true, sharedTab: hidden)
    #expect(background.unkeptNote(includeOwn: true, surface: nil, target: nil).hasSuffix("the tab you share isn't on show"))
    #expect(background.unkeptNote(includeOwn: false, surface: nil, target: nil).hasSuffix("your own shares aren't kept"))
    #expect(CallShare(active: true, isSelf: true).unkeptNote(includeOwn: true, surface: nil, target: nil)
            .hasSuffix("couldn't tell which window or screen you share"))
    #expect(CallShare.none.unkeptNote(includeOwn: true, surface: .display(3), target: .display(3))
            == "shared screens: your share showed for 10 s with nothing captured; the capture didn't start")
    #expect(!CallShare.none.isSeen(surface: nil))
}
