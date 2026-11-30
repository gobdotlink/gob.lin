@testable import GoblinCore
import Testing

struct UpdateBlockerTests {
    @Test func nothingBlocksAnIdleInstalledCopy() {
        #expect(UpdateBlocker.first(quitting: false, dictating: false, unsavedHistory: false, notInstalled: false) == nil)
    }

    @Test func namesOnlyTheBlockerToDealWithFirst() {
        #expect(UpdateBlocker.first(quitting: false, dictating: true, unsavedHistory: true, notInstalled: false) == .dictating)
        #expect(UpdateBlocker.first(quitting: false, dictating: false, unsavedHistory: true, notInstalled: false) == .unsavedHistory)
        // Finishing a dictation wouldn't help a copy that can't replace itself.
        #expect(UpdateBlocker.first(quitting: false, dictating: true, unsavedHistory: true, notInstalled: true) == .notInstalled)
        #expect(UpdateBlocker.first(quitting: true, dictating: true, unsavedHistory: true, notInstalled: true) == .quitting)
    }
}
