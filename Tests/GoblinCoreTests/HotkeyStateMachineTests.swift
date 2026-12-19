import Testing
@testable import GoblinCore

@Test func longDictationRequiresAnotherDeliberateCancelWithinThreeSeconds() {
    let start = ContinuousClock.now
    let threshold = start + .seconds(10)
    var cancel = DictationCancellation()
    #expect(cancel.request(.escape, startedAt: start, at: threshold - .milliseconds(1)) == .discard)
    #expect(cancel.request(.escape, startedAt: start, at: threshold) == .confirm(until: threshold + .seconds(3)))
    #expect(cancel.request(.escape, startedAt: start, at: threshold + .milliseconds(10)) == .keepRecording)
    #expect(cancel.request(.chord, startedAt: start, at: threshold + .seconds(1)) == .keepRecording)
    #expect(cancel.request(.button, startedAt: start, at: threshold + .seconds(2)) == .discard)
}

@Test func retainedPreRollCountsTowardDiscardProtection() {
    let start = ContinuousClock.now
    let time = start + .milliseconds(9_700)
    var cancel = DictationCancellation()
    #expect(cancel.request(.chord, startedAt: start, at: time, recorded: .seconds(10)) == .keepRecording)
    #expect(cancel.request(.escape, startedAt: start, at: time, recorded: .milliseconds(10_200)) == .confirm(until: time + .seconds(3)))
}

@Test func cancellationRearmsAtExpiryAndIgnoresStaleRequestsAndChords() {
    let start = ContinuousClock.now
    var first = DictationCancellation()
    #expect(first.request(.button, startedAt: start, at: start + .seconds(12)) == .confirm(until: start + .seconds(15)))
    #expect(first.request(.escape, startedAt: start, at: start + .seconds(15)) == .confirm(until: start + .seconds(18)))
    var next = DictationCancellation()
    let nextStart = start + .seconds(16)
    #expect(next.request(.escape, startedAt: nextStart, at: start + .seconds(15)) == .keepRecording)
    #expect(next.request(.chord, startedAt: nextStart, at: nextStart + .seconds(12)) == .keepRecording)
    #expect(next.request(.escape, startedAt: nextStart, at: nextStart + .seconds(13)) == .confirm(until: nextStart + .seconds(16)))
    #expect(next.request(.escape, startedAt: nextStart, at: nextStart + .seconds(14)) == .discard)
}

/// Each press that can start a take prepares it, and each preparation ends in exactly one take or one abandon, so
/// the microphone opened at key-down always has an owner that closes it.
@Test func pressPreparesAndEveryPreparationEndsOnce() {
    var tap = HotkeyStateMachine()
    #expect(tap.press(at: 1) == [.prepareRecording])
    #expect(tap.release(at: 1.1) == [.beginRecording(.handsFree)])
    #expect(tap.press(at: 2).isEmpty, "the press that ends a hands-free take prepares nothing")
    #expect(tap.release(at: 2.1) == [.finishRecording(queueForProcessing: false)])

    var hold = HotkeyStateMachine()
    #expect(hold.press(at: 1) == [.prepareRecording])
    #expect(hold.tick(at: 1.2).isEmpty)
    #expect(hold.tick(at: 1.31) == [.beginRecording(.hold)])
    #expect(hold.cancel() == [.cancelRecording], "a take that began is cancelled, not abandoned")
    #expect(hold.release(at: 1.5).isEmpty)

    var chord = HotkeyStateMachine()
    #expect(chord.press(at: 1) == [.prepareRecording])
    #expect(chord.chord() == [.abandonPreparation])
    #expect(chord.chord().isEmpty, "abandoned once")
    #expect(chord.tick(at: 1.4).isEmpty && chord.release(at: 1.5).isEmpty)
}

@Test func pressesThatCannotStartATakePrepareNothing() {
    var state = HotkeyStateMachine()
    #expect(state.press(at: 1) == [.prepareRecording])
    #expect(state.press(at: 1.05).isEmpty, "a repeat press")
    #expect(state.release(at: 1.1) == [.beginRecording(.handsFree)])
    #expect(state.press(at: 1.15).isEmpty, "inside the 80 ms debounce, while recording")
    #expect(state.release(at: 1.16).isEmpty)
    #expect(state.press(at: 1.5).isEmpty, "the press that ends the take")
    #expect(state.release(at: 1.6) == [.finishRecording(queueForProcessing: false)])
    #expect(state.press(at: 1.65).isEmpty, "inside the debounce after a release")
    #expect(state.release(at: 1.7).isEmpty)
}

@Test func cancellingAPendingPressAbandonsIt() {
    var state = HotkeyStateMachine()
    #expect(state.cancel().isEmpty, "nothing pressed, nothing to abandon")
    #expect(state.press(at: 1) == [.prepareRecording])
    #expect(state.cancel() == [.abandonPreparation], "Escape, suspension or the recorder before the threshold")
    #expect(state.cancel().isEmpty)
    #expect(state.tick(at: 1.4).isEmpty, "a queued threshold tick can't begin an abandoned press")
    #expect(state.press(at: 2) == [.prepareRecording])
    #expect(state.release(at: 2.4) == [.beginRecording(.hold), .finishRecording(queueForProcessing: false)],
            "a release after a missed threshold still begins, without abandoning")
}

@Test func commandsTapOrHoldAndCannotTakeOverDictation() {
    var state = HotkeyStateMachine()
    #expect(state.press(at: 1, command: true) == [.prepareCommand])
    #expect(state.release(at: 1.1) == [.beginRecording(.commandHandsFree)])
    #expect(state.press(at: 1.3).isEmpty)
    #expect(state.release(at: 1.4).isEmpty)
    #expect(state.recording == .commandHandsFree)
    #expect(state.press(at: 1.6, command: true).isEmpty)
    #expect(state.release(at: 1.7) == [.finishRecording(queueForProcessing: false)])
    state.processingCompleted()
    #expect(state.recording == nil)
    #expect(state.press(at: 2, command: true) == [.prepareCommand])
    #expect(state.press(at: 2.1).isEmpty)
    #expect(state.tick(at: 2.31) == [.beginRecording(.command)])
    #expect(state.cancel() == [.cancelRecording])
    #expect(state.release(at: 2.7).isEmpty)
    #expect(state.press(at: 3, command: true) == [.prepareCommand])
    #expect(state.tick(at: 3.31) == [.beginRecording(.command)])
    #expect(state.release(at: 4) == [.finishRecording(queueForProcessing: false)])
    #expect(state.press(at: 5) == [.prepareRecording])
    #expect(state.release(at: 5.1) == [.beginRecording(.handsFree)])
    #expect(state.press(at: 6, command: true).isEmpty)
    #expect(state.release(at: 6.6).isEmpty)
    #expect(state.recording == .handsFree)
    #expect(state.processingCount == 1)
}

@Test func commandChordsDoNotDebounceTheTalkKey() {
    var keys = HotkeyStateMachine()
    #expect(keys.press(at: 1, command: true) == [.prepareCommand])
    #expect(keys.chord() == [.abandonPreparation])
    #expect(keys.release(at: 1.1).isEmpty)
    #expect(keys.press(at: 1.15) == [.prepareRecording])
    #expect(keys.tick(at: 1.46) == [.beginRecording(.hold)])
    #expect(keys.release(at: 1.5) == [.finishRecording(queueForProcessing: false)])
    #expect(keys.press(at: 1.54, command: true) == [.prepareCommand])
    #expect(keys.release(at: 1.55) == [.beginRecording(.commandHandsFree)])
    #expect(keys.press(at: 1.57, command: true).isEmpty)
    #expect(keys.cancel() == [.cancelRecording])
    #expect(keys.press(at: 2, command: true) == [.prepareCommand])
    #expect(keys.release(at: 2.4) == [.abandonPreparation])
}
