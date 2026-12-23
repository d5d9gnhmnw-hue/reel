#!/bin/bash
# Runs AppleScript against a scratch copy of the debug build, from inside the app itself (no permission prompt, nothing registered with the system).
#   tools/check-scripting.sh [WORKDIR]
# The copy has its own bundle identifier (local.reel.app.scripting) so it can never be confused with an installed Reel, runs with --control-host
# (isolated, in-memory settings) and executes the chunks of tools/scripting-checks.txt through NSAppleScript addressed to itself, which goes through
# the real Reel.sdef and command classes. Prints one line per chunk. Never touches /Applications or ~/Library.
set -uo pipefail
cd "$(dirname "$0")/.."
WORK="${1:-$(mktemp -d "${TMPDIR:-/tmp}/reel-scripting.XXXXXX")}"
mkdir -p "$WORK"
APP="$WORK/ReelScripting.app"
swift build >/dev/null 2>&1 || { echo "build failed" >&2; exit 1; }
BIN="$(swift build --show-bin-path)/Reel"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Reel"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/Reel.sdef "$APP/Contents/Resources/Reel.sdef"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.reel.app.scripting' -c 'Set :CFBundleName ReelScripting' -c 'Set :CFBundleDisplayName ReelScripting' "$APP/Contents/Info.plist"
codesign --force --sign - "$APP" >/dev/null 2>&1
FIXTURE="$WORK/script-fixture.mkv"
ffmpeg -hide_banner -loglevel error -y -f lavfi -i testsrc2=size=320x180:rate=30 -f lavfi -i sine=frequency=440 -c:v mpeg4 -c:a aac -t 30 "$FIXTURE" || { echo "ffmpeg needed for the fixture" >&2; exit 1; }
sed "s|@FIXTURE@|$FIXTURE|g" tools/scripting-checks.txt > "$WORK/checks.txt"
"$APP/Contents/MacOS/Reel" --control-host 240 --script-test "$WORK/checks.txt" 2>/dev/null | grep -E '^\[' 
