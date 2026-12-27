#!/bin/bash
# Build Reel.app from the Swift package, bundling the FFmpeg libraries.
#   ./build-app.sh            → release build, Reel.app in this folder
#   ./build-app.sh debug      → debug build
#   REEL_TRIAL=1 ./build-app.sh → "Reel 2 Trial.app": stands beside the installed Reel and shares nothing with it (tools/trial-plist.sh)
set -euo pipefail
cd "$(dirname "$0")"

# The Command Line Tools toolchain lacks SwiftUI's macro plugins; use a full Xcode
# (release or beta, whichever is installed).
if ! xcodebuild -version >/dev/null 2>&1; then
  XCODE=""
  for candidate in /Applications/Xcode.app /Applications/Xcode-beta.app /Applications/Xcode*.app; do
    if [ -d "$candidate" ]; then XCODE="$candidate"; break; fi
  done
  if [ -z "$XCODE" ]; then
    echo "error: no Xcode found in /Applications; the Command Line Tools alone can't build SwiftUI apps." >&2
    exit 1
  fi
  export DEVELOPER_DIR="$XCODE/Contents/Developer"
fi
echo "▸ Using $(xcodebuild -version | head -1) at ${DEVELOPER_DIR:-$(xcode-select -p)}"

# Reel's own FFmpeg (tools/ffmpeg/build.sh) when it is there, Homebrew's otherwise.
FFMPEG_PREFIX="$(tools/ffmpeg/prefix.sh)"
if [ ! -f "$FFMPEG_PREFIX/include/libavformat/avformat.h" ]; then
  echo "error: FFmpeg not found at $FFMPEG_PREFIX (tools/ffmpeg/build.sh, or brew install ffmpeg, or set FFMPEG_PREFIX)." >&2
  exit 1
fi
export FFMPEG_PREFIX
echo "▸ FFmpeg from $FFMPEG_PREFIX"

CONFIG="${1:-release}"

# --- Signing identity, found before the long build so that a missing password stops here ---------------------------
# REEL_SIGN_ADHOC=1 leaves the keychains alone and signs ad hoc.
LOCAL_KEYCHAIN="$HOME/Library/Keychains/local-signing.keychain-db"
IDENTITY=""
LOCAL_HASH=""
LOCAL_PASSWORD=""
if [ "${REEL_SIGN_ADHOC:-0}" != "1" ]; then
  IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep -o '"Developer ID Application[^"]*"' | head -1 | tr -d '"' || true)"
  if [ -z "$IDENTITY" ] && [ -f "$LOCAL_KEYCHAIN" ]; then
    LOCAL_HASH="$(security find-identity -p codesigning "$LOCAL_KEYCHAIN" 2>/dev/null | grep '"Local Code Signing"' | grep -o '[0-9A-F]\{40\}' | head -1 || true)"
  fi
  if [ -n "$LOCAL_HASH" ] && ! LOCAL_PASSWORD="$(tools/signing-password.sh)"; then
    # A check build (REEL_APP_OUT) may be ad hoc; the app that gets installed must keep its signature.
    if [ -z "${REEL_APP_OUT:-}" ]; then
      echo "error: the password of the signing keychain is missing. Put it in .signing-password (first line) in the project folder, or set REEL_SIGNING_PASSWORD. REEL_SIGN_ADHOC=1 builds without it." >&2
      exit 1
    fi
    echo "warning: no signing password; signing ad hoc" >&2
    LOCAL_HASH=""
  fi
fi
# SwiftPM stamps LC_BUILD_VERSION with the deployment target as the "SDK", and AppKit/SwiftUI gate
# linked-on-or-after behaviors on that field; without this the app runs with the previous OS's
# behaviors on macOS 27. Record the real SDK (the minimum OS stays as declared in Package.swift).
MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Resources/Info.plist)"
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
# The minimum is declared twice (Package.swift for the compiler, Info.plist for Launch Services); they must agree.
PKG_MIN="$(grep -o 'macOS(\.v[0-9]*' Package.swift | grep -o '[0-9]*$' || true)"
if [ "$PKG_MIN.0" != "$MIN_OS" ]; then
  echo "error: Package.swift declares macOS $PKG_MIN but Info.plist LSMinimumSystemVersion is $MIN_OS" >&2
  exit 1
fi
# A release build must not carry the builder's folders (and so the account name): the compilers write /reel and /home instead.
# Where two rules fit a path, the later one wins, so the project (usually inside the home folder) comes after the home folder.
MAPS=()
if [ "$CONFIG" = "release" ]; then
  # No debug information: it lists files by path (stripped below anyway), and with mapped paths dsymutil warns about every module.
  MAPS+=(-debug-info-format none)
  for pair in "$HOME=/home" "$(pwd -P)=/reel" "$PWD=/reel"; do
    MAPS+=(-Xswiftc -file-prefix-map -Xswiftc "$pair" -Xcc "-ffile-prefix-map=$pair")
  done
fi
swift build -c "$CONFIG" ${MAPS[@]+"${MAPS[@]}"} -Xlinker -platform_version -Xlinker macos -Xlinker "$MIN_OS" -Xlinker "$SDK_VERSION"

BIN="$(swift build -c "$CONFIG" --show-bin-path)/Reel"
# REEL_APP_OUT=/some/Reel.app assembles the bundle somewhere else (checks that must not touch the project folder).
APP="${REEL_APP_OUT:-Reel.app}"
[ "${REEL_TRIAL:-}" = "1" ] && APP="${REEL_APP_OUT:-Reel 2 Trial.app}"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/Reel"
cp Resources/Info.plist "$APP/Contents/Info.plist"
[ "${REEL_TRIAL:-}" = "1" ] && tools/trial-plist.sh "$APP/Contents/Info.plist"
cp Resources/Reel.sdef "$APP/Contents/Resources/Reel.sdef"
cp CHANGELOG.md "$APP/Contents/Resources/CHANGELOG.md"
cp Resources/PrivacyInfo.xcprivacy "$APP/Contents/Resources/PrivacyInfo.xcprivacy"
cp Resources/reel "$APP/Contents/Resources/reel" && chmod 755 "$APP/Contents/Resources/reel"

# --- App icon -----------------------------------------------------------------
# Resources/AppIcon.icon is an Icon Composer document (layered; macOS 27 renders
# it with Liquid Glass and derives light/dark/tinted variants). actool compiles it
# to Assets.car plus a flattened AppIcon.icns fallback. Without actool, the
# pre-rendered Resources/AppIcon.icns is used.
if [ -d Resources/AppIcon.icon ] && xcrun --find actool >/dev/null 2>&1; then
  ICON_OUT="$(mktemp -d)"
  if xcrun actool --compile "$ICON_OUT" --platform macosx --minimum-deployment-target "$MIN_OS" \
       --app-icon AppIcon --include-all-app-icons --output-partial-info-plist "$ICON_OUT/partial.plist" \
       --output-format human-readable-text "$(pwd -P)/Resources/AppIcon.icon" >"$ICON_OUT/actool.log" 2>&1 \
     && [ -f "$ICON_OUT/Assets.car" ]; then
    cp "$ICON_OUT/Assets.car" "$APP/Contents/Resources/Assets.car"
    [ -f "$ICON_OUT/AppIcon.icns" ] && cp "$ICON_OUT/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
    echo "Icon: compiled Resources/AppIcon.icon (Liquid Glass layers)"
  else
    echo "warning: actool could not compile Resources/AppIcon.icon; using AppIcon.icns" >&2
    grep -iE "error|warning" "$ICON_OUT/actool.log" | head -5 >&2 || true
    [ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
  fi
  rm -rf "$ICON_OUT"
elif [ -f Resources/AppIcon.icns ]; then
  cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
fi
printf 'APPL????' > "$APP/Contents/PkgInfo"

# --- FFmpeg dylibs → Contents/Frameworks -------------------------------------
# Copies libav* and every Homebrew library they pull in, then points all
# install names at @executable_path/../Frameworks so the app runs on a Mac
# without Homebrew.
tools/bundle-dylibs.sh "$APP"

# --- Quick Look extensions (thumbnails + preview for MKV, WebM, AVI, TS ...) → Contents/PlugIns ---
# (Not in a trial: Finder's previews stay with the installed Reel, whose extensions have the same identifiers.)
[ "${REEL_TRIAL:-}" = "1" ] || tools/build-quicklook.sh "$APP" "$(dirname "$BIN")"

# --- Updates: Sparkle and its keys, only when Resources/updates.conf names a repository and a key ---
[ "${REEL_TRIAL:-}" = "1" ] || tools/embed-sparkle.sh "$APP"

# The licenses of everything bundled (Help > Acknowledgments). Fails for a library that the table does not name.
tools/make-acknowledgments.py "$APP"

# The debug map in a linked program lists the object files by their full paths.
if [ "$CONFIG" = "release" ]; then
  strip -S "$APP/Contents/MacOS/Reel" 2>/dev/null
  for appex in "$APP"/Contents/PlugIns/*.appex; do [ "${REEL_TRIAL:-}" = "1" ] && continue; strip -S "$appex/Contents/MacOS/$(basename "$appex" .appex)" 2>/dev/null; done
fi

# --- Signing -----------------------------------------------------------------
# Every path signs with the hardened runtime. The dylibs are signed first (no entitlements), then the app
# with Resources/Reel.entitlements (only the exceptions proven necessary; see README "Security notes").
sign() {
  if [ -n "$IDENTITY" ]; then
    codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$@"
  elif [ -n "$LOCAL_HASH" ]; then
    security unlock-keychain -p "$LOCAL_PASSWORD" "$LOCAL_KEYCHAIN" 2>/dev/null || true
    codesign --force --options runtime --keychain "$LOCAL_KEYCHAIN" --sign "$LOCAL_HASH" "$@"
  else
    codesign --force --options runtime --sign - "$@"
  fi
}
for lib in "$APP"/Contents/Frameworks/*.dylib; do sign "$lib" 2>/dev/null; done
for appex in "$APP"/Contents/PlugIns/*.appex; do [ "${REEL_TRIAL:-}" = "1" ] && continue; sign --entitlements Resources/QuickLook/QuickLook.entitlements "$appex"; done
# Sparkle's helpers, inside out and without entitlements (never --deep), with the app's identity.
FW="$APP/Contents/Frameworks/Sparkle.framework"
if [ -d "$FW" ]; then
  sign "$FW/Versions/B/Autoupdate"
  sign "$FW/Versions/B/Updater.app"
  sign "$FW"
fi
sign --entitlements Resources/Reel.entitlements "$APP"
if [ -n "$IDENTITY" ]; then echo "Signed with: $IDENTITY"
elif [ -n "$LOCAL_HASH" ]; then echo "Signed with the local identity ($LOCAL_HASH): stable across rebuilds"
else echo "Ad-hoc signed (run tools/make-signing-identity.sh once for a signature that survives rebuilds)"; fi
codesign --verify --deep --strict "$APP"
LINKED_SDK="$(otool -l "$APP/Contents/MacOS/Reel" | awk '/LC_BUILD_VERSION/{f=1} f&&/ sdk /{print $2; exit}')"
echo "Linked SDK: $LINKED_SDK (minimum macOS $MIN_OS)"
case "$LINKED_SDK" in "$SDK_VERSION"*) ;; *) echo "error: binary records SDK $LINKED_SDK, expected $SDK_VERSION" >&2; exit 1 ;; esac

# A debug build names its source files on purpose.
[ "$CONFIG" = "release" ] || export REEL_PATHS_CHECK=skip
tools/check-bundle.sh "$APP" || { echo "error: bundle check failed" >&2; exit 1; }

# Register the document types with Launch Services.
LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
# A bundle built elsewhere (REEL_APP_OUT) is a check, not an install: it is not registered. A trial has no document types.
[ -z "${REEL_APP_OUT:-}${REEL_TRIAL:-}" ] && [ -x "$LSREG" ] && "$LSREG" -f "$PWD/$APP" >/dev/null 2>&1 || true
case "$APP" in /*) BUILT="$APP" ;; *) BUILT="$PWD/$APP" ;; esac
echo "Built $BUILT ($(du -sh "$APP" | cut -f1))"
