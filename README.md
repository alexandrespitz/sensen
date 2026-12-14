# Sensen

**Talk to your Mac. It writes it down. Nothing leaves the machine.**

Sensen is free, open-source, local-only dictation and meeting transcription
for macOS.

- **Dictation:** hold a key, talk, let go. The text lands wherever your cursor
  is, in most Mac apps, in any of 25 European languages, detected
  automatically even mid-sentence.
- **Meetings:** record a call and Sensen transcribes both sides into plain
  files on your disk (`transcript.md` and `transcript.json`) that you, your
  scripts and your own AI tools can read.

Speech recognition runs on your Mac's Neural Engine with NVIDIA's Parakeet v3
model. There is no account, no subscription, no cloud and no telemetry.

**[Releases](https://github.com/alexandrespitz/sensen/releases)** · Apple Silicon · macOS 14+ (meetings: 14.2+) · MIT licensed

---

## Why this exists

One evening a commercial dictation app froze mid-thought and took a long,
careful dictation with it. The audio had only ever existed in that app's
memory. This app was built the same night around one rule:

> **Your voice hits the disk while you speak.** A crash, a force-quit, a
> frozen app: the recording survives, and the next launch finds it,
> transcribes it and puts it in your history.

It's a personal tool that turned out good enough to share. It's MIT-licensed
because software that listens to you is exactly the kind you should be able
to read first.

## What makes it different

- **Crash-safe by construction.** Audio streams to disk as you speak, and
  every recording moves through a write-ahead lifecycle. Kill the app at any
  point and relaunch ends with exactly one history entry or one visible,
  recoverable recording: never a silent loss, never a duplicate. Meetings
  work the same way. `Scripts/test_recovery.sh` kills a recording mid-write
  and proves the words come back.
- **Local, verifiably.** Transcription, the optional tidy-up pass (Apple
  Intelligence, on-device) and the learning loop all run on your Mac. Run
  `lsof -i -p $(pgrep -x Sensen)` while dictating: no sockets.
- **Plain files, a stable contract.** Each meeting is a folder with the
  audio, `meta.json`, `transcript.json` and `transcript.md`, documented in
  [docs/meeting-format.md](docs/meeting-format.md). A read-only `sensen`
  command and MCP server ship inside the app, so Claude Code or any MCP client
  can list, read and search your meetings. Nothing is locked in an app.
- **It learns your words, locally.** Add names and jargon. Make the same fix
  to a transcript twice and Sensen turns it into a correction rule (visible,
  vetoable, on your disk).
- **One key, two gestures.** Tap to start and stop, hold for push-to-talk.
  Any modifier or F-key works. **Gaze Mode** (experimental) is hands-free:
  your pauses cut the sentences, and each one lands in the text box you were
  looking at.
- **Open source.** MIT, small files, one subsystem each. Read it, fork it.

## Install

The build is signed with the developer's own certificate, not notarized by
Apple (there is deliberately no Apple developer account behind this project).
That makes the first launch take one extra step:

1. Download **Sensen.dmg** from the
   [releases page](https://github.com/alexandrespitz/sensen/releases), drag
   Sensen to Applications and open it.
2. macOS refuses the first launch. Open **System Settings → Privacy &
   Security**, scroll down, click **Open Anyway** next to the message about
   Sensen, and open it again.
3. Onboarding asks for **Microphone** (to hear you) and **Accessibility** (to
   see your dictation key and paste for you). Then it downloads the speech
   model, about 480 MB once, checked against hashes pinned in this repo.

Check your download against the SHA-256 published with each release:

```bash
shasum -a 256 ~/Downloads/Sensen.dmg
```

Or build it yourself in about five minutes:

```bash
git clone https://github.com/alexandrespitz/sensen && cd sensen
brew install xcodegen
make cert     # one-time: your own local signing identity
make install  # builds, signs, copies to /Applications
```

## Meetings

Click **Start Meeting** in the Sensen window or the menu bar, or press ⇧⌘M in the window. Sensen records your microphone ("Me")
and the sound from your other apps ("Them") into one stereo file, and shows a
red dot with a timer while it does. Stop it and the meeting is transcribed in
the background; dictation always goes first.

The first time, macOS asks to let Sensen record system audio. If the other
side stays silent for the first minute, Sensen tells you where to allow it:
System Settings → Privacy & Security → Screen & System Audio Recording.

Connect a calendar in Settings and the menu shows your next meeting with a
**Join & Record** button that opens its Zoom, Meet, Teams or Webex link and
starts recording; the recording takes the event's title and attendees. When
a meeting with a call link is about to start, a notification offers the same
**Join & Record**, and when another app starts using the mic, Sensen offers
to record with a notification. It never starts on its own.

**Google Calendar.** Click **Sign In with Google…** and sign in in your
browser; repeat for each Google account (personal, work…). Each account lists
its calendars, sub-calendars included, with a checkbox each. What this sends,
and to whom:

- Sensen talks to Google directly from your Mac. There is no Sensen server.
- It asks for read-only access to your calendar list and events, plus your
  email address to label the account. It can't change or create events.
- It exchanges the sign-in for a token at `oauth2.googleapis.com`, then reads
  today's and the next two days' events from `www.googleapis.com` every five
  minutes. Nothing else is requested and nothing about you is sent beyond the
  token.
- **Audio, transcripts, voices and people never go to Google** (or anywhere).
  The code that handles them can't reach the network: a test fails the build
  if it ever references the Google code or `URLSession`.
- The token is kept in your login Keychain, readable only by Sensen. It is
  never written to a file or a log.
- To disconnect, click **Remove** next to the account: Sensen revokes its
  access at Google and deletes the token. You can also revoke it from
  [your Google account](https://myaccount.google.com/connections).

**Calendars on this Mac** (the accounts in System Settings → Internet
Accounts) can be added too, off by default. An event in both places shows
once.

**Who said what.** Sensen tells the voices on the other end apart, on this
Mac, and labels them Speaker 1, Speaker 2… The first time it hears a voice it
asks "Who is this?" in the meeting's view: play a 5-second clip, pick an
attendee or type a name. From then on it recognises that person in later
meetings. To do that, **Sensen keeps a voice signature for each person you
name, only on this Mac**: a list of numbers the speaker model derives from
their voice, which can't be played back but does identify them. It is never
uploaded. To forget someone, open the window's **People** section and click
**Forget**: that deletes their signatures everywhere (names already written in
transcripts stay).

Meetings live in `~/Library/Application Support/Sensen/meetings/`, one folder
each. **Audio is deleted 30 days after it was recorded** (meetings and
dictation), and never before its transcript exists. Tick **Keep audio** in a
meeting to keep it, or turn on **Keep my dictation audio**. Transcripts are
always kept.

**Recording calls may require everyone's consent where you live; California
and several other US states require it. Tell people.**

## Use with Claude Code and other AI tools

```bash
claude mcp add sensen -- /Applications/Sensen.app/Contents/Helpers/sensen mcp
```

That gives Claude Code three read-only tools: `list_meetings`,
`get_transcript` and `search_transcripts`. The same binary works from the
terminal:

```bash
/Applications/Sensen.app/Contents/Helpers/sensen meetings list
/Applications/Sensen.app/Contents/Helpers/sensen meetings search "budget"
```

It can't record, change or delete anything, and it opens no network
connection. But whatever it reads goes to the AI tool you connect, and from
there to that tool's model provider. The settings window shows the same line
with a Copy button.

## Trust, honestly stated

Software that hears your voice and sees your keystrokes is
surveillance-shaped. Here is exactly what Sensen does with its permissions,
all of it checkable in this repo.

- **The keyboard tap** sees system key events, which is how global hotkeys
  work on macOS. The [callback](Sources/Services/EventTapService.swift)
  matches your dictation key and passes everything else through. Nothing is
  logged, stored or sent.
- **Microphone:** captured only while you dictate or record a meeting, or
  continuously in Gaze Mode, which is opt-in and shows an eye in the menu bar.
- **System audio** (macOS 14.2+): captured only while you record a meeting,
  with the red dot showing. Sensen asks for it the first time you start one.
- **Network:** Sensen makes exactly three kinds of connection, and only these.
  1. The one-time model downloads from Hugging Face, made by the
     [FluidAudio](https://github.com/FluidInference/FluidAudio) dependency:
     the speech model, and the speaker models (21 MB) the first time a
     meeting is transcribed. Both are checked against hashes pinned in this
     repo before they are loaded.
  2. **Check for Updates…**, only when you pick it from the menu, never
     automatically or in the background. It makes one HTTPS GET to GitHub's
     releases API, compares the newest release with your version, and offers
     to open the release page in your browser. It never downloads or
     installs anything, and it sends no identifiers (no cookies, a generic
     `Sensen/<version>` user agent).
  3. **Google Calendar**, only for accounts you sign in: the sign-in, then
     read-only calendar requests every five minutes to Google's own servers,
     as described under Meetings. All of it is in
     [Sources/Calendar](Sources/Calendar), which a test keeps apart from the
     audio and meeting code.
- **Not sandboxed**, because a global event tap can't exist in the sandbox.
  The small, readable network surface above is the compensating control.
- **Your data** lives in `~/Library/Application Support/Sensen` with
  owner-only permissions, excluded from Time Machine. Audio is deleted 30
  days after recording unless you keep it; transcripts are kept. Voice
  signatures (`people.json`, and each meeting's `speakers.json`) exist only
  for people you name, and Forget deletes them. History is a local JSON file
  you can open, export or clear.
- **Calendar:** read only. Google through its read-only API, this Mac's
  calendars through macOS, each only after you connect it.
- **The clipboard caveat:** transcripts go on the normal macOS clipboard, so
  Universal Clipboard syncs them to your other Apple devices and clipboard
  managers can read them. That comes with pasting.
- Permission grants are pinned to the signing certificate, so updates don't
  reset them.

Security reports: see [SECURITY.md](SECURITY.md).

## Limits, so you're not surprised

- **Speakers are told apart on the other side only.** Your mic is "Me";
  two people sharing one laptop on the call are one voice. Similar voices
  can be confused, so Sensen asks rather than guesses when it isn't sure.
- **Use headphones for meetings.** On speakers, your mic hears the other side
  too, and their words show up twice.
- **Apple Silicon only**, because the model runs on the Neural Engine.
  macOS 14+ for dictation, 14.2+ for meetings.
- **European languages only**, no CJK or Arabic (the model's limit).
- Gaze Mode's sentence splitting is energy-based and can be confused by loud
  rooms.
- Not notarized, so the first launch needs Open Anyway.

## Fork it

MIT means you can build your own tool on top of this. Change the bundle
identifiers in `project.yml` and `BUNDLE_ID` in `Scripts/build.sh`, run
`make cert` to mint your own signing identity, then
`make build && make test && make selftest`.

Google sign-in needs your own OAuth client: in Google Cloud Console, enable
the Google Calendar API, configure the consent screen with the
`calendar.calendarlist.readonly` and `calendar.events.readonly` scopes, and
create an OAuth client ID of type **Desktop app**. Copy
`Config/Google.xcconfig.example` to `Config/Google.xcconfig` (git ignores it)
and put the ID and secret there. Without it, everything else works and
Settings says Google sign-in isn't configured.

```
Sources/Core        pure logic: hotkeys, WAV writer + recovery, job lifecycle,
                    meeting mixer and transcript format, learning, history
Sources/Services    one macOS subsystem each: event tap, recorder, system-audio
                    tap, transcription queues, delivery, gaze, permissions
Sources/App, UI     the coordinator, menu bar, pill, dashboard, onboarding
Sources/Reader      the read-only `sensen` reader and MCP server
Sources/Calendar    Google Calendar sign-in and reads: the only code that talks to Google
Sources/CLI         sensen-cli: headless testing and fault injection
Tests               unit tests, including the crash-boundary and privacy invariants
```

## Credits

Formerly **Blurt** (and before that, briefly, Parakeet).

Speech recognition is NVIDIA's
[parakeet-tdt-0.6b-v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3)
(CC-BY-4.0), running as CoreML via
[FluidAudio](https://github.com/FluidInference/FluidAudio) (Apache-2.0) with
conversions by [FluidInference](https://huggingface.co/FluidInference). See
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

Built by [Alexandre Spitz](https://github.com/alexandrespitz), with Claude.
MIT, see [LICENSE](LICENSE).
