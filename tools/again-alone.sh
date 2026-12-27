#!/bin/bash
# A test that skipped because a service of the system did not answer in time (macOS's translation, busy with the other tests) runs once more, alone, after all
# the others. Only when it has really run and passed is its line taken out of the skip log. Otherwise the line stays, and a ship stops at it as before.
#   tools/again-alone.sh SKIPLOG COMMAND...     COMMAND gets one more argument: the filter that matches this one test
set -uo pipefail
LOG="${1:-}"
[ $# -ge 2 ] || { echo "usage: tools/again-alone.sh SKIPLOG COMMAND..." >&2; exit 2; }
shift
[ -s "$LOG" ] || exit 0
NAMES="$(sed -nE 's/^.*\[once more alone: ([A-Za-z0-9_]+\/[A-Za-z0-9_]+)\]$/\1/p' "$LOG" | sort -u)"
[ -n "$NAMES" ] || exit 0
if [ "$(echo "$NAMES" | wc -l)" -gt 5 ]; then echo "More than five tests found a service of the system not answering: none is tried again." >&2; exit 0; fi
OUT="$(mktemp -d "${TMPDIR:-/tmp}/local-again.XXXXXX")"
trap 'rm -rf "${OUT:?}"' EXIT
for NAME in $NAMES; do
  : > "$OUT/skips"
  # "0 failures" right after the count: a test that skips again says "with 1 test skipped and 0 failures".
  if REEL_SKIP_LOG="$OUT/skips" "$@" "^ReelTests\\.${NAME%/*}/${NAME#*/}\$" > "$OUT/run" 2>&1 && [ ! -s "$OUT/skips" ] \
      && grep -qE 'Executed 1 test, with 0 failures' "$OUT/run"; then
    grep -vF "[once more alone: $NAME]" "$LOG" > "$OUT/rest"
    cat "$OUT/rest" > "$LOG"
    echo "Once more alone, passed: $NAME (a service of the system had not answered in time)"
  else
    echo "Once more alone, NOT passed: $NAME" >&2
    tail -15 "$OUT/run" >&2
  fi
done
exit 0
