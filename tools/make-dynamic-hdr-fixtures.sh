#!/bin/bash
# Builds the HDR10+ and Dolby Vision fixtures in Fixtures/ from stock Homebrew FFmpeg and two small C tools in
# tools/dynamic-hdr/. Nothing is downloaded.
#
#   hdr10plus.mkv       real HDR10+ (ST 2094-40 T.35 SEI on every frame), encoded by libx265 from an x265 --dhdr10-info JSON
#   dv-p81-rpu.mkv      Dolby Vision profile 8.1: a real RPU on every frame (libx265 -dolbyvision with an identity mapping
#                       attached to each frame as AV_FRAME_DATA_DOVI_METADATA) and the matching Matroska dvcC/dvvC record
#   dv-p84-rpu.mkv      the same for HLG (profile 8.4)
#   dv-p5-tagged.mkv    the 8.1 stream with its configuration rewritten to profile 5 (compatibility id 0). The pictures are
#                       still an HDR10 base layer, not IPT-PQ-C2, so colors are meaningless; it exercises routing and notices.
#   dv-p81-norpu.mkv    a Dolby Vision configuration (8.1, "RPU present") over a stream that has no RPU: the system Dolby Vision
#                       decoder rejects every frame, which is the case the engine's fallback to libavcodec exists for.
set -euo pipefail
cd "$(dirname "$0")/.."
PREFIX="${FFMPEG_PREFIX:-/opt/homebrew/opt/ffmpeg}"
FF="${FFMPEG:-ffmpeg}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
OUT=Fixtures
build() { clang -O1 -o "$WORK/$1" "tools/dynamic-hdr/$2" -I"$PREFIX/include" -L"$PREFIX/lib" -lavformat -lavcodec -lavutil; }
build dovi-config dovi-config.c
build dovi-rpu-encode dovi-rpu-encode.c

# 1. HDR10+: 48 frames, 640x360, per-frame metadata from a JSON file (24 entries; the last one repeats).
python3 - "$WORK/h.json" <<'PY'
import json, sys
frames = []
for i in range(24):
    frames.append({"SceneFrameIndex": i, "SceneId": 0, "SceneFirstFrameIndex": 0, "NumberOfWindows": 1, "TargetedSystemDisplayMaximumLuminance": 400,
                   "LuminanceParameters": {"AverageRGB": 1000 + i * 10, "MaxScl": [4000, 3000, 2000],
                                           "LuminanceDistributions": {"DistributionIndex": [1, 5, 10, 25, 50, 75, 90, 95, 99],
                                                                      "DistributionValues": [100, 200, 300, 500, 1000, 2000, 3000, 3500, 3900]}},
                   "BezierCurveData": {"TargetedSystemDisplayMaximumLuminance": 400, "KneePointX": 100, "KneePointY": 200, "NumberOfAnchors": 9,
                                       "BezierCurveAnchors": [100, 200, 300, 400, 500, 600, 700, 800, 900]}})
json.dump(frames, open(sys.argv[1], "w"))
PY
"$FF" -hide_banner -loglevel error -y -f lavfi -i "testsrc2=size=640x360:rate=24:duration=2,format=yuv420p10le" -c:v libx265 -pix_fmt yuv420p10le \
  -x265-params "hdr10=1:hdr10-opt=0:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400:dhdr10-info=$WORK/h.json:log-level=error:bframes=3:keyint=24" \
  -f matroska "$OUT/hdr10plus.mkv"

# 2. Dolby Vision. MP4 intermediates carry decode timestamps, which the tools need.
"$FF" -hide_banner -loglevel error -y -i "$OUT/hdr10plus.mkv" -c copy -tag:v hvc1 "$WORK/base.mp4"
"$FF" -hide_banner -loglevel error -y -i "$OUT/hlg.mkv" -t 1 -c copy -tag:v hvc1 "$WORK/base-hlg.mp4"
"$WORK/dovi-rpu-encode" "$WORK/base.mp4" "$OUT/dv-p81-rpu.mkv" pq
"$WORK/dovi-rpu-encode" "$WORK/base-hlg.mp4" "$OUT/dv-p84-rpu.mkv" hlg
"$FF" -hide_banner -loglevel error -y -i "$OUT/dv-p81-rpu.mkv" -c copy -tag:v hvc1 "$WORK/rpu81.mp4"
# dovi-config IN OUT profile level rpu_present el_present bl_present compatibility_id
"$WORK/dovi-config" "$WORK/rpu81.mp4" "$OUT/dv-p5-tagged.mkv" 5 6 1 0 1 0
"$WORK/dovi-config" "$WORK/base.mp4" "$OUT/dv-p81-norpu.mkv" 8 6 1 0 1 1
ls -l "$OUT"/hdr10plus.mkv "$OUT"/dv-*.mkv
