#!/bin/bash
# Generates small sample files covering the formats Reel must play, into Fixtures/.
# Uses the Homebrew ffmpeg CLI (synthetic test pattern + tone), so nothing is downloaded.
set -euo pipefail
cd "$(dirname "$0")/.."
FF="${FFMPEG:-/opt/homebrew/bin/ffmpeg}"
OUT="Fixtures"
mkdir -p "$OUT"
DUR="${1:-6}"
V="-f lavfi -i testsrc2=size=1280x720:rate=30 -f lavfi -i sine=frequency=440:sample_rate=48000"
# -t goes right before each output: as an input option it would only cap that one input.
T="-t $DUR"
common=(-hide_banner -loglevel error -y)

cat > "$OUT/pattern.srt" <<SRT
1
00:00:00,500 --> 00:00:02,500
Reel plays <i>everything</i>.

2
00:00:03,000 --> 00:00:05,500
Second line
across two rows.
SRT

# MKV: H.264 + AAC + embedded SRT, chapters, language tags.
cat > "$OUT/chapters.txt" <<META
;FFMETADATA1
title=Reel Test Pattern
[CHAPTER]
TIMEBASE=1/1000
START=0
END=2000
title=Opening
[CHAPTER]
TIMEBASE=1/1000
START=2000
END=4000
title=Middle
[CHAPTER]
TIMEBASE=1/1000
START=4000
END=6000
title=Ending
META
$FF "${common[@]}" $V -i "$OUT/pattern.srt" -i "$OUT/chapters.txt" -map 0:v -map 1:a -map 2:s -map_metadata 3 \
  -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac -b:a 128k -c:s srt \
  -metadata:s:a:0 language=eng -metadata:s:s:0 language=eng -metadata:s:s:0 title="English" $T "$OUT/pattern-h264-aac.mkv"
# MKV: HEVC 10-bit + AC-3 5.1 + second audio track (Vorbis) — surround, HDR-ish bit depth, codec CoreAudio lacks.
$FF "${common[@]}" $V -f lavfi -i "sine=frequency=660:sample_rate=48000" -map 0:v -map 1:a -map 2:a \
  -c:v libx265 -preset ultrafast -pix_fmt yuv420p10le -x265-params log-level=none -c:a:0 ac3 -ac:a:0 6 -c:a:1 vorbis -strict -2 -ac:a:1 2 \
  -metadata:s:a:0 language=eng -metadata:s:a:0 title="Surround" -metadata:s:a:1 language=deu -metadata:s:a:1 title="Vorbis" $T "$OUT/pattern-hevc10-ac3-vorbis.mkv"
# MP4: H.264 + AAC (native engine).
$FF "${common[@]}" $V -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac -movflags +faststart $T "$OUT/pattern-h264-aac.mp4"
# MP4: HEVC + AAC (native engine, hardware).
$FF "${common[@]}" $V -c:v libx265 -preset ultrafast -pix_fmt yuv420p -x265-params log-level=none -tag:v hvc1 -c:a aac $T "$OUT/pattern-hevc-aac.mp4"
# AVI: MPEG-4 Part 2 (Xvid-style) + MP3 — software decode path.
$FF "${common[@]}" $V -c:v mpeg4 -vtag xvid -q:v 4 -c:a libmp3lame -b:a 128k $T "$OUT/pattern-xvid-mp3.avi"
# WebM: VP9 + Opus.
$FF "${common[@]}" $V -c:v libvpx-vp9 -deadline realtime -cpu-used 8 -b:v 1M -c:a libopus $T "$OUT/pattern-vp9-opus.webm"
# MPEG-TS: MPEG-2 video + MP2 audio.
$FF "${common[@]}" $V -c:v mpeg2video -q:v 4 -c:a mp2 -f mpegts $T "$OUT/pattern-mpeg2-mp2.ts"
# WMV: WMV2 + WMA2.
$FF "${common[@]}" $V -c:v wmv2 -q:v 4 -c:a wmav2 $T "$OUT/pattern-wmv2-wma.wmv"
# FLV: FLV1 (Sorenson) + MP3.
$FF "${common[@]}" $V -c:v flv1 -q:v 4 -c:a libmp3lame -ar 44100 $T "$OUT/pattern-flv1-mp3.flv"
# AV1 in MKV (dav1d / VideoToolbox AV1).
$FF "${common[@]}" $V -c:v libsvtav1 -preset 12 -crf 40 -c:a libopus $T "$OUT/pattern-av1-opus.mkv"
# Audio only: FLAC and DTS.
$FF "${common[@]}" -f lavfi -i "sine=frequency=440:sample_rate=44100" -c:a flac -metadata title="Sine 440" $T "$OUT/tone.flac"
$FF "${common[@]}" -f lavfi -i "sine=frequency=440:sample_rate=48000" -c:a dca -strict -2 -ac 2 $T "$OUT/tone.dts" 2>/dev/null || true
# MOV with ProRes (native engine).
$FF "${common[@]}" $V -c:v prores_ks -profile:v 0 -c:a pcm_s16le $T "$OUT/pattern-prores.mov"
# --- HDR ---------------------------------------------------------------------
# Real PQ / HLG signals: linearize the BT.709 pattern, rotate to BT.2020 primaries, apply the
# transfer curve (SDR white at 203 nits for PQ, 75 % signal for HLG), encode 10-bit. The
# `colorspace` filter cannot write PQ/HLG, hence the lutrgb math.
LIN="pow(val/65535,2.4)*65535"
PQ="65535*pow((0.8359375+18.8515625*pow(val/65535*0.0203,0.1593017578125))/(1+18.6875*pow(val/65535*0.0203,0.1593017578125)),78.84375)"
HLG="65535*if(lte(val/65535*0.265,1/12),sqrt(3*val/65535*0.265),0.17883277*log(12*val/65535*0.265-0.28466892)+0.55991073)"
MIX="colorchannelmixer=rr=0.6274:rg=0.3293:rb=0.0433:gr=0.0691:gg=0.9195:gb=0.0114:br=0.0164:bg=0.0880:bb=0.8956"
TO2020="format=gbrp16le,lutrgb=r='$LIN':g='$LIN':b='$LIN',$MIX"
CHAIN_PQ="$TO2020,lutrgb=r='$PQ':g='$PQ':b='$PQ',scale=out_color_matrix=bt2020nc:out_range=tv,format=yuv420p10le"
CHAIN_HLG="$TO2020,lutrgb=r='$HLG':g='$HLG':b='$HLG',scale=out_color_matrix=bt2020nc:out_range=tv,format=yuv420p10le"
MD='master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400'
X265_PQ="log-level=none:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:$MD:hdr10=1:repeat-headers=1"
X265_HLG="log-level=none:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc:repeat-headers=1"
# HDR10 in MP4 (native engine; colr box) and MKV (extended; tags only in the SPS, none in the container).
$FF "${common[@]}" $V -vf "$CHAIN_PQ" -c:v libx265 -preset ultrafast -pix_fmt yuv420p10le -x265-params "$X265_PQ" \
  -color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc -color_range tv -tag:v hvc1 -c:a aac $T "$OUT/hdr10-pq.mp4"
$FF "${common[@]}" $V -vf "$CHAIN_PQ" -c:v libx265 -preset ultrafast -pix_fmt yuv420p10le -x265-params "$X265_PQ" \
  -color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc -color_range tv -c:a aac $T "$OUT/hdr10-pq.mkv"
# Same stream with Matroska Colour elements (remuxed from the MP4, whose colr box carries the tags).
$FF "${common[@]}" -i "$OUT/hdr10-pq.mp4" -c copy "$OUT/hdr10-tagged.mkv"
# HLG.
$FF "${common[@]}" $V -vf "$CHAIN_HLG" -c:v libx265 -preset ultrafast -pix_fmt yuv420p10le -x265-params "$X265_HLG" \
  -color_primaries bt2020 -color_trc arib-std-b67 -colorspace bt2020nc -color_range tv -c:a aac $T "$OUT/hlg.mkv"
# VP9 profile 2 (YouTube-style HDR WebM): VP9 has no transfer field, so the container tags are all there is.
$FF "${common[@]}" -i "$OUT/hdr10-pq.mp4" -c:v libvpx-vp9 -profile:v 2 -pix_fmt yuv420p10le -deadline realtime -cpu-used 8 -b:v 2M \
  -c:a libopus $T "$OUT/hdr10-vp9.webm"
# MKV with a bitmap (DVD) subtitle track is skipped: ffmpeg cannot encode dvdsub without a source.
rm -f "$OUT/chapters.txt"
ls -lh "$OUT"
