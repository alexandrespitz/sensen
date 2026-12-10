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

cp Scripts/read-me-first.txt "$STAGE/Read me first.txt"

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
