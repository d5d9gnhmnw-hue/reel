#!/bin/bash
# Runs the standard random-action soaks (`Reel --stress`, see Sources/Reel/Debug/StressRun.swift) and prints one table row
# per soak: file kind, seed, minutes, actions, hangs, stuck clocks, failed files, RSS first/last/peak, threads first/last/peak, fds.
#
#   tools/stress.sh [SECONDS_PER_SOAK] [PARALLEL]       defaults: 600 seconds, 3 soaks at a time
#   REEL_STRESS_SEED=100 tools/stress.sh 120            seeds are BASE+10 ... BASE+70 (default base 0 = 10, 20, ... 70)
#   REEL_STRESS_ONLY=dv tools/stress.sh 60              one soak: hdr | h264 | mixed | ts | dv | multi | chapters | songs | 360 | 360songs
#   REEL_BIN=/path/to/Reel                              another build (default: the debug build)
#
# The soaks: an HEVC 10-bit HDR MKV (extended engine), an H.264 MP4 (native engine), a playlist alternating native and
# extended files, an interlaced MPEG-2 TS, a Dolby Vision MKV (system decoder path), and an MKV with three audio tracks
# and one bitmap plus two text subtitle tracks (built here with ffmpeg in a temp folder that is removed at the end), and
# a playlist of chaptered files (tools/make-chapter-fixtures.sh) so Next/Previous Chapter have something to do, a playlist of
# songs, one of 360 / 3D videos, and one that alternates songs with 360 and flat videos (songs to projection and back). The
# last two switch between the native engine (about 15 more system threads) and the extended engine (16 decoder workers that the count
# subtracts); the thread-count trend is therefore judged like with like (ThreadOwners.trendByMix: each engine and picture/sound state
# only against itself), and the soak prints every sample with its state.
# Settings are in memory, audio is muted, nothing is written to ~/Library. A failing soak prints its seed and its last 30
# actions in its log (kept, and the folder printed, only when something failed); replay with
#   Reel --stress FILE... --seed SEED --seconds N
# Only one soak (or test run) at a time uses the hardware video encoder: the first that wants to stream, to record a camera or to save an
# HDR still (HEIC) takes the lock test.sh uses too; the others leave the first two out, say so, and save a PNG. PARALLEL does not change that.
# Exit status 0 when every soak passed.
set -uo pipefail
cd "$(dirname "$0")/.."
SECONDS_EACH="${1:-600}"
PARALLEL="${2:-3}"
ONLY="${REEL_STRESS_ONLY:-}"
BASE="${REEL_STRESS_SEED:-0}"

if ! xcodebuild -version >/dev/null 2>&1; then
  for c in /Applications/Xcode.app /Applications/Xcode-beta.app /Applications/Xcode*.app; do
    [ -d "$c" ] && export DEVELOPER_DIR="$c/Contents/Developer" && break
  done
fi
if [ -z "${REEL_BIN:-}" ]; then
  swift build >/dev/null 2>&1 || { echo "build failed"; exit 2; }
  REEL_BIN="$(swift build --show-bin-path)/Reel"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/reel-stress.XXXXXX")"
LOGS="$(mktemp -d "${TMPDIR:-/tmp}/reel-stress-logs.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
F=Fixtures

# The multi-track MKV: 20 s, audio eng/deu/fra, subtitles eng (bitmap), deu and fra (text).
MULTI="$WORK/multi-tracks.mkv"
ffmpeg -v error -y -i $F/bitmap-dvdsub.mkv -f lavfi -i "sine=frequency=440:duration=20" -f lavfi -i "sine=frequency=880:duration=20" \
  -i $F/pattern.srt -i $F/pattern.srt -map 0:v -map 0:a -map 1:a -map 2:a -map 0:s -map 3:0 -map 4:0 \
  -c:v copy -c:a aac -c:s:0 copy -c:s:1 srt -c:s:2 srt \
  -metadata:s:a:0 language=eng -metadata:s:a:1 language=deu -metadata:s:a:2 language=fra \
  -metadata:s:s:0 language=eng -metadata:s:s:1 language=deu -metadata:s:s:2 language=fra "$MULTI" || { echo "ffmpeg failed"; exit 2; }

# Songs for the music soak and the 360 / 3D mix (20 s each, generated here; the folder is removed with the rest).
SONGS="$WORK/songs"; mkdir -p "$SONGS"
for spec in "a.mp3|-c:a libmp3lame" "b.flac|-c:a flac" "c.m4a|-c:a aac" "d.ogg|-strict -2 -c:a vorbis" "e.opus|-c:a libopus"; do
  ffmpeg -v error -y -f lavfi -i "sine=frequency=$((300 + RANDOM % 500)):duration=20" -ac 2 ${spec#*|} -metadata title="Soak ${spec%%|*}" -metadata artist="Soak" "$SONGS/${spec%%|*}" || { echo "ffmpeg failed"; exit 2; }
done

# name|files
SOAKS=(
  "hdr|$F/hdr10-tagged.mkv"
  "h264|$F/pattern-h264-aac.mp4"
  "mixed|$F/pattern-h264-aac.mp4 $F/pattern-h264-aac.mkv $F/pattern-hevc-aac.mp4 $F/hdr10-pq.mkv $F/bands-sdr.mp4 $F/pattern-vp9-opus.webm"
  "ts|$F/interlaced-mpeg2-tff.ts"
  "dv|$F/dv-p81-rpu.mkv"
  "multi|$MULTI"
  "chapters|$F/chapters-titled.mkv $F/chapters-titled.mp4 $F/chapters-many.mkv $F/chapters-odd.mkv $F/chapters-none.mkv"
  "songs|$SONGS/a.mp3 $SONGS/b.flac $SONGS/c.m4a $SONGS/d.ogg $SONGS/e.opus"
  "360|$F/proj-equirect360-sv3d.mp4 $F/proj-equirect360.mkv $F/stereo-sbs-full.mkv $F/stereo-tb-full-st3d.mp4 $F/pattern-h264-aac.mp4"
  "360songs|$F/proj-equirect360-sv3d.mp4 $SONGS/b.flac $F/proj-equirect360.mkv $SONGS/a.mp3 $F/stereo-sbs-full.mkv $F/pattern-h264-aac.mp4 $SONGS/c.m4a"
)

run_one() {   # name seed files...
  local name="$1" seed="$2"; shift 2
  local sub=""
  [ "$name" = "multi" ] && sub="--subtitle $F/pattern.srt"
  "$REEL_BIN" --stress "$@" --seconds "$SECONDS_EACH" --seed "$seed" $sub >"$LOGS/$name.log" 2>&1
  echo "$?" >"$LOGS/$name.status"
}

i=0
for entry in "${SOAKS[@]}"; do
  i=$((i + 1))
  name="${entry%%|*}"; files="${entry#*|}"
  [ -n "$ONLY" ] && [ "$ONLY" != "$name" ] && continue
  seed=$((BASE + i * 10))
  # shellcheck disable=SC2086
  run_one "$name" "$seed" $files &
  while [ "$(jobs -rp | wc -l)" -ge "$PARALLEL" ]; do sleep 2; done
done
wait

printf '%-6s %-5s %-6s %-8s %-5s %-6s %-6s %-20s %-12s %-12s %s\n' soak seed min actions hangs stuck failed "rss first/last/peak" "threads f/l/peak" fds result
rc=0
for entry in "${SOAKS[@]}"; do
  name="${entry%%|*}"
  [ -f "$LOGS/$name.log" ] || continue
  log="$LOGS/$name.log"; status="$(cat "$LOGS/$name.status" 2>/dev/null || echo '?')"
  seed="$(grep -m1 -o 'seed=[0-9]*' "$log" | cut -d= -f2)"
  minutes="$(grep -m1 -o 'minutes=[0-9.]*' "$log" | cut -d= -f2)"
  actions="$(grep -m1 -o 'actions=[0-9]*' <(grep 'minutes=' "$log") | cut -d= -f2)"
  hangs="$(grep -c 'STRESS HANG' "$log")"
  stuck="$(grep -c 'STUCK CLOCK\|QUIET CHECK FAILED' "$log")"
  failed="$(grep -m1 -o 'failed-files=[0-9]*' "$log" | cut -d= -f2)"
  rss="$(grep -m1 'stress: rss' "$log" | sed -E 's/.*rss first=([0-9]+) last=([0-9]+) peak=([0-9]+).*/\1\/\2\/\3 MB/')"
  thr="$(grep -m1 'stress: rss' "$log" | sed -E 's/.*threads first=([0-9]+) last=([0-9]+) peak=([0-9]+).*/\1\/\2\/\3/')"
  fds="$(grep -m1 'stress: rss' "$log" | sed -E 's/.*fds first=([0-9]+) last=([0-9]+).*/\1\/\2/')"
  verdict="PASS"
  if [ "$status" != "0" ]; then
    rc=1
    case "$status" in 3) verdict="HANG";; 1) verdict="FAIL";; *) verdict="CRASH($status)";; esac
  fi
  printf '%-6s %-5s %-6s %-8s %-5s %-6s %-6s %-20s %-12s %-12s %s\n' "$name" "${seed:--}" "${minutes:--}" "${actions:--}" "$hangs" "$stuck" "${failed:--}" "${rss:--}" "${thr:--}" "${fds:--}" "$verdict"
done
if [ $rc -eq 0 ]; then rm -rf "$LOGS"; echo "all soaks passed (logs removed)"; else echo "logs: $LOGS"; fi
exit $rc
