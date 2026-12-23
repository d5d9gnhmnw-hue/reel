#!/bin/bash
# Generates the small chaptered fixtures used by Tests/ReelTests/ChapterTests.swift into Fixtures/.
#   chapters-titled.mkv / .mp4  40 s, six titled chapters (one with non-Latin text), H.264 + AAC
#   chapters-none.mkv           the same picture with no chapters
#   chapters-single.mkv         one chapter that covers the whole file
#   chapters-odd.mkv            first chapter at 20 s, two chapters with one start, untitled, blank title, one past the end
#                               (the muxer itself drops chapters written out of order or overlapping, so those cases are unit tests)
#   chapters-many.mkv           400 chapters, one every 0.1 s
#   chapters-markers.mkv        40 s with marker names: Recap, Opening, two ordinary chapters (one called "Introduction to the Case"),
#                               End Credits, Preview (Skip Intro / Recap / Credits)
#   tools/make-chapter-fixtures.sh [/path/to/ffmpeg] [--markers-only]
set -euo pipefail
cd "$(dirname "$0")/.."
FFMPEG="${1:-/opt/homebrew/bin/ffmpeg}"
OUT=Fixtures
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
run() { "$FFMPEG" -hide_banner -loglevel error -y "$@"; }

# One source for every file: moving test picture with a running counter, a tone, 40 s.
run -f lavfi -i "testsrc2=size=320x180:rate=24:duration=40,format=yuv420p" -f lavfi -i "sine=frequency=440:duration=40" \
    -c:v libx264 -preset veryfast -g 24 -b:v 200k -c:a aac -b:a 64k -shortest "$TMP/base.mp4"

# Writes an ffmetadata file: chapter lines are "start_ms end_ms title" (title may be empty to leave it out).
meta() {
  local out="$1"; shift
  {
    echo ";FFMETADATA1"
    while [ $# -gt 0 ]; do
      echo "[CHAPTER]"; echo "TIMEBASE=1/1000"; echo "START=$1"; echo "END=$2"
      if [ -n "$3" ]; then echo "title=$3"; fi
      shift 3
    done
  } > "$out"
}

meta "$TMP/markers.txt" 0 4000 "Recap" 4000 10000 "Opening" 10000 20000 "Introduction to the Case" 20000 30000 "The Heist" \
     30000 37000 "End Credits" 37000 40000 "Preview"
run -i "$TMP/base.mp4" -i "$TMP/markers.txt" -map 0 -map_metadata 1 -map_chapters 1 -c copy "$OUT/chapters-markers.mkv"
if [ "${2:-}" = "--markers-only" ]; then ls -l "$OUT"/chapters-markers.mkv; exit 0; fi

meta "$TMP/titled.txt" 0 6000 "Opening" 6000 12000 "The Heist" 12000 18000 "Chapter Without Luck" \
     18000 26000 "第四章 – 逃亡" 26000 33000 "Épilogue" 33000 40000 "Credits"
run -i "$TMP/base.mp4" -i "$TMP/titled.txt" -map 0 -map_metadata 1 -map_chapters 1 -c copy "$OUT/chapters-titled.mkv"
run -i "$TMP/base.mp4" -i "$TMP/titled.txt" -map 0 -map_metadata 1 -map_chapters 1 -c copy "$OUT/chapters-titled.mp4"
run -i "$TMP/base.mp4" -map_chapters -1 -c copy "$OUT/chapters-none.mkv"

meta "$TMP/single.txt" 0 40000 "Everything"
run -i "$TMP/base.mp4" -i "$TMP/single.txt" -map 0 -map_metadata 1 -map_chapters 1 -c copy "$OUT/chapters-single.mkv"

# Odd: written out of order and overlapping (the Matroska muxer drops those); two chapters start at 30 s; one untitled;
# one blank; one at 90 s, past the end of the 40 s file.
meta "$TMP/odd.txt" 20000 30000 "Third" 0 10000 "First" 10000 20000 "Second" 15000 25000 "Overlaps" \
     30000 35000 "Same start A" 30000 36000 "Same start B" 36000 38000 "" 38000 39000 "   " 90000 95000 "Past the end"
run -i "$TMP/base.mp4" -i "$TMP/odd.txt" -map 0 -map_metadata 1 -map_chapters 1 -c copy "$OUT/chapters-odd.mkv"

python3 - "$TMP/many.txt" <<'PY'
import sys
with open(sys.argv[1], "w") as f:
    f.write(";FFMETADATA1\n")
    for i in range(400):
        f.write("[CHAPTER]\nTIMEBASE=1/1000\nSTART=%d\nEND=%d\ntitle=Scene %d\n" % (i * 100, i * 100 + 100, i + 1))
PY
run -i "$TMP/base.mp4" -i "$TMP/many.txt" -map 0 -map_metadata 1 -map_chapters 1 -c copy "$OUT/chapters-many.mkv"

ls -l "$OUT"/chapters-*
