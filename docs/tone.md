# Tone

`DictationTone` has `formal`, `casual`, and `veryCasual`, a title, a preview, and a `promptInstruction` for optional rewriting. `ToneFormatter.format(_:tone:protectedTerms:)` is deterministic and operates without a provider. The native Tone window persists the global raw enum value in UserDefaults under `dictationTone`.

Formal capitalizes sentence starts and adds a missing period at the end of a sentence. Casual uses sentence capitalization, commas instead of semicolons, and omits a final period. Very casual also lowercases ordinary sentence starts. Question marks, exclamation marks, and ellipses retain their meaning. Supplied names/dictionary terms, URLs, email addresses, code, acronyms, and camelCase text remain protected.

URL schemes are matched without case sensitivity; dotted abbreviations such as U.S., e.g. and p.m. retain their final dot. Formal may add a sentence period after a protected name, acronym, camelCase word or dictionary term, while code, URL and email endings block an added period.

Opening quotes and brackets allow ordinary sentence-start casing. At the end of a sentence, Casual and Very casual may remove the period before a closing quote or bracket. Formal adds a missing period after the closing mark. Existing punctuation is never moved, so `"send it"` becomes `"Send it".` in Formal, while `"send it."` remains `"Send it."`. This deliberately chooses a period-outside style for newly added punctuation. A word after a mid-sentence abbreviation may still be capitalized (for example, U.S. economy); recognizing that context is outside this deterministic formatter's scope.

When a take continues unfinished text on the same line, every tone lowercases an ordinary first word. If a lowercase word or sentence punctuation follows the cursor or selection on that line, Formal leaves off the final period. For example, dictating `Come.` between `Please` and ` with me` gives `Please come with me`. These rules work with Cleanup off.

Insertion adds a space after a letter, number or closing punctuation unless the take already starts with whitespace or closing punctuation. **Add a space after each take** controls the trailing space. Insertion skips it before whitespace or closing punctuation.

Casual and Very casual can leave off the period of a finished sentence. `ToneFormatter.formatted` reports a period it removed, and `ToneFormatter.leftOutFullStop` checks for one Cleanup already omitted. A period left off to fit the rest of the line never counts as a finished sentence.

If the field in the same app still ends with that finished take, ignoring trailing spaces, and there’s no selection or further text on the line, the next take starts a new sentence. Casual capitalizes its first word and Very casual applies its own sentence-start rule. With the cursor immediately after the previous take, insertion puts the period back and separates the sentences even when trailing spaces are off, giving `Make that change. Also check the logs`. After a space, only the capital changes. A take that starts with a joining word (and, but, or, because, which) continues the sentence without restoring the period. History, Paste Last Dictation and the edit watch exclude the restored period and any added leading space.

Unknown capitalized sentence starts remain intact because they may be names. This conservative behavior intentionally avoids guessing that a name should be lowercased. Tone selection is global; per-app categories remain outside this ticket.

The formatter, dictation context and insertion tests cover previews, punctuation, protected text, spacing around selections and the edit watch.
