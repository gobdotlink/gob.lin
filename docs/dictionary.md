# Dictionary

`DictionaryRepository.applicationDefault` persists only user-authored entries in Application Support/gob.lin/dictionary.json. Load failures never overwrite the existing file. Changes are validated, then saved atomically. Plain-text import accepts one preferred spelling per line and ignores duplicate spellings.

`DictionaryCorrector.correct(_:entries:allowFuzzy:)` returns text and an audit list of corrections. Only explicitly authored aliases cause exact replacements. They match whole Unicode words and whitespace-separated phrases, never across punctuation. Existing preferred spellings are no-change lockouts before fuzzy matching; they do not implicitly capitalize ordinary prose such as “go”, “swift”, or “linear”. Overlapping aliases choose the longest phrase.

An entry can also list `context`, the words it is said with ("Only near" in settings). Its aliases then replace only within `DictionaryCorrector.contextWindow` (3) words of one of them, in the same sentence, so an ordinary word can be an alias: with `Sol` sounding like `soul` near `GPT` and `6.1`, "GPT-6.1 soul sub agent" becomes "GPT-6.1 Sol sub agent" and "soul music" stays. Every word of a context entry must be nearby, in any order, and spoken numbers count as digits, so `6.1` matches "six point one". A sentence ends at a line break, or at `.`, `?`, `!` or `;` before a space. Files with context are saved as version 4, because earlier versions would ignore it and apply those aliases everywhere; they report a version 4 dictionary as unavailable and leave the file intact.

An all-caps input must contain at least one uppercase letter; caseless scripts keep the preferred spelling rather than shouting a Latin replacement. Explicit uppercase input stays uppercase. Mixed-case brand spellings such as `iPhone` stay intact. An alias at sentence start capitalizes the replacement's first letter only when the entire preferred spelling is lowercase (`npm` → `Npm`). Fuzzy edits otherwise preserve the input capitalization.

Code in inline backticks or fenced blocks, including whitespace and newlines, is protected before any matching. Conservative whitespace chunks containing URL/email/path/snake_case syntax, dotted/hyphenated/colon-separated identifiers, or camelCase are also protected. Leading/trailing sentence punctuation stays a normal word boundary. This deliberately favors leaving ambiguous code-like text unchanged and can skip correction inside hyphenated prose; it is not a full source-code parser.

Fuzzy correction defaults **off**. Its opt-in implementation permits a unique one-edit match only when the original input token and original preferred term each have five or more characters; case folding is used only for comparison, so a four-character `Groß` cannot qualify by expanding to `gross`. It protects a broad common-English vocabulary and preserves capitalization. A finite deny list cannot guarantee safety for every English word, so the production pipeline must retain the default until the real replay proves zero ordinary-word regressions. There is no Soundex and no automatic learning: gob.lin [suggests terms](#suggestions), but every one needs a click.

All integrated Whisper models accept preferred spellings as native recognition hints. Other models, Parakeet included, do not use the dictionary during recognition ([why](#no-parakeet-correction)); aliases and Cleanup spell terms for every model. Dictionary settings show the selected model's support separately from Cleanup use, and Model Details shows which mechanism each model uses.

Each dictation uses at most 32 active terms (`DictionaryScope.activeLimit`) for Whisper's prompt and Cleanup's prompt, most specific first: terms for the project and app, then the project, then the app, then everywhere, newest first within each. In the [evaluation](evaluation/dictionary-biasing.md), longer lists cost names; 32 is a starting point between the measured 16 and 120. Aliases still use every active term. The pinned Whisper decoder accepts 111 prompt tokens. The shared planner uses that model's local tokenizer, includes comma separators, and fits whole preferred spellings in that order. It stops at the first term that would overflow; neither a partial term nor later terms jump the cutoff. Settings show the included count, token usage, cutoff and excluded entries. Without a prepared tokenizer, settings ask to prepare the model instead of estimating a word limit. Recognition remains probabilistic: hints can help names and can also change ordinary words.

Each dictation snapshots its vocabulary with its model/language options before capture. Live windows, original-file recovery and history retranscription use those options without sharing mutable vocabulary between requests. Word alignment accounts for the prompt prefix, preserving timestamps for live merging. Empty dictionaries retain the unprompted decoding path.

## No Parakeet correction

Earlier versions corrected Parakeet v3, Ultra, Redux and Phonon-2 transcripts after recognition: a separately downloaded CTC 110M model rescored the audio for dictionary terms, behind a spelling guard and text join. It was removed in favour of aliases and Cleanup:

- **It replaced correct words.** On synthetic clips it recovered more names than Cleanup alone ([evaluation](evaluation/dictionary-biasing.md#other-parakeet-models)). Replaying 120 real dictations with one global term, it changed text 7 times, every time wrongly: each time the term replaced correctly heard words, such as a product name. Cleanup can't restore context that a replacement removed.
- **It cost latency.** Its extra pass added about 110–160 ms, and it had to see a whole utterance at once, so after a pause or past 15 seconds of speech the recording was recognized again at key-up instead of using the live transcript.

For a word recognition keeps getting wrong, add what you hear as a "sounds like" alias. Cleanup receives the preferred spelling either way.

![Parakeet in Dictionary settings: aliases and Cleanup only](screenshots/dictionary-parakeet-light.png)

Exact aliases continue to work for every model and every active entry. When Cleanup is enabled at a non-None level, its prompt receives the active preferred spellings, including those excluded from native recognition. Adding dictionary terms never enables Cleanup.

## iCloud sync

"Sync Dictionary" in Settings → Privacy & Data is off by default, and shows only in builds signed for iCloud. When on, the dictionary is kept in the person's iCloud key-value store, where their other devices read and write it. This switch syncs nothing else; History has its own, "Sync History".

iCloud keeps whichever copy was written last, so the copy itself has to merge. `SyncedDictionary` holds every entry with the time it last changed, plus a marker for each deleted entry. `SyncedDictionary.reconcile` notes what changed on this device since its last sync, merges the iCloud copy entry by entry with the newer side winning, and says whether iCloud is missing anything. A deletion is a change like any other, so a deleted word isn't brought back by a device that still has it.

- **Same word on two devices:** a spelling or alias belongs to one entry, so when two devices each added it before syncing, the newer entry shows and the other is hidden. Hidden entries stay in the synced copy, so which one shows never depends on the order the copies met in, and no word is lost when a third device's entry displaces the one that was showing. Deleting a word, or editing it off an entry, also deletes the copies hidden behind it, so they don't show in its place.
- **Clocks:** the newer side is decided by each device's clock. An edit is always stamped later than the version it replaces, so it wins even when the other device's clock runs ahead.
- **Order:** each device keeps its own order, with words from other devices added as its newest.
- **Files:** `dictionary.json` keeps its format. The times and deletion markers live beside it in `dictionary-sync.json`, which is saved after the entries.
- **Limits:** iCloud allows 1 MB, which is several thousand entries. Deletion markers and hidden entries are kept forever.
- **Crashes:** if gob.lin stops between saving the entries and saving their times, entries that came from another device are stamped as changed here on the next sync. A change another device made to the same entry in that moment is overridden.

## Browsing

The Dictionary page lists places on the left and the selected place's words on the right. Places are Everywhere, then each app with its icon, which opens to its projects (Slack's are workspaces). A project's words are shared between apps unless a word lists apps of its own, so a project appears under every app History has seen it in, marked "also in …", and editing a word there changes it in each. Projects with words that no app has been seen using are under Other Projects. The last dictation's app and project are always listed, so a word can be added before there is one. Search covers every word and alias and says where each one lives.

The count above the words is how many of the `DictionaryScope.activeLimit` terms a dictation there uses; clicking it lists them in priority order, along with the words past the limit.

## App scopes

An entry can be limited to apps by bundle identifier (`apps`; empty means every app). Each dictation uses the entries for the app that was frontmost when it started, plus every unscoped entry. The same set drives native recognition, exact aliases and Cleanup's preferred spellings. Dictating while gob.lin itself is frontmost uses unscoped entries only. History records that app with each entry, separately from the app the text was delivered to, and rewrite and retranscription reuse it; entries saved before this fall back to their target app. A spelling or alias still belongs to one entry, which can list several apps.

Files without `apps` load as unscoped. A dictionary with no scoped entries is still saved as version 1 without the key, so earlier versions read it unchanged. Once any entry is scoped the file is saved as version 2: earlier versions report the dictionary as unavailable and leave the file intact rather than drop the scopes.

Settings choose apps from the open apps or any application bundle. The native capacity preview covers unscoped terms; app terms join them in their apps and share the limit. CLI `transcribe` and `replay` accept `--app <bundle-id>` to select the same set.

Why scope: in the [dictionary evaluation](evaluation/dictionary-biasing.md), Cleanup given the 16 relevant terms recovered 86/96 names on unseen clips against 74/96 with all 120 terms, and the since-removed Parakeet correction lost names with the longer list too. Neither list changed ordinary sentences, so a wrong or missing scope costs recall rather than introducing errors.

![Scoped terms in Dictionary settings](screenshots/dictionary-scoped-light.png)

## Project scopes

Dictionaries layer: unscoped terms apply everywhere, app terms apply in their apps with no further setup, and an entry can also list `projects`. A project-scoped entry applies only when its app matches (or it has no apps) and the detected project matches one of its names. Names compare by their last path component, ignoring case and diacritics, so `gob.lin`, `akalikin/gob.lin` and a checkout path are the same project.

Detection runs when some entry lists projects or [suggestions](#suggestions) are on, and in the background from the start of dictation, so it never delays recording. Within a 1.5 s budget and node limits it reads, in order:

- the focused window's document (editors and some terminals): the name of the enclosing git repository;
- T3 Code: the thread in the page address, looked up read-only in `~/.t3/userdata/statev2.sqlite`; threads from remote environments fall back to the "New thread in <project>" button;
- Paseo: the workspace in the page address, looked up in `~/.paseo/projects`; workspaces on other hosts fall back to the one sidebar row styled differently from the rest. This fallback depends on Paseo's markup and gives no answer when the styling is ambiguous.
- Slack: the workspace, which counts as the project, from the window title, matched against Slack's list of signed-in workspaces in `~/Library/Application Support/Slack/storage/root-state.json`. The App Store build's list is in a container macOS asks permission to read, so it uses the title alone;
- Codex: the window title is the open thread's title, looked up read-only in `~/.codex/state_<n>.sqlite`. The project is the thread's git remote's repository, so every worktree of a repository matches, otherwise Codex's own project name for the folder, otherwise the enclosing git repository. Threads with the same title in different projects give no answer;
- Claude: the `local_<id>` Code session in the page address, read from `~/Library/Application Support/Claude/claude-code-sessions`: the enclosing git repository of the folder it started in, otherwise that folder, unless it is the home folder. Chats, including those in claude.ai Projects, have no local record and give no project.

T3 Code, Paseo and Claude are Electron apps, so gob.lin sets `AXManualAccessibility` on them to read their page; Slack and Codex need only the window title. Results are cached by document or page address, except Paseo's sidebar fallback. Aliases and Cleanup wait at most 0.3 s after speech ends for a result (20 ms when no term lists a project; suggestions then wait for it in the background); without one, project terms are left out, so a missed detection costs recall rather than introducing wrong terms. Native recognition (Whisper's prompt) uses app-scoped terms only, because the project is not known when decoding starts.

History records the detected project with the app, and reprocessing reuses both. Settings add a Projects list to each term with suggestions from the last dictation, existing scopes, local T3 Code, Paseo and Codex projects and Slack workspaces, and report what the last dictation detected. CLI `transcribe` and `replay` accept `--project <name>` alongside `--app`. Files with project scopes are saved as version 3, because the app-scoped release reads version 2 but would ignore `projects` and widen those terms to every project; it reports a version 3 dictionary as unavailable and leaves the file intact.

Measured on one Mac with WindowProbe running the shipped detector: Zed file → repository in 7 ms, T3 Code thread → database in 7 ms (1 ms cached), remote Paseo workspace → sidebar in about 95 ms. Ghostty exposes no document, so terminals without one give no project.

![Project-scoped term in Dictionary settings](screenshots/dictionary-projects-light.png)

![Project scope editor](screenshots/dictionary-entry-projects.png)

## Suggestions

The goblin offers terms for the places you dictate into; nothing is added until you click Add (or Add All). `TermSuggestions` in GoblinCore finds them and the Dictionary page shows them on a card above the terms, with a "3 new words for gob.lin" line in the popover header. The "Suggest words" switch on the Dictionary page turns them off; it is on by default.

Sources:

- **The detected project's folder**, read at most every 10 minutes per folder, at the top level only: the project's name, the package name from `Package.swift`, `package.json`, `Cargo.toml`, `pyproject.toml` or `go.mod`, top-level folder names (not dotfiles, build output or common names such as `src`), and the words of author names in the last 300 commits. git runs only from Homebrew or the active developer directory, never through the `/usr/bin/git` shim that asks to install developer tools.
- **Your fixes.** When "Watch edits after paste" sees you replace 1–3 dictated words with 1–3 others ("go blin" → "gob.lin"), the new words become a term with the old ones as a "sounds like" alias. A fix that only re-spaces or recases ("post hog" → "PostHog") needs no alias. Fixes are read from History's 500 latest edited dictations at launch, plus each new one, so they add up across launches, and a deleted dictation's fix is forgotten from the next launch. Every fix to the same spelling makes one suggestion: the spelling written most often, the words heard as aliases, and as context the words (at most 4) seen within three words of two or more of the fixes. Context words are numbers and versions such as `6.1`, or words of three or more letters other than function words, fillers and spoken numbers. A single ordinary word becomes an alias only with context, since without it the alias would replace that word everywhere, and context is offered only to make such an alias safe. It never joins an existing entry whose aliases apply everywhere, since it would limit those too.

A suggestion must look like a term: at least three letters and a word the macOS spell checker doesn't know, mixed case inside a word, a digit, or an inner dot. A fix also counts when it replaces a word the spell checker doesn't know with a single word ("anasia" → "panacea"), or replaces one real word with an uncommon one that sounds like it ("clawed" → "claude", judged by the same first letter and at most half the letters changed, and not another form of the word; a dropped final "e" makes another word, as in "sole" → "sol"). Terms already used in that place, and suggestions you dismiss with Not Now (remembered by spelling and place), aren't offered again. At most 8 show, fixes first.

Scoping starts narrow and widens on evidence. Repository terms, and fixes made while a project was detected, apply to that project only; fixes with no project apply to that app. Fixes of one spelling in two or more places suggest it everywhere. The same spelling in a second project (or app) is offered there too; once it is in two or more, or in a project and an app, the suggestion becomes "use it everywhere?". Apps and projects combine with AND, so an app is never merged into a project term, which would narrow it. A place that already has `DictionaryScope.activeLimit` active terms gets no new ones, only "everywhere" suggestions. Add Term starts in the place selected on the [Dictionary page](#browsing).

![Suggested terms on the Dictionary page](screenshots/dictionary-suggestions-light.png)

CLI `transcribe` and audio `replay` use the default dictionary, or the JSON file selected with `--dictionary`. Whisper models receive the same native prompt; `transcribe` reports included/excluded terms and token usage in `dictionaryUsage`. If that first try fails or gives no text, Whisper decodes once more without the prompt; `dictionaryUsage` still describes the first try. Recorded-transcript replay does not run recognition. `dictionary-eval` compares Whisper prompting and a CLI-only Moonshine key-term diagnostic (built with `--traits Moonshine`) against recognition without terms. See [Dictionary biasing evaluation](evaluation/dictionary-biasing.md).

Validation: `swift test` covers dictionary safety/storage and suggestion sources, filtering, widening, the budget and accepting. `scripts/check-models.sh` checks capacity boundaries, priority ordering, the active limit, backend gating (only Whisper sessions receive terms), immutable session options, alignment offsets and the system spell checker. Its `--dictionary-real <model-directory> <audio-file> [--model <id>] [--long-file <audio-file>]` mode checks installed Whisper file/PCM inference, word timing, tokenizer preview agreement, automatic language detection, silence and request isolation using supplied recordings. `--capture-dictionary <output-directory> <turbo-model-directory>` renders the production settings views offscreen, including app- and project-scoped terms and the suggestion card, and checks that dismissing, accepting and switching suggestions off work. `scripts/check-dictionary-suggestions.sh` runs suggestions live in a probe signed like the app, with an isolated dictionary, history and preferences: it speaks two sentences through the speakers into TextEdit with the real hotkey, detects the fixture repository from the open file, checks its suggestions, respells the transcribed name in TextEdit, waits for the edit watcher's correction suggestion, accepts it and checks the next dictation records the project. It needs the signing identity's microphone and Accessibility grants, a quiet room and gob.lin quit. These checks do not establish accuracy on a user's real dictations.
