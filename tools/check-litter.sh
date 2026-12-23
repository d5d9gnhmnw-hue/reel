#!/bin/bash
# Proves that tests and debug flags leave nothing behind: no scratch/test preference plists in ~/Library/Preferences
# and no reel-* items in the temp directory. Runs a test subset plus --probe, --decode-test and --snapshot on fixtures,
# waits for cfprefsd to settle, and fails when either count grew.
#   tools/check-litter.sh [TEST_FILTER]     (default filter: RememberTests|PlaylistTests|AccessibilityTests|HDRInterfaceTests)
set -uo pipefail
cd "$(dirname "$0")/.."
FILTER="${1:-RememberTests|PlaylistTests|AccessibilityTests|HDRInterfaceTests|BugHunt2Tests}"
PREFS="$HOME/Library/Preferences"
TMP="${TMPDIR:-/tmp}"

if ! xcodebuild -version >/dev/null 2>&1; then
  for c in /Applications/Xcode.app /Applications/Xcode-beta.app /Applications/Xcode*.app; do
    [ -d "$c" ] && export DEVELOPER_DIR="$c/Contents/Developer" && break
  done
fi

# Every preference domain a test or debug run may create: the scratch suites and the per-test suites of older tests.
count_prefs() { ls "$PREFS" 2>/dev/null | grep -c -E '^(local\.reel\.scratch\.|local\.reel\.test\.|reel\.(a11y|locale|timing|style|remember|playlist)\.|Reel(BugHunt[0-9]*|Hunt[0-9]*|ThumbLoop)-|BugHuntPrefs)' || true; }
count_scratch() { ls "$PREFS" 2>/dev/null | grep -c -E '^local\.reel\.scratch\.' || true; }
count_tmp() { ls "$TMP" 2>/dev/null | grep -c -E '^reel-' || true; }

swift build >/dev/null 2>&1 || { echo "build failed"; exit 2; }
BIN="$(swift build --show-bin-path)/Reel"
PROBE="Fixtures/bands-sdr.mp4"; [ -f "$PROBE" ] || PROBE="$(ls Fixtures/*.mp4 | head -1)"

sleep 2
scratch0=$(count_scratch); prefs0=$(count_prefs); tmp0=$(count_tmp)
echo "before: scratch=$scratch0 all-test-domains=$prefs0 temp-reel-items=$tmp0"

echo "== (a) test subset: $FILTER"
swift test --filter "$FILTER" >/dev/null 2>&1; echo "   exit $?"
echo "== (b) --probe"
"$BIN" --probe "$PROBE" >/dev/null 2>&1; echo "   exit $?"
echo "== (c) --decode-test"
"$BIN" --decode-test "$PROBE" 2 >/dev/null 2>&1; echo "   exit $?"
echo "== (d) --snapshot"
SNAP="$(mktemp -d "${TMPDIR:-/tmp}/snapcheck.XXXXXX")"
"$BIN" --snapshot "$SNAP" "$PROBE" >/dev/null 2>&1; echo "   exit $?"
rm -rf "$SNAP"
echo "== (e) --hdr-ui-report"
"$BIN" --hdr-ui-report >/dev/null 2>&1; echo "   exit $?"

echo "== (f) --stress (8 s, two files)"
"$BIN" --stress "$PROBE" Fixtures/pattern-h264-aac.mkv --seconds 8 --seed 1 --quiet-every 4 >/dev/null 2>&1; echo "   exit $?"

echo "waiting 10 s for cfprefsd..."
sleep 10
scratch1=$(count_scratch); prefs1=$(count_prefs); tmp1=$(count_tmp)
echo "after:  scratch=$scratch1 all-test-domains=$prefs1 temp-reel-items=$tmp1"
if [ "$scratch1" -gt "$scratch0" ] || [ "$prefs1" -gt "$prefs0" ] || [ "$tmp1" -gt "$tmp0" ]; then
  echo "LITTER: scratch +$((scratch1-scratch0)), test domains +$((prefs1-prefs0)), temp items +$((tmp1-tmp0))"
  exit 1
fi
echo "CLEAN: nothing was left behind"
