#!/bin/bash
# Packs dist/Sensen.app into a DMG. Produces two identical files:
#   dist/Sensen.dmg          — stable name; the website's download button points
#                             at releases/latest/download/Sensen.dmg
#   dist/Sensen-<version>.dmg — versioned copy for the release archive
set -euo pipefail

cd "$(dirname "$0")/.."
APP="dist/Sensen.app"
[[ -d "$APP" ]] || { echo "Run Scripts/build.sh first — no $APP"; exit 1; }

# Release integrity gate: a DMG must carry a certificate-pinned designated
# requirement. An ad-hoc build gets a cdhash requirement instead, which resets
# every user's permission grants on update AND leaves a stale, lying entry in
# System Settings. Development can override explicitly; releases cannot ship
# it by accident.
if ! codesign -d -r- "$APP" 2>&1 | grep -q "certificate leaf"; then
  if [[ "${BLURT_ALLOW_ADHOC_DMG:-}" == "1" ]]; then
    echo "WARNING: packaging an ad-hoc build (BLURT_ALLOW_ADHOC_DMG=1)."
    echo "         Never publish this DMG — grants reset on every update."
  else
    echo "ERROR: $APP is not signed with a certificate-pinned requirement."
    echo "       Run 'make cert' once, then 'make build', and try again."
    echo "       (Dev-only escape hatch: BLURT_ALLOW_ADHOC_DMG=1 make dmg)"
    exit 1
  fi
fi

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT

echo "==> Staging"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"

cat > "$STAGE/Read Me First.txt" <<'TXT'
Sensen — free, local dictation and meeting transcripts for macOS
=================================================================

Installing
----------
1. Drag Sensen onto the Applications folder shown here.
2. Open Applications and double-click Sensen.

macOS will refuse the first launch, because this is a community build rather
than an Apple-notarized one:

   Open System Settings → Privacy & Security, scroll down, and click
   "Open Anyway" next to the message about Sensen. Then open it again.

First run
---------
Sensen asks for two permissions and downloads its speech model (about
480 MB, once).

  • Microphone    — to hear you.
  • Accessibility — to notice your dictation key and to paste for you.

The first time you record a meeting, macOS also asks to let Sensen record
system audio (the other side of the call).

Using it
--------
  • Tap the dictation key (Right Option by default): starts recording.
    Tap again: stops, transcribes, pastes.
  • Hold the key: records while you hold, stops when you let go.
  • Double-tap: toggles Gaze Mode (hands-free — look, talk, done).
  • Menu bar → Start Meeting: records your mic and the call, then writes
    transcript.md and transcript.json to
    ~/Library/Application Support/Sensen/meetings/.
    Recording calls may require everyone's consent where you live. Tell people.

Everything else lives in the menu bar icon → Open Dashboard.

Your audio never leaves this Mac. Sensen connects to the internet only for the
one-time model download and when you pick "Check for Updates…" (which only
looks at GitHub and never downloads or installs anything).

Source, issues, forks: https://github.com/alexandrespitz/sensen
TXT

echo "==> Building dist/Sensen.dmg"
rm -f "dist/Sensen.dmg" "dist/Sensen-$VERSION.dmg"
hdiutil create \
  -volname "Sensen" \
  -srcfolder "$STAGE" \
  -ov -format UDZO \
  "dist/Sensen.dmg" >/dev/null
cp "dist/Sensen.dmg" "dist/Sensen-$VERSION.dmg"

SIZE=$(du -h "dist/Sensen.dmg" | cut -f1)
SHA=$(shasum -a 256 "dist/Sensen.dmg" | awk '{print $1}')
echo "==> dist/Sensen.dmg ($SIZE)  +  dist/Sensen-$VERSION.dmg"
echo "    SHA-256: $SHA"
