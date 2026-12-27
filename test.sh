#!/bin/bash
# Run the unit tests with the same toolchain selection as build-app.sh.
set -euo pipefail
cd "$(dirname "$0")"

if ! xcodebuild -version >/dev/null 2>&1; then
  XCODE=""
  for candidate in /Applications/Xcode.app /Applications/Xcode-beta.app /Applications/Xcode*.app; do
    if [ -d "$candidate" ]; then XCODE="$candidate"; break; fi
  done
  if [ -z "$XCODE" ]; then
    echo "error: no Xcode found in /Applications; the Command Line Tools alone can't build SwiftUI apps." >&2
    exit 1
  fi
  export DEVELOPER_DIR="$XCODE/Contents/Developer"
fi

# The FFmpeg of the app, said aloud: SwiftPM remembers what Package.swift found the first time, also after Vendor/ffmpeg has come or gone.
FFMPEG_PREFIX="$(tools/ffmpeg/prefix.sh)"
export FFMPEG_PREFIX

# The hardware video encoder is one device for the whole Mac. Tests that can use it (tools/encoder-tests.py reads them from
# the test sources) run one after another, and in one copy of the project at a time (the lock file): several endless
# encodes at once, ended by force, can make the system's encoder driver panic. Everything else runs beside them in
# parallel processes (each class uses in-memory defaults and its own fixture folder). REEL_TEST_WORKERS sets their number
# (default 6; the timing tests do not like a crowded machine). REEL_TEST_SERIAL=1 runs all tests one after another and
# prints how long each took.
TURN="/private/tmp/reel-encoder-turn-$(id -u).lock"
if [ "${REEL_TEST_SERIAL:-0}" = "1" ]; then
  exec lockf -k "$TURN" swift test "$@"
fi
ENCODES="$(tools/encoder-tests.py)"
OTHERS="^(?!${ENCODES#^})"

OUT="$(mktemp -d "${TMPDIR:-/tmp}/local-test-out.XXXXXX")"
CHILDREN=""
trap 'rm -rf "${OUT:?}"' EXIT
# Skipped tests are written down (Tests/ReelTests/SkipLog.swift); whoever set REEL_SKIP_LOG reads them there.
export REEL_SKIP_LOG="${REEL_SKIP_LOG:-$OUT/.skips}"
# A time limit (alarm) or a stop reaches the run as a normal stop, never by force: an encode must get the chance to end.
stop() {
  local c
  for c in $CHILDREN; do pkill -TERM -P "$c" 2>/dev/null; kill -TERM "$c" 2>/dev/null; done
  exit "$1"
}
trap 'stop 142' ALRM
trap 'stop 143' TERM
trap 'stop 130' INT

start() { # start NAME COMMAND…: in the background, so that a stop is heard at once; its process is LAST
  local name="$1"
  shift
  "$@" > >(tee "$OUT/$name") 2>&1 &
  LAST=$!
  CHILDREN="$CHILDREN $LAST"
}
count() { # how many tests the last progress line of a part gives
  local n
  n="$(grep -oE '^\[[0-9]+/[0-9]+\]' "$OUT/$1" | tail -1 | tr -d '[]' || true)"
  echo "${n%/*}"
}

start build swift build --build-tests
wait "$LAST"
CHILDREN=""
RC=0
# The two parts run at the same time: nothing in the first can use the encoder, and the second still encodes one test at a time.
# Both only read the finished build, so SwiftPM's lock on it is left aside. REEL_TEST_APART=1 runs them one after the other.
start others swift test --ignore-lock --skip-build --parallel --num-workers "${REEL_TEST_WORKERS:-6}" "$@" --skip "$ENCODES"
FIRST=$LAST
if [ "${REEL_TEST_APART:-0}" = "1" ]; then wait "$FIRST" || RC=$?; fi
start encoding lockf -k "$TURN" swift test --ignore-lock --skip-build --parallel --num-workers 1 "$@" --skip "$OTHERS"
SECOND=$LAST
if [ "${REEL_TEST_APART:-0}" != "1" ]; then wait "$FIRST" || RC=$?; fi
wait "$SECOND" || RC=$?
CHILDREN=""
sleep 0.5   # tee writes its last lines
A="$(count others)"
B="$(count encoding)"
# A full run in which a whole part ran nothing proves nothing (a filter may well match tests of one part only).
if [ "$RC" -eq 0 ] && [ $# -eq 0 ]; then
  if [ "${A:-0}" -eq 0 ] || [ "${B:-0}" -eq 0 ]; then echo "error: one part of the run had no tests" >&2; exit 1; fi
fi
# A test that skipped because a service of macOS was busy gets its turn when nothing runs beside it.
if [ "$RC" -eq 0 ]; then
  start again tools/again-alone.sh "$REEL_SKIP_LOG" swift test --ignore-lock --skip-build --filter
  wait "$LAST" || true
  CHILDREN=""
fi
# The same question a ship asks (tools/check-skips.sh), said after a full run so that it is not first heard then. Here it stops nothing.
if [ "$RC" -eq 0 ] && [ $# -eq 0 ] && [ -f tools/ship.sh ]; then
  tools/check-skips.sh "$REEL_SKIP_LOG" || echo "warning: a ship would stop at these skips" >&2
fi
if [ "$RC" -eq 0 ]; then
  echo "Executed $(( ${A:-0} + ${B:-0} )) tests, with 0 failures (${B:-0} of them one at a time: they can use the video encoder)"
else
  # All of the output stays in .build/last-failed-run, and the names come last: a test process that a signal ended says so in one line that has
  # neither "failed" nor a line number, and it may leave no crash report.
  rm -rf .build/last-failed-run && mkdir -p .build/last-failed-run && cp "$OUT"/* .build/last-failed-run/ || true
  echo "Failed tests (all output: .build/last-failed-run):" >&2
  cat "$OUT"/* | tr '\r' '\n' | sed -nE \
    -e "s/^Test Case '-\[ReelTests\.([^ ]+) ([^]]+)\]' failed .*/  \1\/\2/p" \
    -e "s/^.*error: Process .* -XCTest ReelTests\.([^ ]+) .* exited with (.*)/  \1 ended by itself: \2/p" \
    -e "s/^HANG WATCHDOG: (.*nothing has moved.*)/  \1/p" | sort -u >&2 || true
  echo "Tests failed (exit $RC): ${A:-0} ran side by side, ${B:-0} one at a time" >&2
fi
exit $RC
