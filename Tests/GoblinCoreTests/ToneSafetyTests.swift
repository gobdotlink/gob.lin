import Foundation
import Testing
@testable import GoblinCore

@Test func tonesKeepProtectedTextAndUseTheSamePreviewFormatter() {
    #expect(DictationTone.formal.preview == "Please send the update to Maya after we check Postgres.")
    #expect(DictationTone.casual.preview == "Please send the update to Maya after we check Postgres")
    #expect(DictationTone.veryCasual.preview == "please send the update to Maya after we check Postgres")
    let text = "Please send `Hello; WORLD.` to Maya. Then visit https://Example.com/A;B."
    #expect(ToneFormatter.format(text, tone: .veryCasual, protectedTerms: ["Maya"]) == "please send `Hello; WORLD.` to Maya. then visit https://Example.com/A;B.")
    #expect(ToneFormatter.format("Maya uses OpenAI and JSON.", tone: .veryCasual, protectedTerms: ["Maya"]) == "Maya uses OpenAI and JSON")
    #expect(ToneFormatter.format("Who did this?", tone: .veryCasual) == "who did this?")
    #expect(ToneFormatter.format("wait...", tone: .casual) == "Wait...")
    #expect(ToneFormatter.format("hello world", tone: .formal) == "Hello world.")
    #expect(ToneFormatter.format("Please visit HTTPS://example.com/a;b", tone: .casual) == "Please visit HTTPS://example.com/a;b")
    #expect(ToneFormatter.format("Please check the U.S.", tone: .veryCasual) == "please check the U.S.")
    #expect([ToneFormatter.format("Please send JSON", tone: .formal), ToneFormatter.format("Please visit https://example.com", tone: .formal)] == ["Please send JSON.", "Please visit https://example.com"])
}

@Test func formatterReportsOnlyAFullStopItRemoved() {
    func removed(_ text: String, _ tone: DictationTone = .casual, terms: [String] = []) -> Bool {
        let formatted = ToneFormatter.formatted(text, tone: tone, protectedTerms: terms)
        #expect(formatted.text == ToneFormatter.format(text, tone: tone, protectedTerms: terms))
        return formatted.removedFullStop
    }
    #expect(removed("Make that change.") && removed("make that change.", .veryCasual) && removed(#""Send it.""#))
    #expect(removed("Send it to Postgres.", terms: ["Postgres"]))
    // Unfinished, or ending in something other than a sentence's full stop.
    #expect(!removed("and I think") && !removed("Really?") && !removed("Great!") && !removed("") && !removed("  "))
    #expect(!removed("wait...") && !removed("wait…") && !removed("Please check the U.S.") && !removed("For example, e.g."))
    #expect(!removed("See https://example.com/a.") && !removed("Run `make test.`") && !removed("Use ```make.```"))
    // Formal never removes it.
    #expect(!removed("Make that change.", .formal) && !removed("make that change", .formal))
}

@Test func aFinishedTakeIsFinishedWhoeverLeftItsFullStopOut() {
    #expect(ToneFormatter.leftOutFullStop(said: "Make that change.", typed: "Make that change", tone: .casual))
    #expect(ToneFormatter.leftOutFullStop(said: "He said \"make that change.\"", typed: "He said \"make that change\"", tone: .veryCasual))
    // Trailed off, an ellipsis, a question, still ending in punctuation, or Formal: not a full stop left out.
    #expect(!ToneFormatter.leftOutFullStop(said: "and I think", typed: "And I think", tone: .casual))
    #expect(!ToneFormatter.leftOutFullStop(said: "and then...", typed: "And then", tone: .casual))
    #expect(!ToneFormatter.leftOutFullStop(said: "Run git add .", typed: "Run git add", tone: .casual))
    #expect(!ToneFormatter.leftOutFullStop(said: ".", typed: "dot", tone: .casual))
    #expect(!ToneFormatter.leftOutFullStop(said: "Is that right?", typed: "Is that right", tone: .casual))
    #expect(!ToneFormatter.leftOutFullStop(said: "Make that change.", typed: "Make that change!", tone: .casual))
    #expect(!ToneFormatter.leftOutFullStop(said: "Make that change.", typed: "Make that change", tone: .formal))
    #expect(!ToneFormatter.leftOutFullStop(said: "", typed: "", tone: .casual))
}

@Test func listsAndLinesStartSentencesAndTheLastItemGetsNoFullStop() {
    let list = "The plan is:\n1. ship the fix\n2. update the docs\n- tell support"
    #expect(ToneFormatter.format(list, tone: .formal) == "The plan is:\n1. Ship the fix\n2. Update the docs\n- Tell support")
    #expect(ToneFormatter.format("Thanks for this.\n\nsee you tomorrow", tone: .formal) == "Thanks for this.\n\nSee you tomorrow.")
    #expect(ToneFormatter.format("Some things:\n- The login\n- The docs", tone: .veryCasual) == "some things:\n- the login\n- the docs")
    #expect(ToneFormatter.format("- ship the fix\n- tell support", tone: .formal) == "- Ship the fix\n- Tell support")
    #expect(ToneFormatter.format("Plan:\r\n- ship\r\n- test", tone: .formal) == "Plan:\r\n- Ship\r\n- Test")
    #expect(ToneFormatter.format("- the login\n- the docs", tone: .veryCasual, continuesSentence: true) == "- the login\n- the docs")
    // A single line that only looks like a list item is still a sentence.
    #expect(ToneFormatter.format("- not a list", tone: .formal) == "- not a list.")
}

@Test func namesAreProtectedHoweverTheirCaseIsWritten() {
    // A protected first word keeps its small letter. These pairs change length, script or shape when their case does.
    for (said, term) in [("straße", "STRASSE"), ("strasse", "STRAẞE"), ("ﬁnder", "FINDER"), ("kelvin", "\u{212A}elvin"), ("ſtern", "Stern"),
                         ("οδος", "ΟΔΟΣ"), ("i\u{307}zmir", "İzmir"), ("ᾳδης", "ΑΙΔΗΣ"), ("привет", "ПРИВЕТ"), ("cafe\u{301}", "CAFE"),
                         ("c++", "C++"), ("a.b", "A.B"), ("open source", "Open Source"), ("x", "👍")] {
        let kept = ToneFormatter.format("\(said) 👍 works", tone: .casual, protectedTerms: ["", " ", term]) == "\(said) 👍 works"
        #expect(kept == (term != "👍"), "\(term)")
    }
    // The pattern tells an accent written as one character from one written as two, and dotless ı from i.
    #expect(ToneFormatter.format("cafe\u{301} works", tone: .casual, protectedTerms: ["caf\u{e9}"]) == "Cafe\u{301} works")
    #expect(ToneFormatter.format("ısı works", tone: .casual, protectedTerms: ["isi"]) == "Isı works")
    #expect(ToneFormatter.format("mayas works", tone: .casual, protectedTerms: ["Maya"]) == "Mayas works")
}

/// `ToneFormatter` skips a term whose folded bytes aren't in the folded text, so no letter may match another whose
/// folded bytes differ, and the formatter's own case changes may not alter them. This compares every letter Swift
/// gives a case, one at a time with spaces between them; `namesAreProtectedHoweverTheirCaseIsWritten` has whole words.
@Test func singleLettersFoldAsCaseInsensitivePatternsMatchThem() throws {
    let cased = (UInt32(1)...0x10FFFF).compactMap(Unicode.Scalar.init).filter {
        $0.properties.changesWhenCaseFolded || $0.properties.changesWhenCaseMapped
    }.map { String($0) }
    let text = cased.joined(separator: " ")
    for letter in cased {
        let folded = ToneFormatter.caseFolded(letter)
        #expect(ToneFormatter.caseFolded(letter.lowercased()) == folded && ToneFormatter.caseFolded(letter.uppercased()) == folded)
        let regex = try NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: letter), options: .caseInsensitive)
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            #expect(ToneFormatter.caseFolded((text as NSString).substring(with: match.range)) == folded, "\(letter)")
        }
    }
}

@Test func emailsAreFoundWhereverTheyStart() {
    // Protected at the end, so Formal adds no full stop. The second one starts where the match before it ended.
    for text in ["Write to maya@example.com", "Write to a@b.com+maya@example.com", "Write to `x`maya@example.com", "Write to a@b,maya@example.com"] {
        #expect(ToneFormatter.format(text, tone: .formal) == text)
    }
    #expect(ToneFormatter.format("maya@example.com is hers", tone: .casual) == "maya@example.com is hers")
    #expect(ToneFormatter.format("Meet maya@example", tone: .formal) == "Meet maya@example.")
    // Trying an email at every letter would take minutes here.
    let unbroken = String(repeating: "ประชุมวันนี้", count: 2_000)
    #expect(ToneFormatter.format(unbroken + " maya@example.com", tone: .formal) == unbroken + " maya@example.com")
}
