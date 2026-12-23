#!/bin/bash
# Generates the small interlaced fixtures used by Tests/ReelTests/DeinterlaceTests.swift into Fixtures/.
# Every file shows testsrc2 (moving shapes, a running counter, sharp edges) so combing is easy to measure.
# Real interlacing: the source runs at the field rate and `tinterlace` weaves two consecutive pictures into
# one frame, so the two fields really are from different moments.
#   tools/make-interlaced-fixtures.sh [/path/to/ffmpeg]
set -euo pipefail
cd "$(dirname "$0")/.."
FFMPEG="${1:-/opt/homebrew/bin/ffmpeg}"
OUT=Fixtures
run() { "$FFMPEG" -hide_banner -loglevel error -y "$@"; }

# 576i25 MPEG-2 in MPEG-TS, top field first (DVD / PAL broadcast shape).
run -f lavfi -i "testsrc2=size=720x576:rate=50:duration=2,format=yuv420p" -vf "tinterlace=interleave_top" \
    -c:v mpeg2video -b:v 700k -maxrate 900k -bufsize 1800k -flags +ildct+ilme "$OUT/interlaced-mpeg2-tff.ts"

# 576i25 MPEG-2 in Matroska, bottom field first (DV-like order).
run -f lavfi -i "testsrc2=size=720x576:rate=50:duration=2,format=yuv420p" -vf "tinterlace=interleave_bottom" \
    -c:v mpeg2video -b:v 700k -maxrate 900k -bufsize 1800k -flags +ildct+ilme "$OUT/interlaced-mpeg2-bff.mkv"

# 1080i29.97 H.264 in Matroska, top field first (broadcast shape).
run -f lavfi -i "testsrc2=size=1920x1080:rate=60000/1001:duration=2,format=yuv420p" -vf "tinterlace=interleave_top" \
    -c:v libx264 -preset veryfast -b:v 1000k -maxrate 1000k -bufsize 1000k -flags +ildct+ilme -x264-params tff=1 "$OUT/interlaced-h264-1080i.mkv"

# Progressive MPEG-2 pictures in a stream whose container says top-field-first interlaced: the tag lies, the frames
# say progressive_frame, and nothing may be deinterlaced.
TMP="$(mktemp -d)"
run -f lavfi -i "testsrc2=size=720x576:rate=25:duration=2,format=yuv420p" -c:v mpeg2video -b:v 700k -maxrate 900k -bufsize 1800k -flags +bitexact "$TMP/p.mkv"
run -i "$TMP/p.mkv" -c copy -field_order tt "$OUT/progressive-tagged-interlaced.mkv"
rm -rf "$TMP"

ls -l "$OUT"/interlaced-* "$OUT"/progressive-tagged-interlaced.mkv

TMP2="$(mktemp -u)"
# 10-bit HDR10 (PQ, BT.2020, mastering display + light levels) interlaced H.264, top field first: the deinterlacer must
# keep the P010 format and every color attachment.
run -f lavfi -i "testsrc2=size=640x360:rate=50:duration=1.2,format=yuv420p10le" -vf "tinterlace=interleave_top" \
    -c:v libx264 -preset veryfast -pix_fmt yuv420p10le -b:v 800k -flags +ildct+ilme \
    -x264-params "tff=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):cll=1000,400" \
    "$OUT/interlaced-h264-10bit-hdr.mkv"

# A quarter turn in the display matrix on interlaced MPEG-2: rotation and deinterlacing must compose.
run -f lavfi -i "testsrc2=size=352x288:rate=50:duration=1,format=yuv420p" -vf "tinterlace=interleave_top" \
    -c:v mpeg2video -b:v 600k -flags +ildct+ilme "$TMP2.mkv"
run -display_rotation 90 -i "$TMP2.mkv" -c copy "$OUT/interlaced-mpeg2-rotated.mkv"
rm -f "$TMP2.mkv"
ls -l "$OUT/interlaced-h264-10bit-hdr.mkv" "$OUT/interlaced-mpeg2-rotated.mkv"

# Interlaced HEVC (decodes in VideoToolbox, so the deinterlacer receives hardware frames and must copy them out).
run -f lavfi -i "testsrc2=size=640x360:rate=50:duration=1.2,format=yuv420p" -vf "tinterlace=interleave_top" \
    -c:v libx265 -preset ultrafast -b:v 500k -x265-params "interlace=tff:log-level=error" -tag:v hvc1 "$OUT/interlaced-hevc.mkv"
ls -l "$OUT/interlaced-hevc.mkv"
