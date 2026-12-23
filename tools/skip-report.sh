#!/bin/bash
# Prints the tests that skipped in a run, from the log the test helpers write (Tests/ReelTests/SkipLog.swift).
# A parallel `swift test` run prints nothing about skipped tests, so tools/ship.sh sets REEL_SKIP_LOG to a file before
# running test.sh and passes that file here afterwards.
#   tools/skip-report.sh LOGFILE
# Output: "skipped N" (N distinct tests), then one "  File.swift › test: reason" line each. A missing or empty log is 0.
set -uo pipefail
LOG="${1:-}"
[ -n "$LOG" ] || { echo "usage: tools/skip-report.sh LOGFILE" >&2; exit 2; }
if [ ! -s "$LOG" ]; then echo "skipped 0"; exit 0; fi
SORTED="$(sort -u "$LOG")"
echo "skipped $(printf '%s\n' "$SORTED" | grep -c .)"
printf '%s\n' "$SORTED" | awk -F'\t' '{ r = ($3 == "" ? "(no reason given)" : $3); sub(/\(\)$/, "", $2); printf "  %s › %s: %s\n", $1, $2, r }'
