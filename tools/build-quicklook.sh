#!/bin/bash
# Wraps the two Quick Look extension executables (SwiftPM builds them as plain executables) into
# Reel.app/Contents/PlugIns/*.appex, points their FFmpeg references at the app's own Contents/Frameworks, (build-app.sh signs them, with Resources/QuickLook/QuickLook.entitlements).
# Does NOT register anything with the system (no pluginkit, no lsregister): macOS finds an extension when the app is first opened from a
# normal location. Run after tools/bundle-dylibs.sh and before anything is signed.
#   tools/build-quicklook.sh APP BIN_DIR     e.g. tools/build-quicklook.sh Reel.app "$(swift build --show-bin-path)"
set -euo pipefail
cd "$(dirname "$0")/.."
APP="$1"; BIN_DIR="$2"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Resources/Info.plist)"
rm -rf "$APP/Contents/PlugIns"
for NAME in ReelThumbnail ReelPreview; do
  X="$APP/Contents/PlugIns/$NAME.appex/Contents"
  mkdir -p "$X/MacOS"
  cp "$BIN_DIR/$NAME" "$X/MacOS/$NAME"
  sed -e "s/@VERSION@/$VERSION/" -e "s/@BUILD@/$BUILD/" "Resources/QuickLook/$NAME-Info.plist" > "$X/Info.plist"
  for ref in $(otool -L "$X/MacOS/$NAME" | tail -n +2 | awk '{print $1}' | grep -E '^(/opt/homebrew|/usr/local/(Cellar|opt|lib)|@rpath/[^/]*\.dylib$)' || true); do
    base="$(basename "$ref")"
    [ -f "$APP/Contents/Frameworks/$base" ] || { echo "error: $base is not in the app's Frameworks" >&2; exit 1; }
    install_name_tool -change "$ref" "@executable_path/../../../../Frameworks/$base" "$X/MacOS/$NAME" 2>/dev/null \
      || { echo "error: $base could not be renamed in $NAME" >&2; exit 1; }
  done
  tools/drop-rpaths.sh "$X/MacOS/$NAME"
  LEFT="$(otool -L "$X/MacOS/$NAME" | grep -E '/opt/homebrew|/usr/local|@rpath/' || true)"
  if [ -n "$LEFT" ]; then echo "error: $NAME still references libraries outside the app: $LEFT" >&2; exit 1; fi
done
echo "Quick Look extensions: $(ls "$APP/Contents/PlugIns" | tr '\n' ' ')"
