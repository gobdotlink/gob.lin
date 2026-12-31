# gob.lin

A native macOS dictation app with a menu bar interface, configurable shortcuts, and local transcript history.

## Install

gob.lin needs a Mac with Apple silicon and macOS 26 or later.

1. Download `gob.lin.dmg` from the [latest release](https://github.com/gobdotlink/gob.lin/releases/latest) and open it.
2. Drag `gob.lin.app` onto the **Applications** shortcut beside it before opening it.
   A copy opened from the disk image cannot update itself.
3. Open gob.lin from Applications. macOS asks once whether to open an app
   downloaded from the internet; choose **Open**.
4. gob.lin lives in the menu bar, with no Dock icon. If the notch or other icons
   hide it, press Control-Option-B to bring it back, or open gob.lin again to
   bring up its main window. Its first run asks for microphone and Accessibility
   access. Hold the talk key and read the sample sentence to practice. Practice
   stays out of History and skips AI cleanup.

gob.lin checks for updates at launch and every hour, and installs one when you
choose **Install & relaunch**. Updates keep your settings, history and permissions.
If gob.lin says an update does not match its signing identity, your copy predates
notarized releases: install the latest release by hand once, as above, and grant
its permissions again.

## Project

The foundation includes the native menu bar app, Swift packages, command-line
companion, Xcode project, stable local signing, and a macOS build workflow.

## Build and run

Requires macOS 26+ and Xcode 26.3+ (Swift 6.2). FluidAudio 0.17.7 and WhisperKit 1.1.1 provide local speech recognition.
The signing scripts use the tools included with macOS; Homebrew is not required.
A release build also makes the programs that run Cohere Transcribe: it downloads a pinned compiler and engines once, and
needs Xcode's Metal toolchain (`xcodebuild -downloadComponent MetalToolchain`). A debug build does without.

```sh
scripts/build.sh
scripts/launch.sh
```

The first build creates a dedicated `gob.lin Local Development` signing
certificate in your login keychain. macOS may ask you to approve its trust and
codesign access. Keep that certificate and private key across builds: the bundle
identifier and certificate-based designated requirement stay stable, so macOS
can preserve microphone and Accessibility grants. The app runs without a Dock
icon; its menu contains Settings, History, Insights, Paste last transcript, and Quit.

`scripts/launch.sh` verifies the exact bundle and its certificate signature,
prints its absolute path and designated requirement, and refuses to launch
while another `GoblinApp` process is running. It does not select an app by name
or bundle identifier. Use `scripts/launch.sh --check` to inspect without launching.
Quit your current app before rebuilding/relaunching; do not grant permissions
to unsigned SwiftPM executables or ad-hoc validation bundles.

If a System Settings toggle is on but gob.lin reports a permission unavailable,
open **Settings → Privacy & Data → Open Setup…** to check which access is
missing. Return to gob.lin from System Settings to refresh the status and
retry an unavailable shortcut.
Access refreshes automatically. If a talk key startup error offers **Check Again**, choose it. Some permission changes
require quitting and reopening the same signed bundle. A shortcut-tap
failure alone is not evidence of a stale Accessibility grant. See
[permissions and recovery](docs/permissions.md) before changing any grants.
Build and launch scripts never reset or request privacy permissions.

For an existing local or Developer ID certificate:

```sh
GOBLIN_SIGNING_IDENTITY='Your certificate name' scripts/build.sh
```

Use an exact certificate name or its full SHA-1 fingerprint from
`security find-identity -v -p codesigning`. If multiple valid certificates share
the same name, the build lists their fingerprints and asks you to choose one.

Ad-hoc signing is deliberately rejected. Local certificates are for development;
releases are signed with Developer ID and notarized (see [releases](docs/releases.md)).
A local build and an installed release share privacy grants only when both are
signed with the same identity. The app is not sandboxed because dictation must
interact with other applications through Accessibility. Hardened runtime and the
microphone entitlement are enabled.

To inspect or work in Xcode, open `Goblin.xcodeproj`; run
`scripts/setup-signing.sh` first. The committed project builds without generators.
For a deterministic signed Xcode launch outside the debugger:

```sh
xcodebuild -project Goblin.xcodeproj -scheme Goblin -configuration Release \
  -derivedDataPath .build/xcode build
scripts/launch.sh .build/xcode/Build/Products/Release/gob.lin.app
```

Inspect either Xcode configuration with `scripts/launch.sh --check <bundle>`.
Do not use `CODE_SIGNING_ALLOWED=NO` or `CODE_SIGN_IDENTITY=-` for a permission
check. If its structure changes, `project.yml` is the XcodeGen source of truth.

Debug builds include Xcode's debugger entitlement; Release builds exclude it.
Xcode Debug uses a normal executable so the local certificate works with
hardened-runtime library validation; debug-dylib-dependent SwiftUI previews
are unavailable in that configuration.

```sh
swift build                       # unsigned binaries for development and CI
swift run goblin --help
scripts/smoke.sh                   # package, CLI, and bundle metadata checks
```

## Releases and updates

gob.lin checks GitHub Releases at launch and hourly, and offers **Install & relaunch**
in the menu and **Settings → Advanced → About**. Checking and installing need no GitHub account.
Updates must match the installed app's signing identity; recording and unsaved history
block installation.

When AI cleanup is enabled, gob.lin loads the selected provider’s key at launch,
including after an update relaunch. Provider keys and the update token are saved
unencrypted in gob.lin preferences on this Mac until builds are signed with an Apple
Development certificate; the local signing certificate would otherwise make Keychain
ask for your password after every rebuild or update.

After merging changes, publish from a clean, up-to-date `main` checkout:

```sh
scripts/release.sh 0.1.1
```

The command bumps app/CLI versions and the build number, checks the project, commits
the version and pushes a release tag. The Release workflow then signs, notarizes and
publishes the disk image and ZIP as a GitHub release with generated notes. To package a
build without publishing, use `scripts/package-app.sh`; only Developer ID builds get the
disk image. See
[release setup, signing and recovery](docs/releases.md).

## Source layout

- `Sources/GoblinCore`: portable Swift domain and pipeline code; no AppKit.
- `Sources/GoblinEngines`: shared `SpeechEngine` protocol and engine adapters.
- `Sources/GoblinMeetings`: meeting recording, call detection, transcripts and speaker separation, and imported recordings.
- `Sources/GoblinApp`: SwiftUI/AppKit menu bar app and windows.
- `Sources/GoblinCLI`: `goblin` command-line companion.
- `Resources`: app metadata and hardened-runtime entitlements.

The engine protocol accepts a local audio file and returns recognized text.
On a new install dictation starts with Cohere Transcribe 2.0 Nano, or with Parakeet TDT v3 when
one of the Mac's languages is one that only Parakeet knows; an update keeps the model you have. The [18-model catalog](docs/models.md)
offers five recommended choices plus intermediate and English-only Whisper sizes,
Parakeet models, SenseVoice and Nemotron.
The PCM boundary accepts bounded
16 kHz mono windows and returns token timings for live-session text handling.
See [runtime measurements and limits](docs/speech-runtime.md).

## History

History uses the system SQLite library in `~/Library/Application Support/gob.lin/`.
The database and its migration version persist across app updates. Each dictation
keeps raw and final text, tone, target app, timestamps, duration, word count,
model, and stage timings. Original, untrimmed captures are copied into `audio/`
under unique UUID filenames before their metadata is saved.

History opens directly in the shared gob.lin window, alongside Insights and settings.
Its filter menu selects all dictations, starred entries, warnings, or an app. Retention
controls live below the list. The History page supports transcript/app search, copying
either text, audio playback, stars, deletion, and optional count/age retention. Both limits start
unset, so history is kept by default; starred entries survive retention cleanup.
Re-transcription and rewrite actions create a new entry and keep the original.
Re-transcription stays visibly unavailable until a speech engine is configured.
Rewrite becomes available when the shell supplies its configured rewrite callback.

Failed saves retain the raw text and capture URL in memory and show copy/retry
actions. Copy or retry unsaved entries before quitting. The pipeline must keep
its original capture until `HistoryModel.record` returns success.

`scripts/smoke.sh` includes narrowly scoped history safety assertions for schema
migrations, retention, audio boundaries, and paged access to 1,000 synthetic
entries. It never uses your recordings or history folder.

## Insights

Open Insights from the popover’s weekly words summary or the shared window’s sidebar
for typing time saved, words, weighted dictation WPM, current/longest daily streaks,
activity charts, a word cloud, and words by app.
Calculations stay local and use all retained History entries, independent of search
or pagination. Deletion and retention reduce totals; starred entries still count.
A Today / This Week / All Time selector at the top sets the period for everything
except streaks. App counts and percentages use only words saved in the selected period.

Words use History’s saved final-text whitespace count. Reprocessing creates another
entry and counts again. WPM uses final words divided by recorded audio minutes
(including silence) only where words and a positive duration are available; missing
duration never becomes a guessed speed. Typing saved compares those same words at
40 words a minute, a typical typing speed, with the audio time. Days use the entry start in the Mac’s current
calendar/time zone; a current streak can end today or yesterday.

## Recordings

Click the goblin in the menu bar, then **Import Files…** or **Paste Link…**, or drop audio,
video or a link on the Library window. gob.lin transcribes it on your Mac, tells the voices
apart, and keeps the pictures from a video that show something new, with their text
searchable. **Write Summary** turns it into illustrated notes with your own Codex or
Claude Code; points play from their place in the original. It works with Meetings off.

They start with Nano where dictation has it and it knows your Mac's languages, and with Parakeet otherwise;
choose another in Settings → Advanced → Speech Models.
**Cohere Transcribe 2.0 Nano** is a 486 MB download, and **Cohere Transcribe 2.0** is 3.8 GB, slower and more
accurate. Both know 14 languages. Dictation on a new install starts with Nano and shares its
download; Parakeet is another 483 MB, fetched the first time a meeting, an offer to record one, or a recording needs it.
Where **Record meetings** says it downloads models, turning it on fetches Parakeet in the background, with 418 MB more that
tells voices apart and takes out echo. That picks up where it stopped, and waits while the Mac is on a metered network
such as a phone's; a call that needs a model fetches it on any.

Direct links to media files work as they are. YouTube and other video pages need
[yt-dlp](https://github.com/yt-dlp/yt-dlp), which gob.lin doesn't include:
`brew install yt-dlp ffmpeg deno`. See [privacy](PRIVACY.md#recordings).

## Meetings

Turn on **Record meetings** in Settings → Meeting Recording. Recording, automatic
notes and Remember voices all start off. You can opt into notes and voiceprints
separately during setup or later in Meeting Recording.
When a call app such as Zoom, Teams, Slack, FaceTime or a browser meeting picks up
the microphone, gob.lin asks before recording by default. You can set each app to
Ask, Always or Never. A recording includes your microphone and
the call app's audio, shows live captions in the Sidekick panel, and afterwards
separates the voices on your Mac, leaves out what you said while muted or dictated,
and lets you name each voice. Record Conversation in the menu bar records people in
the room from the microphone alone. Meetings appear in the Library, and saved ones stay
there with Record meetings off. Audio is deleted after a week by default; choose from a day to
forever in Settings → Meeting Recording → Storage, or turn on Keep audio forever on a
meeting's page to keep that one. Share on a meeting's page sends someone its notes,
transcript or both as a PDF, or a gob.lin meeting file (`.goblinmeeting`) that opens in their
gob.lin with the transcript and any notes, without audio or shared screens. Recording a call
needs System Audio Recording, and Notifications bring the offers to record; opening a shared
meeting needs neither. See [permissions](docs/permissions.md#meetings) and [privacy](PRIVACY.md#meetings).

## AI apps

Claude, Claude Code, Codex and ChatGPT for Mac can search and read your meetings and
recordings through gob.lin's MCP server. Connect them in Settings → Meeting Recording →
AI apps, with Record meetings on or off; if Claude is open when you connect it, quit and
reopen it so it loads the server. Codex, the Codex app and ChatGPT for Mac share
Codex's settings, so connecting one needs a `codex` executable, on your PATH or inside
ChatGPT or the Codex app. Any other app that takes local stdio MCP servers can start it
too: Copy Command there gives the shell command for your copy of gob.lin, and an app
that asks for the command and its arguments separately takes them like this:

```json
{ "command": "/Applications/gob.lin.app/Contents/MacOS/GoblinApp", "args": ["mcp"] }
```

What a connected app can use depends on these switches, checked on every request:

| On | Tools |
|---|---|
| Record meetings, or Sync Meetings with Let AI apps read meetings (off at first) | `list_meetings`, `search_meetings`, `get_transcript`, `get_notes` |
| Let AI apps read recordings (off at first) | `list_recordings`, `get_recording`, `get_recording_transcript`, `get_key_pictures` |
| Let AI apps add recordings as well (off at first) | `import_recording`, `get_import_status` |

`search_library` looks through whichever of meetings and recordings are on. Adding a
recording needs gob.lin open: a YouTube link starts right away, and a file or any other
link waits for your yes in Recordings. Ask in your own words, such as “What did people
say about onboarding, in my meetings and in the talks I saved?”; the app breaks that into
searches and can cite the title and time behind each point.

A program of your own can add single YouTube videos and X clips without that yes, by
signing each request. It's off until you set up both halves, and the last two switches
above still have to be on:

- Put 32 random bytes, as 64 lowercase hex digits, in `~/.config/goblin/automatic-import.key`,
  a regular file you own with mode `600`. Anything that can read it can add videos this way.
- Start the app's server, as above, with `GOBLIN_AUTOMATIC_IMPORTS=1` in its environment,
  which adds the `import_automatic_recording` tool. It takes a `job_id`, a `url` and a
  `signature`.

The `job_id` is a UUID with hyphens. The `url` is exactly
`https://www.youtube.com/watch?v=<id>`, or `https://x.com/<name>/status/<id>` with the name in
lowercase. For a post's first attachment, sign and send that bare address. For any other, add
`/video/<n>`, counting photos too. The `signature` is the HMAC-SHA256, under those 32 bytes,
of the three lines below in UTF-8, as standard Base64 with its padding. A single line feed (LF)
joins them, with none at the end. The last line is the same `url` you send.

```text
automatic-import-v1
<job_id in lowercase>
<url>
```

gob.lin checks the signature itself. It fetches the video at no more than 720 pixels on the
shorter side, or 480 when the site says it's over 30 minutes or doesn't say how long it is.
The finished file is checked too, with a second's allowance on the 30 minutes, since sites
round. Sending a job again can retry a download that failed. If a download fails or you stop
it, paste its link in Recordings to try once without the limit. For an X video, paste the clip's
exact address, as you signed it but with `/video/1` for a first attachment. Pasting the bare
post can add a separate recording. Try Again, Fetch Again and resuming after a restart use the
saved limit.

Remove the key to turn this off. That stops new signed requests, and any gob.lin hasn't
handed to Recordings yet, as turning off either of those switches does. A signed video already
in Recordings can still start, and you can stop it there.

`import_recording`, `import_automatic_recording` and `get_import_status` also return structured
JSON in MCP `structuredContent`, with core stage readiness (`download`, `transcript` and
`pictures`, independent of `summary`), canonical YouTube and X clip URLs, and safe retryable
vs. terminal failure codes.

Local programs can also read ready meetings and recordings incrementally as JSONL using
`/Applications/gob.lin.app/Contents/MacOS/GoblinApp export [--since EPOCH:SEQ] [--limit N]`
under the same switches (Record meetings, or Sync Meetings with Let AI apps read meetings,
for meetings; Let AI apps read recordings for recordings). Changes advance an atomic
`export.rev` marker in gob.lin's Application Support folder without exporting dictations, raw
audio or video, voiceprints, meeting screen images, or `ask.json`. Exported recordings include
local file paths for kept pictures inside gob.lin's Recordings folder; exported meetings use
opaque hashed IDs and retain deletion markers for up to 90 days without keeping deleted titles.

For development, `goblin mcp [--root <dir>] [--recordings-root <dir>]` serves a meetings
folder and a recordings folder from the CLI, whatever the switches say. With neither, it
serves your own meetings; recordings always need their folder named, and naming only that
leaves meetings out. It never adds recordings.

## CLI evaluation

```sh
swift run goblin prepare-model
swift run goblin transcribe recording.wav
swift run goblin replay ./recordings
swift run goblin replay history
swift run goblin replay ./recorded-transcripts --recorded > replay.jsonl
swift run goblin replay history --recorded --history-dir /path/to/data > history.jsonl
swift run goblin eval A.jsonl B.jsonl
swift run goblin eval A.jsonl B.jsonl --json > report.json
```

Audio transcription/replay uses the selected model through the shared `RecordedAudioPipeline`
and `SpeechEngine` boundary. Run `prepare-model` once to acquire and compile the
model; recognition commands load local models only and return `model_not_installed`
(exit 3) when missing. `goblin models` lists catalog IDs and capabilities;
`--model <id> --language auto|<code>` selects recognition options.
`--model-dir <path>` overrides the exact compiled model folder.
The optional postprocessor keeps raw text and a visible error when rewriting fails.

`goblin benchmark <file | directory> [--repeat N]` emits local batch timing JSONL,
including raw recognition, audio duration, load time and resident memory.
`--windows 1.5,3,6,12 --cadence-ms 400` adds accelerated bounded-window replay.
Those timings measure inference work; they do not measure native key-up, queued
capture, text commitment or insertion latency. Keep detailed corpus JSONL private;
accuracy metrics require trusted annotations, and machine agreement is not WER.

`--recorded` reads existing transcript JSONL files from a directory, or exports
saved History entries. It labels each row `source: "recorded_transcript"` and
preserves existing text and timings; it does not perform or time recognition.
Each JSONL row requires `id`, `rawText`, and `finalText`. Optional fields are
`referenceText`, `jargon` (preferred phrases), `ordinaryWords` (individual words),
`model`, `timings`, and `postprocessingError`. Stage timings use
`DictationTimings` milliseconds; absent timings remain unavailable.

Evaluation joins A and B by ID, reports missing IDs, and rejects duplicates or
conflicting ground truth. WER is weighted by reference word count and ignores
case/punctuation. Jargon hits count annotated reference occurrences. Ordinary
word regressions are replacements/deletions of annotated raw words that were
already correct in the reference. Without ground truth/annotations those
accuracy metrics are unavailable. Percentiles use nearest-rank p50/p90/p95/p99;
processing latency excludes capture duration and sums trim, ASR, rewrite, and
insertion. JSONL input is limited to 64 MiB per file; word diff matrices are
limited to 4,000,000 cells to bound memory and computation.

The small synthetic fixture set in `Tests/EvaluationSmoke/fixtures` demonstrates
that a jargon improvement can still be a regression: B corrects “Dev review”
but incorrectly changes “like” to “Lisa” and “at” to “auth”. CI exercises these
accuracy checks and the command protocol using only synthetic data and a
temporary History directory. Real-recording throughput/accuracy remains a
benchmark acceptance item, with no measurements claimed by these fixtures.

CLI exit codes: 0 success, 1 operation/data failure, 2 usage error, 3 missing
speech engine. Errors are JSON on stderr; transcript/report output is stdout.
The command-protocol smoke checks additionally require Python 3 and use only
its standard library.

## Planned architecture

Native Swift, macOS 26+, distributed as a direct download.

- **GoblinCore:** portable, pure Swift pipeline, settings, history, dictionary, and rewrite client; no AppKit.
- **GoblinEngines:** speech engines behind a shared protocol; Parakeet through FluidAudio is the initial candidate, subject to the engine spike.
- **GoblinApp:** SwiftUI and AppKit menu bar application.
- **goblin CLI:** the same transcription pipeline, with replay and evaluation on real recordings.

## v0.1 scope

- On-device dictation with hold-to-talk, tap-to-toggle, and reliable insertion into the focused app.
- A live transcription pill with the goblin mascot.
- A user dictionary with exact aliases, Whisper recognition hints and Cleanup spellings.
- Optional LLM rewriting, global tone controls, and recoverable history with raw text, final text, and audio.
- Settings for microphone, hotkeys, model status, dictionary, rewriting, tone, and history retention.

Learning from corrections, context integration, per-app styles, snippets, on-device rewriting, and additional model selection are tracked for later in Linear.

## Milestones

1. **M0 Foundations:** project skeleton, stable signing, and speech engine evaluation.
2. **M1 Dictation loop:** hotkey → capture → recognition → insertion.
3. **M2 Core features:** overlay, live text, dictionary, rewriting, tone, history, settings, and branding.
4. **M3 Dogfood-ready:** CLI evaluations, diagnostics, distribution, updates, and open-source readiness.

## License

Apache-2.0; see [LICENSE](LICENSE) and [NOTICE](NOTICE). No third-party engine source or model weights are bundled.

Workbench and VT323 are bundled under SIL OFL 1.1; their licence texts ship with the fonts in `Sources/GoblinApp/Assets/Workbench-OFL.txt` and `VT323-OFL.txt`.
