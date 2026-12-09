# Security

Sensen asks for the most sensitive permissions a Mac app can hold — the
microphone, Accessibility and, for meetings, system audio — so its security posture is stated here
plainly, and the code that backs every claim is short enough to read.

## Threat model, in one page

**What Sensen does with its permissions**

| Capability | What it is used for | Where to verify |
|---|---|---|
| Microphone | Captured only while you dictate; in Gaze Mode, continuously while the mode is on (menu bar shows an eye). Gaze Mode never survives a relaunch — continuous listening always requires turning it on again | `Sources/Services/RecorderEngine.swift` |
| System audio (macOS 14.2+) | Captured only while you record a meeting, with a red dot and timer in the menu bar. A Core Audio process tap of other apps' output; Sensen's own output is excluded | `Sources/Services/SystemAudioTap.swift`, `MeetingRecorder.swift` |
| Keyboard event tap | Matches your dictation key; every other event passes through untouched. Required for a global hotkey | `Sources/Services/EventTapService.swift` |
| Accessibility (paste / insert) | Synthesizes ⌘V, or inserts text into the box you aimed at in Gaze Mode | `Sources/Services/DeliveryService.swift`, `GazeTargetService.swift` |

**Network:** exactly three kinds of connection, and nothing else.

1. The one-time model downloads from Hugging Face (the speech model, about
   480 MB, and the 21 MB speaker models), performed by the
   [FluidAudio](https://github.com/FluidInference/FluidAudio) dependency
   (pinned to an immutable commit) and checked against pinned hashes.
2. **Check for Updates…**, only when the user picks it from the menu, never
   automatically or in the background: one HTTPS GET to
   `api.github.com/repos/<slug>/releases`, then at most an offer to open the
   release page in the browser. It never downloads or installs anything. It
   uses an ephemeral session (no cookies, no cache) and a generic
   `Sensen/<version>` user agent. Code: `Sources/Services/UpdateChecker.swift`.
3. **Google Calendar**, only for accounts the user signs in. OAuth 2.0 for
   installed apps: the system browser, a one-shot listener on 127.0.0.1, PKCE
   (S256), read-only scopes (`calendar.calendarlist.readonly`,
   `calendar.events.readonly`, `openid email`). Then GETs to the Calendar API
   every five minutes, and a revoke on Remove. Only `accounts.google.com`,
   `oauth2.googleapis.com` and `www.googleapis.com`, enforced in code.
   Refresh tokens are in the login Keychain, never in files or logs. All of it
   is in `Sources/Calendar`; `Tests/CalendarIsolationTests.swift` fails if
   audio, transcription, speaker or meeting code ever references that module
   or `URLSession`.

The bundled `sensen` reader (`Contents/Helpers/sensen`, the MCP server for AI
tools) has no network code at all; a test scans its sources to keep it that
way. Verify at runtime: `lsof -i -p $(pgrep -x Sensen)`.

**Model integrity:** the speech model is not shipped inside the app, and it is
fetched from a mutable branch — so every file is checked against SHA-256
hashes pinned in `Sources/Core/ModelIntegrity.swift` before Core ML is asked
to load it. Weights that do not match the ones this build was tested against
are refused, with an explanation. Regenerate them with
`Scripts/pin_model_hashes.sh` only when deliberately adopting a new upstream
model, and re-run `make selftest` before committing. Advanced users who want
to run newer upstream weights can opt out explicitly:
`defaults write com.alexspitz.sensen allowUnverifiedModel -bool true`.

**Storage — the complete inventory:** transcripts, learned vocabulary,
recordings, meetings (audio, metadata and transcripts) and a small state log
live in `~/Library/Application Support/Sensen`
(directories 0700, files 0600; recordings, meetings and the log excluded from Time
Machine). The log carries app names and timings, never transcript text. The
downloaded speech model lives in `~/Library/Application Support/FluidAudio`.
Settings live in the `com.alexspitz.sensen` preferences domain (settings from
Blurt's `com.alexspitz.blurt` are copied over once). Dictation
audio is deleted after transcription per your retention setting, and meeting
audio after 7 or 30 days if you choose (meeting transcripts are kept); "Clear History" also
strips transcript copies from retained recording manifests, and "Delete All
Sensen Data" in the dashboard removes everything above except the model.
Nothing is obfuscated — history and learned rules are plain JSON you can
open. To uninstall completely: delete the app, both Application Support
folders, and run `defaults delete com.alexspitz.sensen`.

**Deliberate non-goals and honest weaknesses**

- **Not sandboxed.** A global event tap cannot exist inside the App Sandbox.
  The compensating control is how little network code there is, and the
  smallness of the codebase.
- **Not notarized.** Releases are signed with a project-local certificate,
  not an Apple Developer ID. macOS will warn on first launch. Verify the
  SHA-256 checksum published with each release, or build from source.
- **Clipboard exposure.** Pasted transcripts transit the system clipboard,
  which Universal Clipboard syncs across your Apple devices and clipboard
  managers can read. This is inherent to pasting on macOS.
- **Meeting transcripts can leave through tools you connect.** The `sensen`
  reader is read-only and local, but an AI tool you connect to it sends what
  it reads to that tool's model provider.
- **Secure fields.** Sensen refuses to paste when secure keyboard input is
  active or the focused field is a password field, and never chooses secure
  fields as Gaze Mode targets.
- **Dictated secrets are still text.** If you speak a password, it will be
  typed, kept in history (unless history is off), and put on the clipboard —
  same as typing it yourself, but worth saying.

## Supported versions

The latest release only.

## Reporting a vulnerability

Use GitHub's private vulnerability reporting on this repository
(Security → Report a vulnerability), or open an issue for anything that is
not sensitive. Reports are read by a single maintainer; expect an answer
within a week, not within hours.
