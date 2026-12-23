#!/bin/bash
# Whole-feature smoke: one real end-to-end path per feature group, against generated fixtures and loopback stubs.
# Headless and isolated: every launch of the debug binary uses one of the flags listed in StateIsolation (scratch settings,
# nothing read from or written to the owner's real preferences, recents or files), the temp folder is private and removed at
# the end, and network use is 127.0.0.1 only (tools/smoke-stub.py). Nothing is installed, downloaded or bumped.
#
#   tools/smoke.sh                     build if needed, run every step, print one PASS / FAIL / SKIP line per step
#   tools/smoke.sh --list              the step names
#   tools/smoke.sh --only REGEX        only steps whose name matches (egrep)
#   tools/smoke.sh --light             leave out the steps that need a lot of CPU or time (audio-stage report, soak, accessibility dump,
#                                      the XCTest groups): use this while the Mac is busy
#   SMOKE_KEEP=1 tools/smoke.sh        keep the temp folder (its path is printed) for a failed step's output
#
# Every command has a time limit (perl alarm). A step is PASS when its facts check out, FAIL when they do not (the
# command's last lines are printed), SKIP when the Mac cannot run it (and the reason is printed). Last line:
# "SMOKE PASS n/n (k skipped)" with exit 0, or "SMOKE FAIL f of n steps" with exit 1.
# Groups with no headless entry point run their own XCTest class through ./test.sh --filter as the step.
set -u
cd "$(dirname "$0")/.."
ROOT="$PWD"

ONLY=""; LIGHT=0; LIST=0
while [ $# -gt 0 ]; do
  case "$1" in
    --only) ONLY="${2:-}"; shift ;;
    --light) LIGHT=1 ;;
    --list) LIST=1 ;;
    -h|--help) sed -n 2,17p "$0"; exit 0 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
  shift
done

if ! xcodebuild -version >/dev/null 2>&1; then
  for c in /Applications/Xcode.app /Applications/Xcode-beta.app /Applications/Xcode*.app; do
    [ -d "$c" ] && export DEVELOPER_DIR="$c/Contents/Developer" && break
  done
fi

PREFS="$HOME/Library/Preferences"
count_prefs() { ls "$PREFS" 2>/dev/null | grep -c -E '^(local\.reel\.scratch\.|local\.reel\.test\.|reel\.(a11y|locale|timing|style|remember|playlist)\.|Reel(BugHunt[0-9]*|Hunt[0-9]*|ThumbLoop)-|BugHuntPrefs)' || true; }

# ---------------------------------------------------------------- the private world
WORK="$(mktemp -d "${TMPDIR:-/tmp}/reel-smoke.XXXXXX")"
export TMPDIR="$WORK/tmp"; mkdir -p "$TMPDIR"
FX="$WORK/fx"; OUT="$WORK/out"; mkdir -p "$FX" "$OUT"
STUBPIDS=""
cleanup() {
  for p in $STUBPIDS; do kill "$p" 2>/dev/null; done
  if [ "${SMOKE_KEEP:-0}" = "1" ]; then echo "kept: $WORK"; else rm -rf "$WORK"; fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

FF="${FFMPEG:-/opt/homebrew/bin/ffmpeg}"; FP="$(dirname "$FF")/ffprobe"
PASSED=0; FAILED=0; SKIPPED=0; TOTAL=0
BIN=""
PREFS_BEFORE="$(count_prefs)"

now() { perl -MTime::HiRes=time -e 'printf "%.1f", time'; }
# tmo SECONDS cmd args…: the command with a time limit; exit 142 means it ran out of time.
tmo() { local s="$1"; shift; perl -e 'alarm shift; exec @ARGV' "$s" "$@"; }
reel() { tmo "$1" "$BIN" "${@:2}"; }        # reel SECONDS --flag … (stdout and stderr to the caller)
num() { sed -n "s/.*$1[^0-9.-]*\\([0-9.][0-9.]*\\).*/\\1/p" | head -1; }

FACT=""; WHY=""; LAST=""
ok() { FACT="$*"; return 0; }
bad() { FACT="$*"; LAST="${LAST:-}"; return 1; }
skip() { WHY="$*"; return 77; }

STEPS=""
step() { STEPS="$STEPS $1"; }
HEAVY=" audio-stage stress a11y-dump xct-audio xct-library xct-hls xct-dlna-cast xct-vcd xct-links xct-subtitle2 xct-music xct-playlist "
run_steps() {
  local name t0 t1 rc
  for name in $STEPS; do
    # build and fixtures always run: every other step needs them.
    if [ -n "$ONLY" ] && [ "$name" != "build" ] && [ "$name" != "fixtures" ] && ! echo "$name" | grep -E -q "$ONLY"; then continue; fi
    if [ "$LIGHT" = "1" ] && echo "$HEAVY" | grep -q " $name "; then continue; fi
    TOTAL=$((TOTAL + 1)); FACT=""; WHY=""; LAST=""
    t0="$(now)"
    "s_${name//-/_}"; rc=$?
    t1="$(now)"
    local secs; secs="$(perl -e "printf '%.1f', $t1 - $t0")"
    case $rc in
      0) PASSED=$((PASSED + 1)); printf 'PASS  %-18s %s (%ss)\n' "$name" "$FACT" "$secs" ;;
      77) SKIPPED=$((SKIPPED + 1)); TOTAL=$((TOTAL - 1)); printf 'SKIP  %-18s %s\n' "$name" "$WHY" ;;
      *) FAILED=$((FAILED + 1)); printf 'FAIL  %-18s %s (%ss)\n' "$name" "$FACT" "$secs"
         if [ -n "$LAST" ]; then printf '%s\n' "$LAST" | tail -8 | cut -c1-220 | sed 's/^/        | /'; fi ;;
    esac
  done
}

# Run a command with a limit, keep its output in $OUT/NAME.txt and in LAST (the tail is shown if the step fails).
cap() { # cap NAME SECONDS cmd…
  local n="$1" s="$2"; shift 2
  tmo "$s" "$@" >"$OUT/$n.txt" 2>"$OUT/$n.err"; CAPRC=$?
  LAST="$(tail -12 "$OUT/$n.txt"; tail -4 "$OUT/$n.err")"
  return 0
}
capreel() { local n="$1" s="$2"; shift 2; cap "$n" "$s" "$BIN" "$@"; }
timedout() { [ "$CAPRC" = "142" ] && { bad "timed out"; return 0; }; return 1; }

# A fixture of the project's Fixtures/ folder, made by its own generator when it is missing.
fixture() { # fixture NAME GENERATOR…  → path on stdout, or nothing when it cannot be made
  local f="$ROOT/Fixtures/$1"; shift
  if [ ! -e "$f" ] && [ $# -gt 0 ]; then
    ( cd "$ROOT" && tmo 600 "$@" >/dev/null 2>&1 )
  fi
  [ -e "$f" ] && echo "$f"
}

# ---------------------------------------------------------------- build
s_build() {
  cap build 1800 nice -n 15 swift build
  [ "$CAPRC" = "0" ] || { bad "swift build failed"; return 1; }
  BIN="$(swift build --show-bin-path 2>/dev/null)/Reel"
  [ -x "$BIN" ] || { bad "no binary at $BIN"; return 1; }
  local w; w="$(grep -c 'warning:' "$OUT/build.err" "$OUT/build.txt" 2>/dev/null | awk -F: '{s+=$2} END {print s+0}')"
  ok "debug build ready ($w warning lines printed by this build run)"
}
step build

# ---------------------------------------------------------------- fixtures
s_fixtures() {
  [ -x "$FF" ] || { skip "no ffmpeg at $FF"; return 77; }
  local c=(-hide_banner -loglevel error -y)
  "$FF" "${c[@]}" -f lavfi -i testsrc2=size=1280x720:rate=30 -f lavfi -i sine=frequency=440:sample_rate=48000 -t 6 \
        -c:v libx264 -preset ultrafast -g 30 -pix_fmt yuv420p -c:a aac -ac 1 -movflags +faststart "$FX/h264.mp4" || { bad "could not make h264.mp4"; return 1; }
  printf '1\n00:00:00,500 --> 00:00:02,500\nSmoke <i>text</i>\n\n2\n00:00:03,000 --> 00:00:05,500\nSecond\nline\n' > "$FX/text.srt"
  printf ';FFMETADATA1\ntitle=Smoke\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=2000\ntitle=Opening\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=2000\nEND=4000\ntitle=Middle\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=4000\nEND=6000\ntitle=Ending\n' > "$FX/chapters.txt"
  "$FF" "${c[@]}" -i "$FX/h264.mp4" -i "$FX/text.srt" -i "$FX/chapters.txt" -map 0 -map 1 -map_metadata 2 -c copy -c:s srt -metadata:s:s:0 language=eng "$FX/h264.mkv" || { bad "could not make h264.mkv"; return 1; }
  # A live-style transport stream, an HLS ladder (720p and 360p), music in three formats.
  "$FF" "${c[@]}" -f lavfi -i testsrc2=size=640x360:rate=25 -f lavfi -i sine=frequency=440:sample_rate=48000 -t 8 -c:v libx264 -preset ultrafast -g 25 -c:a aac -f mpegts "$FX/live.ts" || { bad "could not make live.ts"; return 1; }
  mkdir -p "$FX/hls" "$FX/music" "$FX/cd"
  "$FF" "${c[@]}" -f lavfi -i testsrc2=size=1280x720:rate=25 -f lavfi -i sine=frequency=440:sample_rate=48000 -t 6 -filter_complex "[0:v]split=2[a][b];[b]scale=640:360[bs]" \
        -map "[a]" -map 1:a -map "[bs]" -map 1:a -c:v libx264 -preset ultrafast -g 25 -c:a aac -f hls -hls_time 2 -hls_playlist_type vod -master_pl_name master.m3u8 \
        -var_stream_map "v:0,a:0 v:1,a:1" -hls_segment_filename "$FX/hls/v%v_%03d.ts" "$FX/hls/v%v.m3u8" || { bad "could not make the HLS ladder"; return 1; }
  local n=0 spec
  for spec in "chord.mp3:-c:a libmp3lame -b:a 192k" "chord.flac:-c:a flac" "chord.m4a:-c:a aac -b:a 160k" "chord.wav:-c:a pcm_s16le"; do
    # shellcheck disable=SC2086
    "$FF" "${c[@]}" -f lavfi -i "aevalsrc=0.3*sin(2*PI*440*t)+0.2*sin(2*PI*660*t)|0.3*sin(2*PI*440*t)+0.2*sin(2*PI*880*t):s=44100:d=3.0" ${spec#*:} "$FX/music/${spec%%:*}" && n=$((n + 1))
  done
  # An Audio CD folder: AIFF tracks and the table of contents the system writes.
  for n in 1 2 3; do "$FF" "${c[@]}" -f lavfi -i "sine=frequency=$((300 + n * 100)):sample_rate=44100" -t 3 -c:a pcm_s16be -ac 2 -f aiff "$FX/cd/$n Audio Track.aiff"; done
  python3 - "$FX/cd" <<'PY'
import plistlib, sys
tracks = [{"Point": i + 1, "Start Block": i * 225, "Data": False, "Channels": 2, "Session Number": 1} for i in range(3)]
plist = {"Sessions": [{"First Track": 1, "Last Track": 3, "Leadout Block": 3 * 225, "Session Number": 1, "Track Array": tracks}]}
open(sys.argv[1] + "/.TOC.plist", "wb").write(plistlib.dumps(plist))
PY
  # Playlists that point at the files above (absolute paths): M3U with one missing entry, PLS, XSPF.
  printf '#EXTM3U\n#EXTINF:6,One\n%s\n#EXTINF:6,Two\n%s\n%s\n' "$FX/h264.mp4" "$FX/h264.mkv" "$FX/not-there.mkv" > "$FX/list.m3u"
  printf '[playlist]\nFile1=%s\nTitle1=One\nFile2=%s\nTitle2=Two\nNumberOfEntries=2\nVersion=2\n' "$FX/h264.mp4" "$FX/h264.mkv" > "$FX/list.pls"
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<playlist version="1" xmlns="http://xspf.org/ns/0/"><trackList><track><location>file://%s</location><title>One</title></track><track><location>file://%s</location></track></trackList></playlist>\n' "$FX/h264.mp4" "$FX/h264.mkv" > "$FX/list.xspf"
  ok "$(ls "$FX" | wc -l | tr -d ' ') items: MP4, MKV with SRT and 3 chapters, live TS, HLS ladder, 4 music files, Audio CD folder, 3 playlists"
}
step fixtures

need() { [ -n "$BIN" ] || { skip "build step did not run"; return 1; }; [ -e "$FX/h264.mp4" ] || { skip "fixtures step did not run"; return 1; }; return 0; }

# ---------------------------------------------------------------- playback in both engines
s_engine_native() {
  need || return 77
  capreel native 90 --decode-test "$FX/h264.mp4" 3; timedout && return 1
  # A busy Mac can start slowly (the clock then misses the 1.5 s bar); look again once with a longer run and say so.
  if ! grep -q '^verdict: PASS' "$OUT/native.txt"; then RETRY=" (second try, the first start was slow)"; capreel native 120 --decode-test "$FX/h264.mp4" 8; timedout && return 1; else RETRY=""; fi
  grep -q '^verdict: PASS' "$OUT/native.txt" || { bad "clock did not advance (exit $CAPRC)"; return 1; }
  grep -q 'engine=native' "$OUT/native.txt" || { bad "not the native engine"; return 1; }
  local st; st="$(sed -n 's/^stats: decoder=\([^=]*\) pixfmt.*/\1/p' "$OUT/native.txt" | head -1 | sed 's/ *$//')"
  case "$st" in *hardware*) ;; *) bad "decode not hardware: $st"; return 1 ;; esac
  ok "native engine plays H.264+AAC$RETRY; decode: $st; $(grep '^verdict' "$OUT/native.txt" | sed 's/verdict: PASS //')"
}
step engine-native

s_engine_extended() {
  need || return 77
  capreel extended 90 --decode-test "$FX/h264.mkv" 3; timedout && return 1
  # A busy Mac can start slowly (the clock then misses the 1.5 s bar); look again once with a longer run and say so.
  if ! grep -q '^verdict: PASS' "$OUT/extended.txt"; then RETRY=" (second try, the first start was slow)"; capreel extended 120 --decode-test "$FX/h264.mkv" 8; timedout && return 1; else RETRY=""; fi
  grep -q '^verdict: PASS' "$OUT/extended.txt" || { bad "clock did not advance (exit $CAPRC)"; return 1; }
  grep -q 'engine=extended' "$OUT/extended.txt" || { bad "not the extended engine"; return 1; }
  grep -q '^hardware: yes' "$OUT/extended.txt" || { bad "decode is not hardware"; return 1; }
  local st d; st="$(sed -n 's/^stats: decoder=\([^=]*\) pixfmt.*/\1/p' "$OUT/extended.txt" | head -1 | sed 's/ *$//')"
  d="$(sed -n 's/^stats:.*delivered=\([0-9]*\) dropped=\([0-9]*\).*/delivered \1, dropped \2/p' "$OUT/extended.txt" | head -1)"
  ok "extended engine plays MKV$RETRY; decode: $st; $d"
}
step engine-extended

s_seek() {
  need || return 77
  [ -s "$OUT/native.txt" ] && [ -s "$OUT/extended.txt" ] || { skip "needs the two engine steps in the same run"; return 77; }
  local a b
  a="$(grep '^seek: ' "$OUT/native.txt" | head -1)"; b="$(grep '^seek: ' "$OUT/extended.txt" | head -1)"
  case "$a" in *PASS*) ;; *) bad "native seek: $a"; return 1 ;; esac
  case "$b" in *PASS*) ;; *) bad "extended seek: $b"; return 1 ;; esac
  ok "native: ${a#seek: }; extended: ${b#seek: }; $(grep '^seek timing' "$OUT/extended.txt" | head -1)"
}
step seek

s_hdr_kept() {
  need || return 77
  local f g m="" h
  f="$(fixture hdr10-pq.mkv tools/make-fixtures.sh)"; g="$(fixture hdr10-pq.mp4 tools/make-fixtures.sh)"
  [ -n "$f" ] || { skip "no HDR fixture (tools/make-fixtures.sh needs ffmpeg with x265)"; return 77; }
  capreel hdrmkv 90 --decode-test "$f" 2; timedout && return 1
  h="$(sed -n 's/^hdr: \(HDR10 (PQ)\).*/\1/p' "$OUT/hdrmkv.txt" | head -1)"
  [ -n "$h" ] || { bad "extended engine lost the HDR10 tag: $(grep '^hdr:' "$OUT/hdrmkv.txt" | head -1)"; return 1; }
  grep -q 'MasteringDisplayColorVolume' "$OUT/hdrmkv.txt" && grep -q 'ContentLightLevelInfo' "$OUT/hdrmkv.txt" || { bad "mastering or light-level metadata missing on the displayed frame"; return 1; }
  m="extended: $h with mastering display + light level attached to the displayed frame"
  if [ -n "$g" ]; then
    capreel hdrmp4 90 --decode-test "$g" 2; timedout && return 1
    grep -q '^hdr: HDR10' "$OUT/hdrmp4.txt" || { bad "native engine lost HDR10: $(grep '^hdr:' "$OUT/hdrmp4.txt" | head -1)"; return 1; }
    m="$m; native: $(sed -n 's/^hdr: \(HDR10 (PQ)\).*/\1/p' "$OUT/hdrmp4.txt" | head -1)"
  fi
  local hl; hl="$(fixture hlg.mkv tools/make-fixtures.sh)"
  if [ -n "$hl" ]; then
    capreel hlg 90 --decode-test "$hl" 2; timedout && return 1
    grep -q '^hdr: HLG' "$OUT/hlg.txt" || { bad "HLG tag lost: $(grep '^hdr:' "$OUT/hlg.txt" | head -1)"; return 1; }
    m="$m; HLG kept"
  fi
  ok "$m (the display here is SDR, so the look is not judged)"
}
step hdr-kept

# ---------------------------------------------------------------- subtitles
s_subtitle_text() {
  need || return 77
  capreel srt 30 --subtitle-test "$FX/text.srt"
  grep -q '^cues=2' "$OUT/srt.txt" || { bad "external SRT: $(head -1 "$OUT/srt.txt")"; return 1; }
  capreel mkvinfo 30 --probe "$FX/h264.mkv"
  grep -q 'subtitle: subrip' "$OUT/mkvinfo.txt" || { bad "embedded SRT not listed"; return 1; }
  ok "external SRT: 2 cues; embedded SubRip track listed in the MKV"
}
step subtitle-text

s_subtitle_bitmap() {
  need || return 77
  local f; f="$(fixture bitmap-dvdsub.mkv tools/make-bitmap-subtitle-fixture.sh)"
  [ -n "$f" ] || { skip "no bitmap subtitle fixture"; return 77; }
  capreel bitmap 90 --decode-test "$f" 4; timedout && return 1
  local n; n="$(grep '^t+' "$OUT/bitmap.txt" | tail -1 | sed -n 's/.*subs=\([0-9]*\).*/\1/p')"
  [ "${n:-0}" -ge 1 ] || { bad "no bitmap cue reached the renderer (subs=${n:-?})"; return 1; }
  ok "VobSub track decoded: $n bitmap cue(s) delivered ($(grep '^tracks:' "$OUT/bitmap.txt" | sed 's/.*subtitles=//'))"
}
step subtitle-bitmap

s_captions() {
  need || return 77
  local a b t
  a="$(fixture cc-h264.ts tools/make-caption-fixtures.py)"; b="$(fixture cc-708-only.ts tools/make-caption-fixtures-708.py)"
  [ -n "$a" ] && [ -n "$b" ] || { skip "caption fixtures cannot be made (tools/make-caption-fixtures*.py)"; return 77; }
  capreel cc608 60 --captions "$a"
  grep -q '2 cues' "$OUT/cc608.txt" && grep -q 'HELLO POP ON' "$OUT/cc608.txt" || { bad "CEA-608: $(grep '^read:' "$OUT/cc608.txt")"; return 1; }
  capreel cc708 60 --captions "$b" --channel s1
  local n; n="$(sed -n 's/^read: .* \([0-9]*\) cues.*/\1/p' "$OUT/cc708.txt" | head -1)"
  [ "${n:-0}" -ge 3 ] || { bad "CEA-708 service 1: ${n:-0} cues"; return 1; }
  t="$(fixture cc-teletext-pages.ts tools/make-teletext-fixture.py)"
  [ -n "$t" ] || { skip "no Teletext fixture"; return 77; }
  capreel ttx 60 --teletext-report "$t"
  grep -q '3 cues' "$OUT/ttx.txt" || { bad "Teletext: $(grep '^read:' "$OUT/ttx.txt")"; return 1; }
  ok "CEA-608: 2 cues; CEA-708 service 1: $n cues; Teletext page 888: 3 cues (decoded by Reel's own decoders)"
}
step captions

s_caption_export() {
  need || return 77
  local a; a="$(fixture cc-h264.ts tools/make-caption-fixtures.py)"
  [ -n "$a" ] || { skip "no caption fixture"; return 77; }
  capreel ccexp 60 --export-captions "$a" "$OUT/cc.srt"
  [ -s "$OUT/cc.srt" ] && grep -q 'HELLO POP ON' "$OUT/cc.srt" || { bad "Export Captions wrote nothing usable (exit $CAPRC)"; return 1; }
  ok "captions exported as SubRip: $(grep -c -- '-->' "$OUT/cc.srt") cues, $(wc -c < "$OUT/cc.srt" | tr -d ' ') bytes"
}
step caption-export

s_xct_subtitle2() { xct second-subtitle "SecondSubtitleModelTests|SecondSubtitleLayoutTests" "second subtitle track (model and layout)"; }
step xct-subtitle2

# ---------------------------------------------------------------- audio
s_xct_audio() { xct audio "AudioChoicesTests|AudioStageEngineTests|AudioEffectsEngineTests|AudioEffectsSurroundTests" "audio track switching, equalizer, stereo modes, effects on rendered buffers"; }
step xct-audio

s_audio_stage() {
  need || return 77
  capreel stage 300 --audio-stage-report; timedout && return 1
  grep -q 'equalizer (Rock' "$OUT/stage.txt" || { bad "no equalizer line (exit $CAPRC)"; return 1; }
  local eq; eq="$(grep 'equalizer (Rock' "$OUT/stage.txt" | head -1 | sed 's/  */ /g')"
  ok "CPU cost per stage measured; $eq (debug build)"
}
step audio-stage

s_passthrough() {
  need || return 77
  capreel pass 60 --audio-passthrough-report
  grep -q '^System decoders' "$OUT/pass.txt" || { bad "no report (exit $CAPRC)"; return 1; }
  ok "$(grep '^System decoders' "$OUT/pass.txt" | sed 's/^System decoders (AudioToolbox kAudioFormatProperty_DecodeFormatIDs): //'); not heard through a receiver"
}
step passthrough

s_music() {
  need || return 77
  capreel music 120 --music-formats "$FX/music"
  grep -q '^4 files, 0 with issues' "$OUT/music.txt" || { bad "$(tail -2 "$OUT/music.txt" | tr '\n' ' ')"; return 1; }
  ok "4 files (MP3, FLAC, AAC, WAV) decode to the exact length and seeks match a straight decode; gapless and crossfade are unit-tested only, not heard"
}
step music

# ---------------------------------------------------------------- playlists, library, media info
s_playlist() {
  need || return 77
  capreel m3u 30 --playlist-test "$FX/list.m3u"
  grep -q '^entries=3 playable=3 missing=1' "$OUT/m3u.txt" || { bad "M3U: $(head -1 "$OUT/m3u.txt")"; return 1; }
  capreel pls 30 --playlist-test "$FX/list.pls"; grep -q '^entries=2 playable=2' "$OUT/pls.txt" || { bad "PLS: $(head -1 "$OUT/pls.txt")"; return 1; }
  capreel xspf 30 --playlist-test "$FX/list.xspf"; grep -q '^entries=2 playable=2' "$OUT/xspf.txt" || { bad "XSPF: $(head -1 "$OUT/xspf.txt")"; return 1; }
  ok "M3U (3 entries, 1 missing flagged), PLS (2) and XSPF (2) read"
}
step playlist

s_xct_playlist() { xct playlist "PlaylistFileTests|PlaylistToolsTests|StopAfterCurrentPlaybackTests|PlaylistTests" "playlist files, sort, search, stop after current, queue"; }
step xct-playlist

s_xct_library() { xct library "LibraryScannerTests|LibraryModelTests|LibraryStorageTests|LibraryOrderingTests" "Library scan of generated folders, smart folders, offline folders, storage"; }
step xct-library

s_media_info() {
  need || return 77
  capreel info 60 --info-report "$FX/h264.mkv" --json; timedout && return 1
  local r; r="$(python3 -I - "$OUT/info.txt" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
s = d.get("streams", [])
print("%d streams (%s), %d chapters, container %s" % (len(s), "/".join(sorted({str(x.get("type") or x.get("kind")) for x in s})), len(d.get("chapters", [])), d.get("file", {}).get("container", "?")))
PY
)" || { bad "JSON did not parse"; return 1; }
  ok "Media Info JSON parses: $r"
}
step media-info

# ---------------------------------------------------------------- convert, clip, gif, extract audio
s_convert_hevc() {
  need || return 77
  capreel conv 180 --convert "$FX/h264.mkv" --preset apple-hevc --out "$OUT/hevc.mp4"; timedout && return 1
  grep -q '^verify: PASS' "$OUT/conv.txt" || { bad "conversion did not verify (exit $CAPRC)"; return 1; }
  local codec; codec="$("$FP" -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 "$OUT/hevc.mp4" 2>/dev/null)"
  [ "$codec" = "hevc" ] || { bad "output video is $codec"; return 1; }
  local he; he="$(grep '^hardware encode:' "$OUT/conv.txt" | sed 's/hardware encode: //')"
  ok "H.264 -> HEVC, hardware encode: $he, $(grep '^result:' "$OUT/conv.txt" | sed 's/result: //'); verification PASS ($(grep -c '^  ok ' "$OUT/conv.txt") checks)"
}
step convert-hevc

s_export_clip() {
  need || return 77
  capreel clip 120 --convert "$FX/h264.mkv" --preset keep --from 1 --to 3 --container mkv --out "$OUT/clip.mkv"; timedout && return 1
  [ -s "$OUT/clip.mkv" ] || { bad "no clip written (exit $CAPRC)"; return 1; }
  local d; d="$("$FP" -v error -show_entries format=duration -of csv=p=0 "$OUT/clip.mkv")"
  perl -e 'exit(($ARGV[0] >= 1.5 && $ARGV[0] <= 3.6) ? 0 : 1)' "$d" || { bad "clip is $d s long, expected about 2"; return 1; }
  ok "A-B clip 1 s to 3 s copied without re-encoding: $(printf "%.1f" "$d") s, $(wc -c < "$OUT/clip.mkv" | tr -d ' ') bytes"
}
step export-clip

s_gif() {
  need || return 77
  capreel gif 120 --export-gif "$FX/h264.mkv" --out "$OUT/a.gif" --from 1 --to 3; timedout && return 1
  grep -q '^reopened: ' "$OUT/gif.txt" || { bad "GIF did not reopen (exit $CAPRC)"; return 1; }
  ok "animated GIF: $(grep '^reopened:' "$OUT/gif.txt" | sed 's/reopened: //'), $(wc -c < "$OUT/a.gif" | tr -d ' ') bytes; $(grep '^speed:' "$OUT/gif.txt" | sed 's/speed: //')"
}
step gif

s_extract_audio() {
  need || return 77
  capreel xa 120 --convert "$FX/h264.mkv" --preset flac --out "$OUT/a.flac"; timedout && return 1
  [ -s "$OUT/a.flac" ] || { bad "no audio file (exit $CAPRC)"; return 1; }
  local v c; v="$("$FP" -v error -select_streams v -show_entries stream=codec_type -of csv=p=0 "$OUT/a.flac")"; c="$("$FP" -v error -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 "$OUT/a.flac")"
  [ -z "$v" ] && [ "$c" = "flac" ] || { bad "streams: video='$v' audio=$c"; return 1; }
  ok "sound extracted to FLAC, no video stream, $(wc -c < "$OUT/a.flac" | tr -d ' ') bytes"
}
step extract-audio

# ---------------------------------------------------------------- loopback streams
stub() { # stub NAME args… → starts smoke-stub.py, sets STUBPORT
  python3 -I "$ROOT/tools/smoke-stub.py" "$@" --lifetime 240 >"$OUT/stub-$$.txt" 2>&1 &
  local p=$!; STUBPIDS="$STUBPIDS $p"; STUBPID=$p; STUBPORT=""
  local i=0; while [ $i -lt 40 ] && [ -z "$STUBPORT" ]; do STUBPORT="$(sed -n 's/^PORT //p' "$OUT/stub-$$.txt")"; [ -n "$STUBPORT" ] || sleep 0.25; i=$((i + 1)); done
  [ -n "$STUBPORT" ]
}

s_record() {
  need || return 77
  STUB_SECONDS=8 stub live "$FX/live.ts" || { bad "stub did not start"; return 1; }
  capreel rec 90 --record "http://127.0.0.1:$STUBPORT/live.ts" --out "$OUT/rec" --for 5; kill "$STUBPID" 2>/dev/null
  timedout && return 1
  local f; f="$OUT/rec/Recording.ts"
  [ -s "$f" ] || { bad "nothing recorded (exit $CAPRC)"; return 1; }
  local d; d="$("$FP" -v error -show_entries format=duration -of csv=p=0 "$f" 2>/dev/null)"
  perl -e 'exit(($ARGV[0] >= 3.0) ? 0 : 1)' "${d:-0}" || { bad "recording is only ${d:-?} s"; return 1; }
  ok "recorded a loopback live stream: $(wc -c < "$f" | tr -d ' ') bytes, $(printf "%.1f" "$d") s, $(grep '^stopped:' "$OUT/rec.txt" | sed 's/stopped: //')"
}
step record

s_live_rewind() {
  need || return 77
  STUB_SECONDS=8 stub live "$FX/live.ts" || { bad "stub did not start"; return 1; }
  capreel shift 90 --shift-report "http://127.0.0.1:$STUBPORT/live.ts" --seconds 5; kill "$STUBPID" 2>/dev/null
  timedout && return 1
  grep -q '^result: OK' "$OUT/shift.txt" || { bad "rewind report failed (exit $CAPRC)"; return 1; }
  grep -q '^folder after close: removed' "$OUT/shift.txt" || { bad "rewind folder was not removed"; return 1; }
  ok "live rewind buffer: $(grep '^after 5 s' "$OUT/shift.txt" | sed 's/^after 5 s: //; s/ · keeps up.*//'); went back, returned to live; private folder removed"
}
step live-rewind

s_hls() {
  need || return 77
  stub static "$FX/hls" || { bad "stub did not start"; return 1; }
  capreel hls 90 --network-report "http://127.0.0.1:$STUBPORT/master.m3u8" --seconds 3; kill "$STUBPID" 2>/dev/null
  timedout && return 1
  grep -q '^opened in .*hls · 2 video' "$OUT/hls.txt" || { bad "HLS ladder not opened: $(grep -E '^(opened|failed)' "$OUT/hls.txt" | head -1)"; return 1; }
  ok "HLS master playlist from loopback opened by FFmpeg: $(grep '^opened in' "$OUT/hls.txt" | sed 's/^opened in //'); Quality switching is in the xct-hls step"
}
step hls

s_xct_hls() { xct hls "HLSVariantTests" "HLS best-quality default, Quality menu switch keeps the place, audio renditions (loopback server)"; }
step xct-hls

s_stream_network() {
  need || return 77
  capreel strm 120 --stream-test "$FX/h264.mp4" --seconds 4; timedout && return 1
  local port; port="$(sed -n 's/^listening on 127.0.0.1:\([0-9]*\).*/\1/p' "$OUT/strm.txt" | head -1)"
  [ -n "$port" ] || { bad "no listener line (exit $CAPRC)"; return 1; }
  grep -q ' segments' "$OUT/strm.txt" || { bad "no segments served"; return 1; }
  if nc -z -w 1 127.0.0.1 "$port" 2>/dev/null; then bad "port $port still open after the stream stopped"; return 1; fi
  ok "Stream to Network on 127.0.0.1:$port served $(grep -o '[0-9]* segments' "$OUT/strm.txt" | head -1) ($(grep -o '[0-9.]*× real time' "$OUT/strm.txt" | head -1)); port closed after stop"
}
step stream-network

s_xct_dlna_cast() { xct dlna-cast "DLNATests|CastTests|CastQueueTests" "DLNA TV and Chromecast against loopback stubs (no real device)"; }
step xct-dlna-cast

# ---------------------------------------------------------------- discs
s_dvd() {
  need || return 77
  local d; d="$(fixture disc/dvd-basic tools/make-disc-fixtures.py)"
  [ -n "$d" ] || { skip "no disc fixtures (tools/make-disc-fixtures.py needs hdiutil)"; return 77; }
  capreel dvd 90 --disc-info "$d"
  grep -q '^disc: DVD' "$OUT/dvd.txt" && grep -q 'Title 1' "$OUT/dvd.txt" || { bad "folder: $(grep -E '^(disc|failed)' "$OUT/dvd.txt" | head -1)"; return 1; }
  capreel iso 90 --disc-info "${d}.iso"; grep -q '^disc: DVD' "$OUT/iso.txt" || { bad "ISO: $(head -1 "$OUT/iso.txt")"; return 1; }
  capreel bd 90 --disc-info "$(dirname "$d")/bluray-basic"; grep -q '^disc: Blu-ray' "$OUT/bd.txt" || { bad "Blu-ray folder: $(head -1 "$OUT/bd.txt")"; return 1; }
  capreel prot 90 --disc-info "$(dirname "$d")/dvd-protected"; grep -q 'copy-protected' "$OUT/prot.txt" || { bad "scrambled disc was not refused"; return 1; }
  ok "DVD folder and ISO (titles, chapters, 'protection: none found'), Blu-ray folder read; a scrambled DVD is refused in plain words"
}
step dvd

s_audio_cd() {
  need || return 77
  capreel cd 90 --disc-report "$FX/cd"
  grep -q '^disc: Audio CD' "$OUT/cd.txt" && grep -q '^tracks: 3' "$OUT/cd.txt" || { bad "$(head -2 "$OUT/cd.txt" | tr '\n' ' ')"; return 1; }
  ok "Audio CD folder read as an album: 3 tracks, $(grep '^titles from:' "$OUT/cd.txt" | sed 's/titles from: //')"
}
step audio-cd

s_xct_vcd() { xct vcd "VideoCDTests|OpticalMediaTests" "Video CD and Super Video CD from generated sector images, damaged sectors, Audio CD"; }
step xct-vcd

# ---------------------------------------------------------------- special video
s_projection() {
  need || return 77
  local f; f="$(fixture proj-equirect360-plain.mp4 python3 tools/make-projection-fixtures.py)"
  [ -n "$f" ] || { skip "no projection fixture (tools/make-projection-fixtures.py)"; return 77; }
  capreel proj 120 --projection-test "$f"; timedout && return 1
  grep -q '^drawing as: 360' "$OUT/proj.txt" || { bad "not drawn as 360: $(grep '^drawing' "$OUT/proj.txt")"; return 1; }
  local n; n="$(grep -c '^  looking ' "$OUT/proj.txt")"
  [ "$n" = "6" ] || { bad "only $n view directions rendered"; return 1; }
  local u; u="$(grep '^  looking ' "$OUT/proj.txt" | sed 's/ · GPU.*//; s/.*middle pixel//' | sort -u | wc -l | tr -d ' ')"
  [ "$u" -ge 5 ] || { bad "views look alike ($u distinct colors)"; return 1; }
  ok "360 degree projection rendered on the GPU in 6 view directions ($u distinct middle-pixel colors, correct faces)"
}
step projection

s_spatial() {
  need || return 77
  local f; f="$(fixture spatial-mvhevc.mov swift tools/make-spatial-fixture.swift)"
  [ -n "$f" ] || { skip "no spatial fixture (tools/make-spatial-fixture.swift)"; return 77; }
  capreel spatial 180 --spatial-report "$f"; timedout && return 1
  grep -q '^detected: two views' "$OUT/spatial.txt" || { bad "not detected as two views: $(grep '^detected' "$OUT/spatial.txt")"; return 1; }
  grep -q 'Right Eye .*left and right decoded by the system' "$OUT/spatial.txt" || { bad "right eye not decoded"; return 1; }
  ok "MV-HEVC detected; $(grep -c 'left and right decoded' "$OUT/spatial.txt") view modes decode both eyes through the system decoder; left eye alone does not decode the right"
}
step spatial

# ---------------------------------------------------------------- automation and options
s_launch_options() {
  need || return 77
  capreel plan 30 --launch-plan --start-time 30 --volume 50 --mute --subtitle-track 2 "$FX/h264.mp4"
  grep -q '^start-time=30' "$OUT/plan.txt" && grep -q '^volume=50%' "$OUT/plan.txt" && grep -q '^mute=yes' "$OUT/plan.txt" || { bad "plan: $(tr '\n' ' ' < "$OUT/plan.txt")"; return 1; }
  capreel planbad 30 --launch-plan --bogus x.mkv
  [ "$CAPRC" = "2" ] && grep -q 'Unknown option' "$OUT/planbad.txt" || { bad "unknown option exit $CAPRC"; return 1; }
  ok "command-line options parsed (start time, volume, mute, subtitle track); an unknown option prints one sentence and exits 2"
}
step launch-options

s_link_refusal() {
  need || return 77
  capreel ctl 60 --control-report
  grep -q 'javascript  *refused  *refused' "$OUT/ctl.txt" || { bad "javascript row: $(grep javascript "$OUT/ctl.txt")"; return 1; }
  grep -q 'media file elsewhere  *open  *refused' "$OUT/ctl.txt" || { bad "link to a file outside Movies was not refused"; return 1; }
  grep -q 'ftp address  *open  *refused' "$OUT/ctl.txt" || { bad "ftp link not refused"; return 1; }
  grep -q 'address with a login  *open  *refused' "$OUT/ctl.txt" || { bad "link with a login not refused"; return 1; }
  grep -q 'unknown action  *refused' "$OUT/ctl.txt" || { bad "unknown link action not refused"; return 1; }
  ok "reel:// links refuse javascript, files outside Movies, ftp, logins in the address, unknown actions, system and text files; Shortcuts: $(grep -o '[0-9]* actions' "$OUT/ctl.txt" | head -1), AppleScript: $(grep -o '[0-9]* commands' "$OUT/ctl.txt" | head -1)"
}
step link-refusal

s_xct_links() { xct links "ReelLinkTests|ScriptCommandTests|ScriptingDictionaryTests|SystemIntegrationTests|LaunchParserTests|LaunchSessionTests" "reel:// parsing and refusals, AppleScript commands, Services, launch options, inside the app"; }
step xct-links

s_shortcuts() {
  need || return 77
  capreel menus 60 --menus; capreel keys 60 --shortcuts
  local m k dups
  m="$(wc -l < "$OUT/menus.txt" | tr -d ' ')"; k="$(wc -l < "$OUT/keys.txt" | tr -d ' ')"
  [ "$m" -gt 250 ] && [ "$k" -gt 80 ] || { bad "menus $m lines, shortcuts $k lines"; return 1; }
  dups="$(awk -F'\t' '$2 != "-" {print $2}' "$OUT/menus.txt" | sort | uniq -d | tr '\n' ' ')"
  [ -z "$dups" ] || { bad "the same key on two menu items: $dups"; return 1; }
  local dupitems; dupitems="$(cut -f1 "$OUT/menus.txt" | sort | uniq -d | tr '\n' ';')"
  [ -z "$dupitems" ] || { bad "duplicate menu item: $dupitems"; return 1; }
  ok "$m menu items and $k shortcut rows; no key used twice, no duplicate item"
}
step shortcuts

s_a11y_dump() {
  need || return 77
  [ "${REEL_ACCESSIBILITY_TESTS:-0}" = "1" ] || { skip "accessibility is not a requirement; set REEL_ACCESSIBILITY_TESTS=1 to run the dump"; return 77; }
  if ioreg -n Root -d1 2>/dev/null | grep -q 'CGSSessionScreenIsLocked.*Yes'; then skip "the screen is locked; the accessibility tree needs an unlocked session"; return 77; fi
  # The caption, Teletext, song and 360 scenes look for their fixtures beside the file given, so give it one from Fixtures/.
  local f; f="$(fixture pattern-h264-aac.mp4 tools/make-fixtures.sh)"; [ -n "$f" ] || f="$FX/h264.mp4"
  capreel ax 400 --accessibility-dump "$f"; timedout && return 1
  local line; line="$(grep '^accessibility dump:' "$OUT/ax.txt")"
  [ -n "$line" ] || { bad "no summary line (exit $CAPRC)"; return 1; }
  local all sys
  all="$(grep -c '^!! ' "$OUT/ax.txt" || true)"
  # While a Messages sign-in code is waiting, macOS adds its own AutoFill popup ("Fill code ... From Messages") to a focused text field; that window is the
  # system's, not Reel's, and its image is named "message". Those findings are counted apart; any other finding fails the step.
  sys="$(grep -c '^!! label looks like a symbol name: AXImage "message"' "$OUT/ax.txt" || true)"
  if [ "${all:-0}" -ne "${sys:-0}" ]; then bad "$line"; return 1; fi
  case "$line" in
    *" 0 findings") ok "$line" ;;
    *) ok "$line, all $sys from the system's own Messages AutoFill popup (not Reel)" ;;
  esac
}
step a11y-dump

# ---------------------------------------------------------------- soak and litter
s_stress() {
  need || return 77
  capreel stress 180 --stress "$FX/h264.mkv" "$FX/h264.mp4" --seconds 12 --seed 7; timedout && return 1
  [ "$CAPRC" = "0" ] || { bad "soak failed (exit $CAPRC)"; return 1; }
  ok "12 s random-action soak on one MKV and one MP4 passed: $(tail -1 "$OUT/stress.txt" | cut -c1-110)"
}
step stress

s_litter() {
  local after left
  sleep 2; after="$(count_prefs)"
  [ "$after" = "$PREFS_BEFORE" ] || { bad "preference domains grew from $PREFS_BEFORE to $after"; return 1; }
  left="$(ls "$TMPDIR" 2>/dev/null | grep -c -E '^reel-' || true)"
  ok "no new preference files ($after before and after); $left leftover reel-* items in the private temp folder (removed with it)"
}
step litter

# ---------------------------------------------------------------- XCTest groups
XCT_BUILT=0
xct() { # xct NAME REGEX DESCRIPTION
  local name="$1" re="$2" what="$3"
  [ -x "$ROOT/test.sh" ] || { skip "no test.sh"; return 77; }
  local log="$OUT/xct-$name.txt" skips="$OUT/xct-$name.skips"
  : > "$skips"
  REEL_SKIP_LOG="$skips" REEL_TEST_WORKERS=1 tmo 1500 nice -n 15 "$ROOT/test.sh" --filter "$re" >"$log" 2>"$OUT/xct-$name.err"; CAPRC=$?
  LAST="$(tail -10 "$log")"
  [ "$CAPRC" = "142" ] && { bad "timed out"; return 1; }
  local n; n="$(sed -n 's/^Executed \([0-9]*\) tests.*/\1/p' "$log" | tail -1)"
  [ "$CAPRC" = "0" ] || { bad "tests failed (exit $CAPRC)"; return 1; }
  [ "${n:-0}" -gt 0 ] || { bad "the filter matched no tests"; return 1; }
  local sk; sk="$(sort -u "$skips" | grep -c . || true)"
  if [ "${sk:-0}" -ge "$n" ]; then skip "all $n tests skipped: $(sort -u "$skips" | head -1 | cut -f3)"; return 77; fi
  if [ "${sk:-0}" -gt 0 ]; then ok "$n XCTests pass, $sk skipped ($(sort -u "$skips" | head -1 | cut -f2,3 | tr '\t' ' ' | cut -c1-110)): $what"; else ok "$n XCTests pass: $what"; fi
}

# ---------------------------------------------------------------- go
if [ "$LIST" = "1" ]; then for s in $STEPS; do echo "$s"; done; exit 0; fi
echo "Reel smoke: $(date '+%Y-%m-%d %H:%M') · private folder $WORK · screen $(ioreg -n Root -d1 2>/dev/null | grep -q 'CGSSessionScreenIsLocked.*Yes' && echo locked || echo unlocked)"
run_steps
if [ "$FAILED" -gt 0 ]; then echo "SMOKE FAIL $FAILED of $TOTAL steps ($SKIPPED skipped)"; exit 1; fi
echo "SMOKE PASS $PASSED/$TOTAL ($SKIPPED skipped)"
exit 0
