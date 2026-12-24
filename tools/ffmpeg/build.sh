#!/bin/bash
# Builds Reel's own FFmpeg into Vendor/ffmpeg: the release named in SOURCE plus the patches in this folder, with the options Homebrew uses
# (no player, OpenSSL 4 instead of 3). Takes about a minute. Without Vendor/ffmpeg, Reel is built with Homebrew's ffmpeg.
#   tools/ffmpeg/build.sh             takes the archive from dist/libraries (or REEL_FFMPEG_ARCHIVE); downloads nothing
#   tools/ffmpeg/build.sh --download  fetches the archive from ffmpeg.org when it is not there
# Needs the Homebrew packages openssl@4 dav1d lame libvmaf libvpx opus svt-av1 x264 x265 xz.
set -euo pipefail
cd "$(dirname "$0")/../.."
ROOT="$PWD"; HERE="$ROOT/tools/ffmpeg"; H="${HOMEBREW_PREFIX:-/opt/homebrew}/opt"
URL="$(sed -n 's/^  url "\(.*\)"$/\1/p' "$HERE/SOURCE")"; SUM="$(sed -n 's/^  sha256 "\(.*\)"$/\1/p' "$HERE/SOURCE")"
NAME="$(basename "$URL")"; VERSION="$(basename "$NAME" .tar.xz)"; VERSION="${VERSION#ffmpeg-}"
ARCHIVE="${REEL_FFMPEG_ARCHIVE:-$ROOT/dist/libraries/$NAME}"
if [ ! -f "$ARCHIVE" ] && [ "${1:-}" = "--download" ]; then
  mkdir -p "$(dirname "$ARCHIVE")"
  curl --fail --location --silent --show-error --proto =https --max-time 600 -o "$ARCHIVE.part" "$URL" && mv "$ARCHIVE.part" "$ARCHIVE"
fi
[ -f "$ARCHIVE" ] || { echo "error: $ARCHIVE is missing (--download fetches it from $URL)" >&2; exit 1; }
[ "$(shasum -a 256 "$ARCHIVE" | awk '{print $1}')" = "$SUM" ] || { echo "error: $ARCHIVE does not match the checksum in tools/ffmpeg/SOURCE" >&2; exit 1; }

# FFmpeg's scripts cannot work in a folder with a space in its path, so everything happens in a temporary one.
WORK="$(mktemp -d /private/tmp/reel-ffmpeg.XXXXXX)"; trap 'rm -rf "${WORK:?}"' EXIT
PC=""; for l in openssl@4 dav1d lame libvmaf libvpx opus svt-av1 x264 x265 xz; do
  [ -d "$H/$l/lib" ] || { echo "error: the Homebrew package $l is missing" >&2; exit 1; }
  PC="$PC:$H/$l/lib/pkgconfig"
done
mkdir "$WORK/src" "$WORK/bin"; tar -xJf "$ARCHIVE" -C "$WORK/src" --strip-components 1
cp "$HERE/pkg-config" "$WORK/bin/pkg-config"; chmod 755 "$WORK/bin/pkg-config"
for p in "$HERE"/*.patch; do patch -s -p1 -d "$WORK/src" < "$p" || { echo "error: $(basename "$p") does not fit $VERSION" >&2; exit 1; }; done
export PATH="$WORK/bin:$PATH" PKG_CONFIG_PATH="$PC"
MACOSX_DEPLOYMENT_TARGET="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Resources/Info.plist)"; export MACOSX_DEPLOYMENT_TARGET
cd "$WORK/src"
# The prefix and the options are written into the libraries, so nothing here may name a folder of this Mac's owner.
if ! ./configure --prefix=/reel-ffmpeg --install-name-dir=@rpath --extra-version=reel --cc=clang --enable-shared --disable-static --enable-pthreads \
  --enable-version3 --enable-gpl --disable-programs --disable-sdl2 --disable-libxcb --disable-doc --disable-debug \
  --enable-libsvtav1 --enable-libopus --enable-libx264 --enable-libmp3lame --enable-libdav1d --enable-libvmaf --enable-libvpx --enable-libx265 --enable-openssl \
  --enable-videotoolbox --enable-audiotoolbox --enable-neon --extra-cflags="-I$H/lame/include -I$H/xz/include" --extra-ldflags="-L$H/lame/lib -L$H/xz/lib" \
  > "$WORK/log" 2>&1 || ! make -j"$(sysctl -n hw.ncpu)" >> "$WORK/log" 2>&1 || ! make install DESTDIR="$WORK/out" >> "$WORK/log" 2>&1; then
  tail -20 "$WORK/log" >&2; echo "error: FFmpeg $VERSION could not be built" >&2; exit 1
fi
OUT="$WORK/out/reel-ffmpeg"
rm -rf "$OUT/lib/pkgconfig" "$OUT/share"
cp LICENSE.md COPYING.GPLv3 "$OUT/"; echo "$VERSION-reel" > "$OUT/VERSION"; "$HERE/prefix.sh" --recipe > "$OUT/RECIPE"
if grep -rqa -e /Users/ -e /private/ "$OUT/lib"; then echo "error: a library names a folder of this Mac" >&2; exit 1; fi
mkdir -p "$ROOT/Vendor"; rm -rf "$ROOT/Vendor/ffmpeg"; ditto "$OUT" "$ROOT/Vendor/ffmpeg"
echo "FFmpeg $VERSION-reel is in Vendor/ffmpeg ($(du -sh "$ROOT/Vendor/ffmpeg" | cut -f1))"
