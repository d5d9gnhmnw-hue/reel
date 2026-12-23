#!/bin/bash
# Builds one short music file in every audio format the Homebrew ffmpeg can encode, plus header-valid samples of the
# formats it cannot (DSF and AMR are written by tools/make-music-extras.py), into the folder given as $1.
# Each file is 3.0 s of a two-tone chord so duration, seek landing and sample counts can be checked exactly.
# Usage: tools/make-music-fixtures.sh DIR
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
DIR="${1:?usage: make-music-fixtures.sh DIR}"
FF="${FFMPEG:-/opt/homebrew/bin/ffmpeg}"
mkdir -p "$DIR"
cd "$DIR" || exit 1
make() { # name, input-rate, then encoder args
  local out="$1" rate="$2"; shift 2
  "$FF" -hide_banner -loglevel error -y -f lavfi -i "aevalsrc=0.3*sin(2*PI*440*t)+0.2*sin(2*PI*660*t)|0.3*sin(2*PI*440*t)+0.2*sin(2*PI*880*t):s=$rate:d=3.0" "$@" "$out" || echo "FAILED $out"
}
make mp3-cbr.mp3 44100 -c:a libmp3lame -b:a 192k -metadata title="Chord" -metadata artist="Test Artist" -metadata album="Test Album" -metadata track="3/9" -metadata date=2024
make mp3-vbr.mp3 44100 -c:a libmp3lame -q:a 2
make aac.m4a 44100 -c:a aac -b:a 160k
make aac-adts.aac 44100 -c:a aac -b:a 160k
make alac-16.m4a 44100 -c:a alac -sample_fmt s16p
make alac-24.m4a 96000 -c:a alac -sample_fmt s32p
make flac-16-44.flac 44100 -c:a flac -sample_fmt s16
make flac-24-96.flac 96000 -c:a flac -sample_fmt s32 -bits_per_raw_sample 24
make flac-24-192.flac 192000 -c:a flac -sample_fmt s32 -bits_per_raw_sample 24
make flac-51.flac 48000 -af "pan=5.1|FL=c0|FR=c1|FC=0.5*c0+0.5*c1|LFE=0.2*c0|BL=0.3*c0|BR=0.3*c1" -c:a flac -sample_fmt s32 -bits_per_raw_sample 24
make opus.opus 48000 -c:a libopus -b:a 128k
make opus-in-ogg.ogg 48000 -c:a libopus -b:a 128k
make vorbis.ogg 44100 -strict -2 -c:a vorbis -b:a 160k
make wav-16.wav 44100 -c:a pcm_s16le
make wav-24.wav 96000 -c:a pcm_s24le
make wav-32.wav 48000 -c:a pcm_s32le
make wav-f32.wav 48000 -c:a pcm_f32le
make wav-f64.wav 48000 -c:a pcm_f64le
make wav-51.wav 48000 -af "pan=5.1|FL=c0|FR=c1|FC=0.5*c0+0.5*c1|LFE=0.2*c0|BL=0.3*c0|BR=0.3*c1" -c:a pcm_s24le
make aiff-16.aiff 44100 -c:a pcm_s16be
make aiff-24.aiff 96000 -c:a pcm_s24be
make caf-16.caf 44100 -c:a pcm_s16le
make caf-f32.caf 48000 -c:a pcm_f32le
make w64-24.w64 48000 -c:a pcm_s24le
make wavpack-16.wv 44100 -c:a wavpack -sample_fmt s16p
make wavpack-24.wv 96000 -c:a wavpack -sample_fmt s32p
make tta.tta 44100 -c:a tta -sample_fmt s16
make ac3.ac3 48000 -c:a ac3 -b:a 384k
make eac3.eac3 48000 -c:a eac3 -b:a 384k
make dts.dts 48000 -strict -2 -c:a dca -b:a 768k
make truehd.thd 48000 -strict -2 -c:a truehd
make mlp.mlp 48000 -strict -2 -c:a mlp
make wma.wma 44100 -c:a wmav2 -b:a 128k
make mp2.mp2 44100 -c:a mp2 -b:a 192k
make mka-flac.mka 44100 -c:a flac
make au.au 44100 -c:a pcm_s16be
make adpcm.wav 44100 -c:a adpcm_ima_wav
python3 "$HERE/make-music-extras.py" "$DIR"
ls -1 "$DIR" | wc -l | tr -d ' ' | sed 's/$/ files/'
