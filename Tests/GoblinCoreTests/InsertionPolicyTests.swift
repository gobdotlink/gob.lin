import Foundation
import Testing
@testable import GoblinCore

private func pasted(_ before: String, _ observed: String, _ inserted: String) -> String? {
    InsertionPolicy.pastedRange(before: before, observed: observed, inserted: inserted)
        .map { (observed as NSString).substring(with: $0) }
}

@Test func pastedRangeFindsThePasteWhereverItLanded() {
    // A quote chip's text counts in the value but not in the caret position, so only the values can be compared.
    let draft = "Assistant quote: the composer reports its caret elsewhere\n "
    #expect(InsertionPolicy.pastedRange(before: draft, observed: draft + "testing one two ", inserted: "testing one two ")
        == NSRange(location: (draft as NSString).length, length: 16))
    #expect(pasted("Before after", "Before middle after", "middle ") == "middle ")
    // An empty paragraph's placeholder line break gives way to the text.
    #expect(pasted("Quote\n\n", "Quote\nhello ", "hello ") == "hello ")
    // Replacing a selection.
    #expect(pasted("Keep this old part", "Keep this new part", "new") == "new")
    // Repeated letters leave more than one place it could be; any of them splits the value correctly.
    let range = InsertionPolicy.pastedRange(before: "ab", observed: "abb", inserted: "b")!
    #expect(("abb" as NSString).replacingCharacters(in: range, with: "") == "ab")
    #expect(pasted("👨‍👩‍👧 then", "👨‍👩‍👧 and 🎉 then", "and 🎉 ") == "and 🎉 ")
}

@Test func pastedRangeRejectsAnythingButOnePaste() {
    #expect(InsertionPolicy.pastedRange(before: "unchanged", observed: "unchanged", inserted: "unchanged") == nil)
    #expect(InsertionPolicy.pastedRange(before: "draft", observed: "draft", inserted: "x") == nil)
    // The app rewrote the text as it arrived.
    #expect(InsertionPolicy.pastedRange(before: "a ", observed: "a it’s ", inserted: "it's ") == nil)
    // Something else changed as well.
    #expect(InsertionPolicy.pastedRange(before: "one two", observed: "One two three", inserted: " three") == nil)
    #expect(InsertionPolicy.pastedRange(before: "draft", observed: "", inserted: "") == nil)
    #expect(InsertionPolicy.pastedRange(before: "a long draft", observed: "short", inserted: "x") == nil)
}

@Test func forwardedRangeNeedsTheOnlyCopy() {
    // T3 Code moved a paste made on its page into the empty message box.
    #expect(InsertionPolicy.forwardedRange(of: "testing one two ", in: "testing one two ") == NSRange(location: 0, length: 16))
    #expect(InsertionPolicy.forwardedRange(of: "and 🎉 ", in: "👨‍👩‍👧 and 🎉 then") == NSRange(location: 9, length: 7))
    // The paste never arrived, or the field already held the same words.
    #expect(InsertionPolicy.forwardedRange(of: "testing ", in: "\n") == nil)
    #expect(InsertionPolicy.forwardedRange(of: "You can do this ", in: "You can do this You can do this ") == nil)
    #expect(InsertionPolicy.forwardedRange(of: "aa", in: "aaa") == nil)
    #expect(InsertionPolicy.forwardedRange(of: "", in: "anything") == nil)
}

@Test func clipboardRestoresOnlyAfterThePasteLands() {
    func restores(read: Bool = true, focused: Int32 = 7, before: String? = "Quote ", expected: String? = "Quote hi ",
                  observed: String?, count: Int = 3) -> Bool {
        InsertionPolicy.mayRestoreClipboard(providerRead: read, targetPID: 7, focusedPID: focused, before: before,
                                            expected: expected, observed: observed, inserted: "hi ",
                                            ownedChangeCount: 3, currentChangeCount: count)
    }
    #expect(restores(observed: "Quote hi "))
    // The caret was reported in another text space, so the expected value was wrong; the paste still landed.
    #expect(restores(expected: "Quhi ote ", observed: "Quote hi "))
    #expect(!restores(observed: "Quote "))
    #expect(!restores(read: false, observed: "Quote hi "))
    #expect(!restores(focused: 8, observed: "Quote hi "))
    #expect(!restores(observed: "Quote hi ", count: 4))
    #expect(!restores(before: nil, observed: "Quote hi "))
    #expect(!restores(observed: nil))
}

@Test func aTakeFitsItsNeighboursWithoutDoublingSpaces() {
    for previous in "É7.,;:!?…)]}”" {
        #expect(InsertionPolicy.prefix(after: previous, before: "hello") == " ")
    }
    for previous in " \t\n([{“/@-" {
        #expect(InsertionPolicy.prefix(after: previous, before: "hello") == "")
    }
    for text in [" already spaced", "\nnew line", ", please", "!"] {
        #expect(InsertionPolicy.prefix(after: "a", before: text) == "")
    }
    for next in " \t\n.,;:!?…)]}”’»\"" {
        #expect(InsertionPolicy.text("hello", trailingSpace: true, before: next) == "hello")
    }
    #expect(InsertionPolicy.text("hello", trailingSpace: true, before: "w") == "hello ")
    #expect(InsertionPolicy.text("hello", trailingSpace: false, before: "w") == "hello")
    #expect(InsertionPolicy.text("hello ", trailingSpace: true, before: "w") == "hello ")
}

@Test func spacingDistinguishesOpeningQuotesFromApostrophes() throws {
    let name = try #require(DictationContext(promptFields: ["text_before_cursor": "O’", "selected_text": "Brian"]))
    #expect(InsertionPolicy.prefix(in: name, before: "Brien") == "")
    for quote in ["\"", "'"] {
        let speech = try #require(DictationContext(promptFields: ["text_before_cursor": "She said ", "text_after_cursor": quote + "hello" + quote]))
        #expect(InsertionPolicy.text("quietly", trailingSpace: true, context: speech) == "quietly ")
        let closing = try #require(DictationContext(promptFields: ["text_after_cursor": quote + ", she said."]))
        #expect(InsertionPolicy.text("hello", trailingSpace: true, context: closing) == "hello")
    }
    let possessive = try #require(DictationContext(promptFields: ["selected_text": "Jo", "text_after_cursor": "'s"]))
    #expect(InsertionPolicy.text("Lee", trailingSpace: true, context: possessive) == "Lee")
    let numbered = try #require(DictationContext(promptFields: ["selected_text": "GPT-4", "text_after_cursor": "'s release"]))
    #expect(InsertionPolicy.text("GPT-5", trailingSpace: true, context: numbered) == "GPT-5")
    let numberedCurly = try #require(DictationContext(promptFields: ["text_before_cursor": "GPT-4’", "selected_text": "s"]))
    #expect(InsertionPolicy.prefix(in: numberedCurly, before: "s") == "")
}

@Test func undoOfAReplacementCannotBecomeASyncedCorrection() throws {
    let before = "Phone: 1234567890", after = "Phone: none"
    let replacement = try #require(EditObservation.Replacement(before: before, expected: after, inserted: " none"))
    func sample(_ value: String) -> EditObservation.Sample {
        EditObservation.evaluate(prefix: "Phone: ", inserted: "none", suffix: "", current: value, restored: " ", replacement: replacement)
    }
    #expect(sample(before) == .deleted)
    #expect(sample(after) == .region(text: "none", distance: 0))
    #expect(sample("Phone: one") == .region(text: "one", distance: 1))
    let name = try #require(EditObservation.Replacement(before: "O’Brian", expected: "O’Brien", inserted: "Brien"))
    #expect(EditObservation.evaluate(prefix: "O’", inserted: "Brien", suffix: "", current: "O’Brian", replacement: name) == .deleted)
    #expect(EditObservation.Replacement(before: nil, expected: after, inserted: " none") == nil)
    #expect(EditObservation.Replacement(before: after, expected: after, inserted: " none") == nil)
}

@Test func aLeadingSpaceIsPastedButNotCountedAsADictatedWord() throws {
    let field = "🧌 Can, please?", selection = (field as NSString).range(of: ",")
    let cursor = NSRange(location: selection.location, length: 0)
    let context = DictationContext(application: nil, windowTitle: nil, fieldText: field, selection: cursor)
    let lead = InsertionPolicy.prefix(after: context.textBefore.last, before: "you help")
    let text = lead + InsertionPolicy.text("you help", trailingSpace: true, before: context.textAfter.first)
    let expected = try #require(InsertionPolicy.expectedValue(before: field, selectedRange: cursor, inserted: text))
    #expect(expected == "🧌 Can you help, please?")
    let span = try #require(InsertionPolicy.span(of: text, at: cursor.location, lead: lead.utf16.count, in: expected))
    #expect(span.dictated == "you help")
    #expect(EditObservation.evaluate(prefix: span.prefix, inserted: span.dictated, suffix: span.suffix, current: field, restored: lead) == .deleted)
}

@Test func aRestoredFullStopSitsBeforeTheTakeAndOutsideItsSpan() {
    let before = "Please make that change", take = InsertionPolicy.text("Also check the logs", trailingSpace: true)
    let lead = InsertionPolicy.prefix(after: before.last, before: "Also check the logs", restoringFullStop: true)
    #expect(InsertionPolicy.prefix(after: before.last, before: " Also check the logs", restoringFullStop: true) == ".")
    #expect(before + lead + InsertionPolicy.text("Also check the logs", trailingSpace: false) == "Please make that change. Also check the logs")
    let location = (before as NSString).length
    let expected = InsertionPolicy.expectedValue(before: before, selectedRange: NSRange(location: location, length: 0), inserted: lead + take)
    #expect(expected == "Please make that change. Also check the logs ")
    let span = InsertionPolicy.span(of: lead + take, at: location, lead: (lead as NSString).length, in: expected!)
    #expect(span?.prefix == "Please make that change. " && span?.dictated == "Also check the logs " && span?.suffix == "")
    // A later edit is measured against what was dictated; the full stop is part of the text around it.
    #expect(EditObservation.evaluate(prefix: span!.prefix, inserted: span!.dictated, suffix: span!.suffix,
                                     current: "Please make that change. Also check the error logs ")
        == .region(text: "Also check the error logs ", distance: 6))
    #expect(InsertionPolicy.span(of: take, at: location, in: before + take)?.dictated == take)
    #expect(InsertionPolicy.span(of: take, at: location + 1, in: before + take) == nil)
    #expect(InsertionPolicy.span(of: ". ", at: 0, lead: 3, in: ". ") == nil)
}

@Test func aPasteWhoseTrailingSpacesWereDroppedStillLands() {
    func restores(before: String, selection: NSRange, observed: String, inserted: String, emptyLineBreak: Bool = false) -> Bool {
        let expected = InsertionPolicy.expectedValue(before: before, selectedRange: selection, inserted: inserted,
                                                     replacesEmptyLineBreak: emptyLineBreak)
        return InsertionPolicy.mayRestoreClipboard(providerRead: true, targetPID: 7, focusedPID: 7, before: before,
                                                   expected: expected, observed: observed, inserted: inserted,
                                                   ownedChangeCount: 3, currentChangeCount: 3)
    }
    // Slack's empty message box reports a line break, and drops the space a paste ends with.
    #expect(restores(before: "\n", selection: NSRange(location: 0, length: 0), observed: "Hello there",
                     inserted: "Hello there ", emptyLineBreak: true))
    let landed = InsertionPolicy.landedPaste(before: "\n", observed: "Hello there", inserted: "Hello there ")
    #expect(landed?.text == "Hello there" && landed?.range == NSRange(location: 0, length: 11))
    // In the middle of a draft: Slack drops the pasted text's own trailing space, so it meets the word after it.
    #expect(restores(before: "Thanks, see you", selection: NSRange(location: 8, length: 0),
                     observed: "Thanks, that workssee you", inserted: "that works "))
    let middle = InsertionPolicy.landedPaste(before: "Thanks, see you", observed: "Thanks, that workssee you", inserted: "that works ")
    #expect(middle?.text == "that works" && middle?.range == NSRange(location: 8, length: 10))
    // An app that keeps the space still matches the whole transcript.
    #expect(InsertionPolicy.landedPaste(before: "Thanks, see you", observed: "Thanks, that works see you",
                                        inserted: "that works ")?.text == "that works ")
    #expect(restores(before: "Draft ", selection: NSRange(location: 6, length: 0), observed: "Draft and more",
                     inserted: "and more "))
    #expect(InsertionPolicy.landedPaste(before: "Draft ", observed: "Draft and more", inserted: "and more ")?.range
        == NSRange(location: 6, length: 8))
    // Every line loses its trailing spaces; a carriage return before a line break stays.
    #expect(InsertionPolicy.strippingTrailingSpaces("First line  \r\nSecond line \nThird ") == "First line\r\nSecond line\nThird")
    #expect(restores(before: "\n", selection: NSRange(location: 0, length: 0), observed: "First point.\nSecond point.",
                     inserted: "First point. \nSecond point. ", emptyLineBreak: true))
}

@Test func onlyDroppedTrailingSpacesAreForgiven() {
    let inserted = "Hello there "
    // Anything else missing or changed is not the paste.
    #expect(InsertionPolicy.landedPaste(before: "\n", observed: "Hello ther", inserted: inserted) == nil)
    #expect(InsertionPolicy.landedPaste(before: "\n", observed: "hello there", inserted: inserted) == nil)
    #expect(InsertionPolicy.landedPaste(before: "Draft", observed: "DraftHello there!", inserted: inserted) == nil)
    // Leading spaces and other whitespace are kept by the apps that drop trailing ones.
    #expect(InsertionPolicy.landedPaste(before: "a", observed: "aHello", inserted: " Hello ") == nil)
    #expect(InsertionPolicy.strippingTrailingSpaces("tab\t") == "tab\t")
    // A paste of nothing but spaces leaves nothing to find.
    #expect(InsertionPolicy.landedPaste(before: "Draft old", observed: "Draft", inserted: "  ") == nil)
    #expect(!InsertionPolicy.mayRestoreClipboard(providerRead: true, targetPID: 7, focusedPID: 7, before: "\n",
                                                 expected: inserted, observed: "\n", inserted: inserted,
                                                 ownedChangeCount: 3, currentChangeCount: 3))
}

@Test func aChangeAfterTheAppTookThePasteIsNotAFailure() {
    func change(read: Bool = true, sameApp: Bool = true, secure: Bool = false, match: Bool = false) -> InsertionPolicy.FocusChange {
        InsertionPolicy.focusChange(providerRead: read, sameAppFrontmost: sameApp, secure: secure, forwardedMatch: match)
    }
    // The app moved the paste into the field it now focuses.
    #expect(change(match: true) == .forwarded)
    // The field changed or lost focus within the app, as when the message was sent at once: likely landed, unconfirmed.
    #expect(change() == .unconfirmed)
    // The app never took the paste, another app is in front, or the field went secure: the target changed.
    #expect(change(read: false) == .targetChanged)
    #expect(change(read: false, match: true) == .targetChanged)
    #expect(change(sameApp: false, match: true) == .targetChanged)
    #expect(change(secure: true, match: true) == .targetChanged)
}

@Test func aForwardedPasteIsTheFieldsOnlyCopy() {
    #expect(InsertionPolicy.forwardedPaste(of: "testing one two ", in: "testing one two ")?.text == "testing one two ")
    // An app that drops trailing spaces as it moves the paste.
    let stripped = InsertionPolicy.forwardedPaste(of: "testing one two ", in: "Draft: testing one two")
    #expect(stripped?.text == "testing one two" && stripped?.range == NSRange(location: 7, length: 15))
    #expect(InsertionPolicy.forwardedPaste(of: "hi ", in: "hi hi ") == nil)
    #expect(InsertionPolicy.forwardedPaste(of: "testing ", in: "\n") == nil)
    #expect(InsertionPolicy.forwardedPaste(of: "testing ", in: "") == nil)
}

@Test func aForwardedPasteIsNotPartOfALongerWord() {
    // "yes " lands as "yes" once Slack-style trimming drops its space; "yesterday" holds it but isn't it.
    #expect(InsertionPolicy.forwardedPaste(of: "yes ", in: "see you yesterday") == nil)
    #expect(InsertionPolicy.forwardedPaste(of: "yes ", in: "eyes ") == nil)
    #expect(InsertionPolicy.forwardedPaste(of: "yes ", in: "I said yes")?.text == "yes")
    #expect(InsertionPolicy.forwardedPaste(of: "Hello there ", in: "Hello there ")?.range == NSRange(location: 0, length: 12))
    // Punctuation at the edge doesn't need a boundary.
    #expect(InsertionPolicy.forwardedPaste(of: "ok. ", in: "fine,ok.")?.text == "ok.")
}

@Test func commandUsesOnlyAValidNonemptyUTF16Selection() {
    let value = "🌙 a b\nend"
    let range = NSRange(location: 3, length: 4)
    #expect(InsertionPolicy.selectedText(in: value, range: range) == "a b\n")
    #expect(InsertionPolicy.expectedValue(before: value, selectedRange: range, inserted: "ab") == "🌙 abend")
    for bad in [nil, NSRange(location: 1, length: 2), NSRange(location: 0, length: 0),
                NSRange(location: NSNotFound, length: 1), NSRange(location: 3, length: Int.max)] {
        #expect(InsertionPolicy.selectedText(in: value, range: bad) == nil)
    }
    #expect(InsertionPolicy.selectedText(in: nil, range: range) == nil)
}

@Test func commandsMayMoveToACaretButNeverOverwriteAnotherSelection() {
    let document = "one one", first = NSRange(location: 0, length: 3)
    func allowed(_ value: String, _ range: NSRange, same: Bool = true, original: String? = document) -> Bool {
        InsertionPolicy.allowsCommand(in: value, range: range, sameField: same, originalValue: original,
                                      originalRange: first, source: "one")
    }
    #expect(allowed(document, first))
    #expect(allowed("", NSRange(location: 0, length: 0), same: false, original: nil))
    #expect(allowed("Reply ", NSRange(location: 6, length: 0), same: false))
    #expect(!allowed(document, first, same: false))
    #expect(!allowed(document, NSRange(location: 4, length: 3)))
    #expect(!allowed("one two", first))
    #expect(!allowed("🌙", NSRange(location: 1, length: 0)))
    #expect(!allowed("", NSRange(location: NSNotFound, length: 0)))
}

@Test func commandRecoveryRequiresTheExactEditAndClipboardHandoff() {
    func verifies(_ before: String, _ expected: String, _ observed: String, _ inserted: String,
                  read: Bool = true, count: Int = 3) -> Bool {
        InsertionPolicy.mayRestoreClipboard(providerRead: read, targetPID: 7, focusedPID: 7,
            before: before, expected: expected, observed: observed, inserted: inserted,
            ownedChangeCount: 3, currentChangeCount: count, replacingSelection: true)
    }
    #expect(verifies("ONE two", "One two", "One two", "One "))
    #expect(!verifies("ONE two", "One two", "Onetwo", "One "))
    #expect(!verifies("x x", "a x", "x a", "a"))
    #expect(!verifies("x x", "a x", "a x", "a", read: false))
    #expect(!verifies("x x", "a x", "a x", "a", count: 4))
    #expect(verifies("e\u{301}", "é", "é", "é"))
    #expect(!verifies("e\u{301}", "é", "e\u{301}", "é"))
}

@Test func commandReselectsOnlyTheVerifiedReplacementBeforeTheCaretMoves() {
    let expected = "Keep 🧌 together"
    func range(_ observed: String?, _ caret: NSRange) -> NSRange? {
        InsertionPolicy.replacementRange("🧌", at: 5, expected: expected, observed: observed, caret: caret)
    }
    let end = NSRange(location: 7, length: 0)
    #expect(range(expected, end) == NSRange(location: 5, length: 2))
    #expect(range("Keep 🧌 together!", end) == nil)
    #expect(range(expected, NSRange(location: 0, length: 0)) == nil)
    #expect(range(expected, NSRange(location: 7, length: 1)) == nil)
    #expect(range(nil, end) == nil)
}

@Test func pasteShortcutChoosesOneActionPerPress() {
    var shortcut = PasteShortcut()
    #expect(shortcut.press(at: 1, pid: 7) == true)
    #expect(shortcut.press(at: 1.2, pid: 7) == false)
    #expect(shortcut.release(at: 1.29, pid: 7) == .pasteLast)
    #expect(shortcut.hold(pid: 7) == nil)
    #expect(shortcut.press(at: 2, pid: 7) == true)
    #expect(shortcut.hold(pid: 7) == .browse)
    #expect(shortcut.press(at: 2.4, pid: 7) == false)
    #expect(shortcut.hold(pid: 7) == nil)
    #expect(shortcut.release(at: 2.5, pid: 7) == nil)
    #expect(shortcut.press(at: 3, pid: 7) == true)
    #expect(shortcut.press(at: 3.2, pid: 7) == false)
    #expect(shortcut.release(at: 3.3, pid: 7) == .browse)
}

@Test func pasteShortcutRejectsStrayReleasesAndAppSwitches() {
    var shortcut = PasteShortcut()
    #expect(shortcut.release(at: 0, pid: 7) == nil)
    #expect(shortcut.press(at: 1, pid: 7) == true)
    #expect(shortcut.release(at: 1.1, pid: 8) == nil)
    #expect(shortcut.press(at: 2, pid: 7) == true)
    #expect(shortcut.hold(pid: 8) == nil)
    #expect(shortcut.release(at: 2.4, pid: 7) == nil)
}
