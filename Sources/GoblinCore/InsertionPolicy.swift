import Foundation

public enum InsertionPolicy {
    /// AX uses UTF-16. Even a zero-length range can fall inside a surrogate pair or composed character.
    public static func textRange(_ range: NSRange, in value: String) -> Range<String.Index>? {
        guard range.location >= 0, range.length >= 0, range.location <= value.utf16.count,
              range.length <= value.utf16.count - range.location, let indices = Range(range, in: value),
              indices.lowerBound.samePosition(in: value) != nil, indices.upperBound.samePosition(in: value) != nil else { return nil }
        return indices
    }

    public static func selectedText(in value: String?, range: NSRange?) -> String? {
        guard let value, let range, range.length > 0, let indices = textRange(range, in: value) else { return nil }
        return String(value[indices])
    }

    /// Authorize an editable destination at the end of a command. A caret can receive the result
    /// anywhere. Selecting something else, even a second occurrence of the same words, never replaces it.
    public static func allowsCommand(in value: String, range: NSRange, sameField: Bool,
                                     originalValue: String?, originalRange: NSRange?, source: String) -> Bool {
        guard !source.isEmpty, let indices = textRange(range, in: value) else { return false }
        if indices.isEmpty { return true }
        return sameField && originalRange == range && originalValue?.utf16.elementsEqual(value.utf16) == true
            && value[indices].utf16.elementsEqual(source.utf16)
    }

    /// Re-select only a verified replacement whose caret is still at the end of the paste.
    public static func replacementRange(_ replacement: String, at location: Int, expected: String,
                                        observed: String?, caret: NSRange?) -> NSRange? {
        guard let observed, expected.utf16.elementsEqual(observed.utf16) else { return nil }
        let range = NSRange(location: location, length: replacement.utf16.count)
        guard selectedText(in: observed, range: range)?.utf16.elementsEqual(replacement.utf16) == true,
              caret == NSRange(location: NSMaxRange(range), length: 0) else { return nil }
        return range
    }

    private static let closingPunctuation = ".,;:!?…)]}”’»"

    /// Straight quotes can open or close speech. A single quote joining word characters is an apostrophe.
    public static func text(_ transcript: String, trailingSpace: Bool, context: DictationContext?) -> String {
        let after = context?.textAfter ?? ""
        if let quote = after.first, quote == "\"" || quote == "'",
           let next = after.dropFirst().first, !next.isWhitespace, !closingPunctuation.contains(next) {
            let left = context?.selectedText.last ?? context?.textBefore.last
            if quote != "'" || !(left?.isLetter == true || left?.isNumber == true) || !next.isLetter {
                return text(transcript, trailingSpace: trailingSpace)
            }
        }
        return text(transcript, trailingSpace: trailingSpace, before: after.first)
    }

    public static func prefix(in context: DictationContext?, before transcript: String, restoringFullStop: Bool = false) -> String {
        if !restoringFullStop, let context, context.textBefore.last == "’",
           let beforeQuote = context.textBefore.dropLast().last, beforeQuote.isLetter || beforeQuote.isNumber,
           (context.selectedText.first ?? context.textAfter.first)?.isLetter == true,
           transcript.first?.isLetter == true { return "" }
        return prefix(after: context?.textBefore.last, before: transcript, restoringFullStop: restoringFullStop)
    }

    /// A restored full stop belongs to the previous take. Like a full stop already in the field, it takes a space
    /// before the next word even when adding a space at the *end* of a take is off.
    public static func prefix(after previous: Character?, before transcript: String, restoringFullStop: Bool = false) -> String {
        let prefix = restoringFullStop ? "." : ""
        guard let last = prefix.last ?? previous, last.isLetter || last.isNumber || closingPunctuation.contains(last),
              let first = transcript.first, !first.isWhitespace, !closingPunctuation.contains(first) else { return prefix }
        return prefix + " "
    }

    public static func text(_ transcript: String, trailingSpace: Bool, before next: Character? = nil) -> String {
        guard trailingSpace, let last = transcript.last, !last.isWhitespace else { return transcript }
        if let next, next.isWhitespace || closingPunctuation.contains(next) || next == "\"" || next == "'" { return transcript }
        return transcript + " "
    }

    /// `expected` split around the take typed at `location` (UTF-16). A leading space or restored full stop
    /// `lead` units long counts with the text before, so a later edit is measured against what was dictated.
    public static func span(of inserted: String, at location: Int, lead: Int = 0,
                            in expected: String) -> (prefix: String, dictated: String, suffix: String)? {
        let value = expected as NSString, text = inserted as NSString
        let start = location + lead, end = location + text.length
        guard location >= 0, lead >= 0, start <= end, end <= value.length else { return nil }
        return (value.substring(to: start), text.substring(from: lead), value.substring(from: end))
    }

    public static func expectedValue(before: String, selectedRange: NSRange, inserted: String,
                                     replacesEmptyLineBreak: Bool = false) -> String? {
        // Some contenteditable editors expose an empty paragraph's placeholder as a newline.
        if replacesEmptyLineBreak, before == "\n", selectedRange == NSRange(location: 0, length: 0) {
            return inserted
        }
        let text = before as NSString
        guard selectedRange.location != NSNotFound, selectedRange.location >= 0, selectedRange.length >= 0,
              selectedRange.location <= text.length, selectedRange.length <= text.length - selectedRange.location else { return nil }
        return text.replacingCharacters(in: selectedRange, with: inserted)
    }

    public static func mayRestoreClipboard(providerRead: Bool, targetPID: Int32, focusedPID: Int32,
                                           before: String?, expected: String?, observed: String?, inserted: String,
                                           ownedChangeCount: Int, currentChangeCount: Int, replacingSelection: Bool = false) -> Bool {
        guard providerRead, targetPID == focusedPID, ownedChangeCount == currentChangeCount,
              let before, let expected, let observed else { return false }
        if replacingSelection {
            return !before.utf16.elementsEqual(expected.utf16) && observed.utf16.elementsEqual(expected.utf16)
        }
        guard before != expected else { return false }
        return observed == expected || landedPaste(before: before, observed: observed, inserted: inserted) != nil
    }

    /// The text a paste left in `observed` and where: `inserted` itself, or `inserted` without the spaces that ended its
    /// lines, which Slack's message box drops from pasted text. Nil unless `observed` is `before` with one of them
    /// pasted in.
    public static func landedPaste(before: String, observed: String, inserted: String) -> (text: String, range: NSRange)? {
        if let range = pastedRange(before: before, observed: observed, inserted: inserted) { return (inserted, range) }
        let stripped = strippingTrailingSpaces(inserted)
        guard stripped != inserted, let range = pastedRange(before: before, observed: observed, inserted: stripped) else { return nil }
        return (stripped, range)
    }

    /// Where `inserted`, or `inserted` without the spaces ending its lines, sits in a field the app moved the paste to.
    /// The field's previous text is unknown, so it must hold the only copy.
    /// A copy inside a longer word ("yes" in "yesterday") isn't the paste.
    public static func forwardedPaste(of inserted: String, in observed: String) -> (text: String, range: NSRange)? {
        if let range = forwardedRange(of: inserted, in: observed), standsAlone(range, in: observed) { return (inserted, range) }
        let stripped = strippingTrailingSpaces(inserted)
        guard stripped != inserted, let range = forwardedRange(of: stripped, in: observed), standsAlone(range, in: observed) else { return nil }
        return (stripped, range)
    }

    /// Whether `range` of `text` (UTF-16) doesn't run on into a letter or digit on either side where it starts or ends
    /// with one.
    static func standsAlone(_ range: NSRange, in text: String) -> Bool {
        let value = text as NSString
        func isWord(_ index: Int) -> Bool {
            guard index >= 0, index < value.length else { return false }
            let character = value.substring(with: value.rangeOfComposedCharacterSequence(at: index))
            return character.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
        }
        guard range.length > 0 else { return false }
        let first = range.location, last = range.location + range.length - 1
        if isWord(first), isWord(first - 1) { return false }
        if isWord(last), isWord(last + 1) { return false }
        return true
    }

    public enum FocusChange: Equatable {
        /// The paste is in the field the app now focuses: verified.
        case forwarded
        /// The app took the paste, then its field changed or focus moved within it, as when a message is sent at once:
        /// it likely landed but can't be confirmed.
        case unconfirmed
        /// Another app is in front, the field went secure, or the app never took the paste.
        case targetChanged
    }

    /// What a focus or field change after Command-V means. `secure`: the field now focused, or the original, is secure.
    /// `forwardedMatch`: the field now focused holds the paste (`forwardedPaste`).
    public static func focusChange(providerRead: Bool, sameAppFrontmost: Bool, secure: Bool, forwardedMatch: Bool) -> FocusChange {
        guard providerRead, sameAppFrontmost, !secure else { return .targetChanged }
        return forwardedMatch ? .forwarded : .unconfirmed
    }

    /// `text` with the spaces ending each line removed, as Slack's message box does to pasted text: only U+0020, and a
    /// carriage return before a line break stays.
    public static func strippingTrailingSpaces(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        return lines.enumerated().map { index, line in
            let returns = index < lines.count - 1 && line.hasSuffix("\r")
            var kept = Substring(line)
            if returns { kept.removeLast() }
            while kept.last == " " { kept.removeLast() }
            return returns ? kept + "\r" : String(kept)
        }.joined(separator: "\n")
    }

    /// Where `inserted` sits in `observed` (UTF-16) when `observed` is `before` with one stretch replaced by it. Web
    /// editors with inline chips, such as T3 Code's quotes, report the caret in a different text space from their
    /// value, so the value predicted from the caret never arrives even though the paste landed.
    public static func pastedRange(before: String, observed: String, inserted: String) -> NSRange? {
        let old = before as NSString, new = observed as NSString, length = (inserted as NSString).length
        let removed = old.length - new.length + length
        guard length > 0, before != observed, removed >= 0, removed <= old.length else { return nil }
        let shortest = min(old.length, new.length)
        var prefix = 0
        while prefix < shortest, old.character(at: prefix) == new.character(at: prefix) { prefix += 1 }
        var suffix = 0
        while suffix < shortest, old.character(at: old.length - 1 - suffix) == new.character(at: new.length - 1 - suffix) { suffix += 1 }
        // The stretch starts where both values still agree and ends where they agree again.
        let first = max(0, old.length - removed - suffix), last = min(prefix, old.length - removed)
        guard first <= last else { return nil }
        for start in first...last where new.substring(with: NSRange(location: start, length: length)) == inserted {
            return NSRange(location: start, length: length)
        }
        return nil
    }

    /// Where `inserted` sits in a field an app moved the paste to, as T3 Code does with a paste made while its page has
    /// focus. Its previous text is unknown, so the paste must be the only copy of `inserted` there.
    public static func forwardedRange(of inserted: String, in observed: String) -> NSRange? {
        let value = observed as NSString
        let found = value.range(of: inserted, options: .literal)
        guard !inserted.isEmpty, found.location != NSNotFound else { return nil }
        let rest = NSRange(location: found.location + 1, length: value.length - found.location - 1)
        return value.range(of: inserted, options: .literal, range: rest).location == NSNotFound ? found : nil
    }

    /// Whether the app bundle at `url` is built on Electron. Some apps rename Electron's framework (the ChatGPT app,
    /// which includes Codex, ships it as "Codex Framework"), so its archive and its Info.plist marker count too.
    public static func isElectronApp(at url: URL) -> Bool {
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        let files = FileManager.default
        if files.fileExists(atPath: contents.appendingPathComponent("Frameworks/Electron Framework.framework").path)
            || files.fileExists(atPath: contents.appendingPathComponent("Resources/app.asar").path) { return true }
        guard let data = try? Data(contentsOf: contents.appendingPathComponent("Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return false }
        return info["ElectronAsarIntegrity"] != nil
    }
}

/// A hold consumes its release. Repeated presses, stale timers and releases from another app
/// must never turn a request to browse History into a paste.
public struct PasteShortcut {
    public enum Action { case pasteLast, browse }
    public static let holdDuration: TimeInterval = 0.3
    private var press: (time: TimeInterval, pid: Int32)?
    private var held = false

    public init() {}

    public mutating func press(at time: TimeInterval, pid: Int32) -> Bool {
        guard press == nil else { return false }
        press = (time, pid)
        return true
    }

    public mutating func hold(pid: Int32) -> Action? {
        guard let press, !held else { return nil }
        held = true
        return pid == press.pid ? .browse : nil
    }

    public mutating func release(at time: TimeInterval, pid: Int32) -> Action? {
        defer { self = Self() }
        guard let press, !held, pid == press.pid, time >= press.time else { return nil }
        // A busy run loop can deliver the release before the hold timer.
        return time >= press.time + Self.holdDuration ? .browse : .pasteLast
    }
}
