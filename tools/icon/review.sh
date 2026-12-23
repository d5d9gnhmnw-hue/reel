#!/bin/bash
# Review renders for the app icon, using the macOS 27 Liquid Glass renderer (ictool --design-generation 27).
# Icons are drawn at 80.5 % of their box like macOS does, so sizes and the Dock row compare fairly.
#   tools/icon/review.sh check [DOC]                validate: JSON, all six appearances render, actool compiles
#   tools/icon/review.sh one   [DOC] OUT.png        six appearances, real 16–256 px sizes, Dock row
#   tools/icon/review.sh zoom  [DOC] OUT.png        16/32 px true pixels, magnified
#   tools/icon/review.sh board OUT.png LABEL=DOC …  one row per document, for side-by-side comparison
# DOC defaults to Resources/AppIcon.icon.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd -P)"
BIN="$ROOT/.build/icon-review"
SRC="$ROOT/tools/icon/review.swift"
if [ ! -x "$BIN" ] || [ "$SRC" -nt "$BIN" ]; then
  mkdir -p "$ROOT/.build"
  xcrun swiftc -O "$SRC" -o "$BIN" 2>/dev/null || xcrun swiftc -O "$SRC" -o "$BIN"
fi
DOC="$ROOT/Resources/AppIcon.icon"
mode="${1:-}"; shift || true
case "$mode" in
  check) exec "$BIN" check "${1:-$DOC}" ;;
  one|zoom)
    if [ $# -ge 2 ]; then exec "$BIN" "$mode" "$1" "$2" "${3:-Reel}"; else exec "$BIN" "$mode" "$DOC" "${1:?output png}" "Reel"; fi ;;
  board) exec "$BIN" board "$@" ;;
  *) sed -n '2,9p' "$0"; exit 2 ;;
esac
