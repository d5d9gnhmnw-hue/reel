#!/bin/bash
# Prints the folder of the FFmpeg that Reel is built and tested with: FFMPEG_PREFIX, or Reel's own build in Vendor/ffmpeg, or Homebrew's.
# build-app.sh and test.sh both ask here, so that the tests run with the libraries the app gets.
#   tools/ffmpeg/prefix.sh --recipe   prints the checksum of the recipe (what is built, how, and with which patches); build.sh leaves it with its result
set -euo pipefail
cd "$(dirname "$0")/../.."
recipe() { cat tools/ffmpeg/SOURCE tools/ffmpeg/build.sh tools/ffmpeg/pkg-config tools/ffmpeg/*.patch | shasum -a 256 | awk '{print $1}'; }
if [ "${1:-}" = "--recipe" ]; then recipe; exit 0; fi
if [ -n "${FFMPEG_PREFIX:-}" ]; then echo "$FFMPEG_PREFIX"; exit 0; fi
if [ ! -d Vendor/ffmpeg ]; then echo /opt/homebrew/opt/ffmpeg; exit 0; fi
# An app made with an older patch than the one that is published with it would come without its source.
if [ "$(cat Vendor/ffmpeg/RECIPE 2>/dev/null || true)" != "$(recipe)" ]; then
  echo "error: Vendor/ffmpeg was not built from what is in tools/ffmpeg now; run tools/ffmpeg/build.sh" >&2; exit 1
fi
echo "$PWD/Vendor/ffmpeg"
