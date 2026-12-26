#!/bin/bash
# Stops at a skipped test that is not on tools/expected-skips.txt: a test that finds the app broken may say "skipped",
# and a skip is no failure. Compared by file and test, not by reason (reasons carry numbers).
#   tools/check-skips.sh SKIPLOG [LIST]     exit 0: every skip is expected
set -uo pipefail
LOG="${1:-}"
LIST="${2:-$(dirname "$0")/expected-skips.txt}"
[ -n "$LOG" ] || { echo "usage: tools/check-skips.sh SKIPLOG [LIST]" >&2; exit 2; }
[ -s "$LIST" ] || { echo "error: the list of expected skips is missing or empty: $LIST" >&2; exit 1; }
if [ ! -s "$LOG" ]; then exit 0; fi
awk -F'\t' '
  FNR == NR { if ($0 !~ /^#/ && NF >= 2) expected[$1 "\t" $2] = 1; next }
  { name = $2; sub(/\(\)$/, "", name)
    if (!(($1 "\t" name) in expected) && !(($1 "\t" name) in told)) { told[$1 "\t" name] = 1; printf "  not expected: %s › %s: %s\n", $1, name, substr($3, 1, 160); bad = 1 } }
  END { exit bad }
' "$LIST" "$LOG"
