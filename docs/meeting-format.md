# Meeting folder format

Every recorded meeting is one folder. This page is the contract for what is in
it, so other tools (and later versions of Sensen) can read meetings without
guessing.

```
~/Library/Application Support/Sensen/meetings/
├── inflight/                    meetings being recorded right now
│   └── 2026-12-08_1724/
└── 2026-12-08_1724/             a finished meeting
    ├── audio.wav
    ├── meta.json
    ├── transcript.json
    ├── transcript.md
    └── corrections.jsonl        reserved, not written yet
```

The whole `meetings/` folder is excluded from Time Machine, directories are
`0700` and files `0600`. Nothing leaves the Mac.

## Folder name (id)

The local start time, `yyyy-MM-dd_HHmm`. A second meeting started in the same
minute gets `-2`, then `-3`, and so on. The folder name is the meeting's `id`.

## Lifecycle

1. **Recording.** The folder lives in `meetings/inflight/<id>/`. `meta.json` is
   written at once (no `end` yet) and `audio.wav` grows as audio arrives.
2. **Stopped.** The WAV header is finalized, `meta.json` gets `end` and
   `duration_s`, and the folder moves to `meetings/<id>/`.
3. **Crash or force-quit while recording.** At the next launch the folder is
   found in `inflight/`, the WAV header is rebuilt from the file size,
   `meta.json` gets `"recovered": true`, and the folder moves up as in step 2.
   Nothing is deleted, even if the audio cannot be read.
4. **Transcription.** The meeting is queued (`transcript_status: "pending"`),
   transcribed on the Mac, and `transcript.json` / `transcript.md` are written
   (`"done"`), or the error is recorded (`"failed"`). Dictation always goes
   first; a meeting waits between ~30 s windows.
5. **Retention.** Audio is kept by default. With the "Meeting audio" setting at
   7 or 30 days, `audio.wav` is deleted that long after the meeting ends, but
   only once the transcript is done. `meta.json` then has `"audio_deleted": true`.
   Transcripts are never deleted automatically.

## audio.wav

Standard PCM WAV, 16 kHz, 16-bit, 2 channels, interleaved:

| channel | name   | source                                  |
|---------|--------|-----------------------------------------|
| left    | `me`   | the microphone                          |
| right   | `them` | everything the Mac plays (system audio) |

Both channels share one clock. Gaps on either side (for example nothing
playing) are written as digital silence, so a sample index means the same
moment on both channels. Alignment between the channels is kept within about
40 ms for the whole meeting.

While recording, the header's size fields are zero. Readers should trust the
file size, not the header, when a meeting may still be in `inflight/`.

## meta.json

```json
{
  "schema_version": 1,
  "id": "2026-12-08_1724",
  "start": "2026-12-08T22:24:01.512Z",
  "end": "2026-12-08T22:25:02.040Z",
  "duration_s": 60.528,
  "app_version": "1.3.2",
  "channels": ["me", "them"],
  "transcript_status": "done"
}
```

| key                 | type            | notes                                                  |
|---------------------|-----------------|--------------------------------------------------------|
| `schema_version`    | int             | `1`                                                    |
| `id`                | string          | the folder name                                        |
| `start`, `end`      | ISO 8601 string | UTC, milliseconds; `end` absent while recording        |
| `duration_s`        | number          | seconds of audio actually written                      |
| `app_version`       | string          | Sensen version that recorded it                        |
| `channels`          | [string]        | `["me", "them"]`, in WAV channel order                 |
| `recovered`         | bool, optional  | `true` if rebuilt after a crash                        |
| `transcript_status` | string, optional| `pending`, `done` or `failed`; absent = never queued   |
| `transcript_error`  | string, optional| why it failed, only with `failed`                      |
| `audio_deleted`     | bool, optional  | `true` once retention removed `audio.wav`              |
| `keep_audio`        | bool, optional  | `true` = pinned "Keep audio"; retention skips it       |
| `event`             | object, optional| the calendar event it was recorded for (below)         |

Status moves: anything → `pending`; `pending` → `done` or `failed`.

### event

Present when the meeting was started from the calendar (Join & Record, or
Start Meeting / Record while an event was about to start or under way). Read
from the Mac's calendars on the Mac; nothing is fetched from the network.

```json
"event": {
  "title": "Weekly planning",
  "calendar_event_id": "7kukuqrfedlm2f9t4a1mnc0ii2@google.com",
  "calendar": "Work",
  "start": "2026-12-09T15:00:00.000Z",
  "end": "2026-12-09T15:30:00.000Z",
  "organizer": { "name": "Dana Lee", "email": "dana@example.com" },
  "attendees": [
    { "name": "Dana Lee", "email": "dana@example.com" },
    { "name": null, "email": "sam@example.com" }
  ],
  "link": "https://meet.google.com/abc-defg-hij"
}
```

| key                 | type            | notes                                                    |
|---------------------|-----------------|----------------------------------------------------------|
| `title`             | string          | the event title; also the transcript's heading           |
| `calendar_event_id` | string          | the calendar's own id for the event (iCalendar UID when the account provides one) |
| `calendar`          | string, optional| the calendar's name                                      |
| `start`, `end`      | ISO 8601, opt.  | the scheduled times, not the recording's                 |
| `organizer`         | person, optional| `{ "name", "email" }`, either may be absent              |
| `attendees`         | [person]        | people on the invite (rooms and resources left out)      |
| `link`              | string, optional| the Zoom, Meet, Teams or Webex link found in the event   |

## transcript.json

```json
{
  "schema_version": 1,
  "model": {
    "name": "FluidInference/parakeet-tdt-0.6b-v3-coreml",
    "version": "pinned 2026-08-29",
    "hash": "<sha-256 over the pinned model file hashes>"
  },
  "transcribed_at": "2026-12-08T22:26:10Z",
  "segments": [
    { "start_s": 3.12, "end_s": 5.48, "channel": "me", "speaker": null, "text": "Can you hear me?" },
    { "start_s": 6.02, "end_s": 8.90, "channel": "them", "speaker": null, "text": "Yes, loud and clear." }
  ]
}
```

- `model.hash` is SHA-256 over the sorted `path=sha256` lines of every pinned
  model file (`ModelIntegrity.fingerprint`), so a transcript names the exact
  weights that produced it.
- `segments` from both channels, merged and sorted by `start_s` (`me` first on
  a tie). Times are seconds from the start of the meeting, to the millisecond.
- A segment ends at a pause longer than 0.8 s, at the end of a sentence, or
  after about 15 s.
- `speaker` is always `null` for now; it is reserved for telling people apart
  within the `them` channel.

## transcript.md

A readable copy of the same segments:

```
# Meeting — December 8, 2026 at 5:24 PM

[00:00:03] Me: Can you hear me?
[00:00:06] Them: Yes, loud and clear.
```

## corrections.jsonl (reserved)

The name is reserved for user corrections to the transcript, one JSON object
per line, appended as they are made. Sensen does not write or read it yet.
Tools must not create a different file under this name.

## Reading meetings from other tools

`Sensen.app/Contents/Helpers/sensen` is a read-only reader for this folder.
It never writes, moves, deletes or records anything, and it opens no
network sockets (a test scans its sources for writing APIs).

```
sensen meetings list [--limit N] [--json]
sensen meetings show <id> [--json]        # transcript.md, or transcript.json with --json
sensen meetings search <text> [--json]    # case-insensitive, across all transcripts
sensen mcp                                # stdio MCP server
```

The MCP server speaks JSON-RPC 2.0 over stdin/stdout, one message per line,
and offers three read-only tools: `list_meetings`, `get_transcript` and
`search_transcripts`. To use it with Claude Code:

```
claude mcp add sensen -- /Applications/Sensen.app/Contents/Helpers/sensen mcp
```

It reads `$SENSEN_HOME/meetings` if `SENSEN_HOME` is set, otherwise
`~/Library/Application Support/Sensen/meetings`. Meetings still under
`inflight/` are left out.

The helper is in `Contents/Helpers`, not `Contents/MacOS`: on the default
case-insensitive disk, `Contents/MacOS/sensen` would be the app's own
`Sensen` executable.
