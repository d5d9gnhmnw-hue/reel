#!/bin/bash
# Builds Fixtures/bitmap-dvbsub.ts (H.264 + AAC + a DVB subtitle stream, MPEG-TS) and Fixtures/bitmap-xsub.avi (MPEG-4 + MP3 + an XSUB stream, AVI).
# ffmpeg cannot turn text into bitmaps, so tools/make-bitmap-subtitle-streams.c (libavcodec's own encoders) writes the subtitle streams, and ffmpeg muxes
# them with a test picture. Two events each (the first moved to the start by ffmpeg): at 0 s and 2 s, 200x60 block patterns; the DVB pages time out after 1 s.
#   tools/make-dvb-fixtures.sh
set -euo pipefail
cd "$(dirname "$0")/.."
PREFIX="${FFMPEG_PREFIX:-/opt/homebrew/opt/ffmpeg}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/reel-dvb.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
clang -o "$WORK/subgen" tools/make-bitmap-subtitle-streams.c -I"$PREFIX/include" -L"$PREFIX/lib" -lavformat -lavcodec -lavutil
"$WORK/subgen" dvb_subtitle "$WORK/dvb.ts"
"$WORK/subgen" xsub "$WORK/xsub.avi"
ffmpeg -v error -y -f lavfi -i "testsrc2=size=320x180:rate=30" -f lavfi -i "sine=frequency=440:sample_rate=48000" -i "$WORK/dvb.ts" \
  -map 0:v -map 1:a -map 2:s -t 6 -c:v libx264 -preset ultrafast -pix_fmt yuv420p -g 30 -c:a aac -c:s copy \
  -metadata:s:s:0 language=eng Fixtures/bitmap-dvbsub.ts
ffmpeg -v error -y -f lavfi -i "testsrc2=size=320x180:rate=30" -f lavfi -i "sine=frequency=440:sample_rate=48000" -i "$WORK/xsub.avi" \
  -map 0:v -map 1:a -map 2:s -t 6 -c:v mpeg4 -q:v 5 -pix_fmt yuv420p -c:a libmp3lame -c:s copy \
  -metadata:s:s:0 language=eng Fixtures/bitmap-xsub.avi
echo "wrote Fixtures/bitmap-dvbsub.ts and Fixtures/bitmap-xsub.avi"
