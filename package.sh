#!/bin/bash
# Builds the release app and packages it for another Mac:
#   ./package.sh            → dist/Reel.dmg (+ Reel.zip, SHA256SUMS)
#   ./package.sh --skip-tests
set -euo pipefail
cd "$(dirname "$0")"

SKIP_TESTS=0
for arg in "$@"; do
  case "$arg" in
    --skip-tests) SKIP_TESTS=1 ;;
    *) echo "unknown flag: $arg"; exit 2 ;;
  esac
done

# REEL_APP_OUT=/some/Reel.app builds and packages from there (checks that must not register the app).
APP="${REEL_APP_OUT:-Reel.app}"
NAME="$(basename "$APP")"
DIST="dist"

if [ "$SKIP_TESTS" -eq 0 ]; then
  echo "▸ Running unit tests…"
  ./test.sh 2>&1 | grep -E "Test Suite 'All tests'|error:|Executed" | tail -3
fi

# What the app is built from, noted before the build: tools/publish.sh publishes only that source.
SOURCES=""
if [ -f tools/export-source.py ]; then
  SOURCES="$(mktemp "${TMPDIR:-/tmp}/reel-sources.XXXXXX")"
  python3 -B tools/export-source.py --manifest "$SOURCES"
fi

echo "▸ Building release…"
# The whole output is kept: a failed build or bundle check must stop here, or an older Reel.app would be packaged.
BUILDLOG="$(mktemp "${TMPDIR:-/tmp}/reel-build.XXXXXX")"
if ! ./build-app.sh release >"$BUILDLOG" 2>&1; then
  grep -E "error|FAIL" "$BUILDLOG" | head -20 >&2 || true
  tail -15 "$BUILDLOG" >&2
  echo "error: the build failed; nothing was packaged (the whole output: $BUILDLOG)" >&2
  exit 1
fi
grep -E "Built|Bundled|Signed|Icon:|Linked SDK|Acknowledgments|Updates:|warning" "$BUILDLOG" || true
rm -f "$BUILDLOG"
plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true; }
for key in CFBundleShortVersionString CFBundleVersion; do
  WANT="$(plist_value Resources/Info.plist "$key")"
  HAVE="$(plist_value "$APP/Contents/Info.plist" "$key")"
  if [ -z "$WANT" ] || [ "$HAVE" != "$WANT" ]; then
    echo "error: $APP has $key '$HAVE', Resources/Info.plist says '$WANT'; nothing was packaged" >&2
    exit 1
  fi
done
VERSION="$(plist_value "$APP/Contents/Info.plist" CFBundleShortVersionString)"
echo "  Reel $VERSION · $(lipo -archs "$APP/Contents/MacOS/Reel") · min macOS $(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$APP/Contents/Info.plist")"

# dist/libraries holds the source archives of the libraries (tools/library-sources.sh): it stays.
mkdir -p "$DIST"; find "$DIST" -mindepth 1 -maxdepth 1 ! -name libraries -exec rm -rf {} +
[ -z "$SOURCES" ] || mv -f "$SOURCES" "$DIST/SOURCE.sums"

echo "▸ Zipping…"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$DIST/Reel.zip"
# A framework whose links were followed fails here, not on the other Mac.
UNZ="$(mktemp -d "${TMPDIR:-/tmp}/reel-zip-check.XXXXXX")"
ditto -x -k "$DIST/Reel.zip" "$UNZ"
codesign --verify --deep --strict "$UNZ/$NAME" || { echo "error: the zipped app does not verify" >&2; exit 1; }
rm -rf "${UNZ:?}"

echo "▸ Building DMG…"
# Stage in a unique temp folder outside dist/ (not indexed by Spotlight, never
# shared with an earlier run) and build to a temp name, then move into place.
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/reel-dmg-stage.XXXXXX")"
DMGTMP="${STAGE}.dmg"
HDLOG="${STAGE}.log"
trap 'rm -rf "$STAGE" "$DMGTMP" "$HDLOG"' EXIT
touch "$STAGE/.metadata_never_index"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
DMG_OK=0
ATTEMPT=1
while [ "$ATTEMPT" -le 5 ]; do
  rm -f "$DMGTMP"
  if hdiutil create -volname "Reel" -srcfolder "$STAGE" -ov -format UDZO "$DMGTMP" >"$HDLOG" 2>&1; then
    DMG_OK=1; break
  fi
  echo "  hdiutil attempt $ATTEMPT failed: $(grep -v deprecated "$HDLOG" | tail -1)"
  # A leftover mount of an earlier image can keep the volume busy.
  for MP in $(hdiutil info 2>/dev/null | awk -v img="$DMGTMP" 'index($0, img) {f=1} f && /\/Volumes\// {print $NF; f=0}'); do
    hdiutil detach "$MP" -force >/dev/null 2>&1 || true
  done
  sleep $((ATTEMPT * 2))
  ATTEMPT=$((ATTEMPT + 1))
done
if [ "$DMG_OK" -ne 1 ] || [ ! -f "$DMGTMP" ]; then
  echo "DMG creation failed after 5 attempts" >&2
  exit 1
fi
mv -f "$DMGTMP" "$DIST/Reel.dmg"
rm -rf "$STAGE" "$HDLOG"

(cd "$DIST" && shasum -a 256 Reel.dmg Reel.zip > SHA256SUMS)

echo "▸ Not notarized."
echo "  First launch on another Mac: open Reel once, then System Settings ▸ Privacy & Security ▸ Open Anyway."
echo
echo "Done → $DIST/"
ls -lh "$DIST"
