#!/bin/bash
# Quick pass/fail audit of a built Reel.app (default ./Reel.app).
#   tools/check-bundle.sh [Reel.app]
set -uo pipefail
APP="${1:-Reel.app}"
FAILS=0
ok()   { echo "  ok    $1"; }
fail() { echo "  FAIL  $1"; FAILS=$((FAILS + 1)); }

[ -d "$APP" ] || { echo "error: $APP not found" >&2; exit 1; }
echo "Checking $APP"

# Hardened runtime flag (capture first: no grep -q inside a pipefail pipeline).
INFO="$(codesign -dv "$APP" 2>&1 || true)"
case "$INFO" in *"flags="*"runtime"*) ok "hardened runtime flag set" ;; *) fail "hardened runtime flag missing" ;; esac

if codesign --verify --deep --strict "$APP" >/dev/null 2>&1; then ok "signature verifies (deep, strict)"; else fail "signature does not verify"; fi

# Every dependency of a Mach-O must be a system library or a file this bundle really holds. Prints one line per
# unresolvable reference: Homebrew paths, other absolute paths, and @executable_path/@loader_path/@rpath names with no file.
bad_refs() {
  local file="$1" dir
  dir="$(dirname "$file")"
  otool -L "$file" | tail -n +2 | awk '{print $1}' | while IFS= read -r ref; do
    case "$ref" in
      /usr/lib/*|/System/Library/*) ;;
      @executable_path/*) [ -e "$APP/Contents/MacOS/${ref#@executable_path/}" ] || echo "$ref (not in the bundle)" ;;
      @loader_path/*)     [ -e "$dir/${ref#@loader_path/}" ] || echo "$ref (not in the bundle)" ;;
      # Updates off: the weak link to Sparkle has nothing to load (that it is weak is checked below).
      @rpath/Sparkle.framework/*) [ ! -d "$APP/Contents/Frameworks/Sparkle.framework" ] || [ -e "$APP/Contents/Frameworks/${ref#@rpath/}" ] || echo "$ref (not in the bundle)" ;;
      @rpath/*)           [ -e "$APP/Contents/Frameworks/${ref#@rpath/}" ] || [ -e "$APP/Contents/MacOS/${ref#@rpath/}" ] || echo "$ref (not in the bundle)" ;;
      *)                  echo "$ref (absolute path outside the system)" ;;
    esac
  done
}

# Every Mach-O in Frameworks is signed and loads only system libraries or libraries inside the bundle.
COUNT=0
for f in "$APP"/Contents/Frameworks/*; do
  [ -f "$f" ] || continue
  name="$(basename "$f")"
  KIND="$(file -b "$f")"
  case "$KIND" in *Mach-O*) ;; *) continue ;; esac
  COUNT=$((COUNT + 1))
  if ! codesign --verify --strict "$f" >/dev/null 2>&1; then fail "$name is not signed"; fi
  BAD="$(bad_refs "$f")"
  if [ -n "$BAD" ]; then fail "$name references $(echo "$BAD" | head -1)"; fi
done
[ "$COUNT" -gt 0 ] && ok "$COUNT bundled libraries checked (signed, every reference resolves inside the bundle or the system)" || fail "no libraries in Contents/Frameworks"
[ -n "$(ls "$APP"/Contents/Frameworks/libavfilter*.dylib 2>/dev/null)" ] && ok "libavfilter bundled (deinterlacing)" || fail "libavfilter is missing from Contents/Frameworks"
# The Blu-ray library must not look for helper libraries in a shared folder outside the app (tools/bundle-dylibs.sh takes that out).
OUTSIDE=0
for f in "$APP"/Contents/Frameworks/libbluray*.dylib; do
  [ -f "$f" ] || continue
  N="$(LC_ALL=C grep -c -a '/usr/local/lib/' "$f" || true)"
  [ "${N:-0}" -eq 0 ] || OUTSIDE=1
done
[ "$OUTSIDE" -eq 0 ] && ok "the Blu-ray library looks for helpers inside the app only" || fail "the Blu-ray library still looks for helper libraries in /usr/local/lib"
# Libraries are looked for inside the app only: no run path may lead out of it (into Homebrew or the project folder).
RPATHS="$(for f in "$APP/Contents/MacOS/Reel" "$APP"/Contents/Frameworks/*.dylib "$APP"/Contents/PlugIns/*.appex/Contents/MacOS/*; do
  [ -f "$f" ] && otool -l "$f" | sed -n '/LC_RPATH/,/ path /s/^ *path \([^@].*\) (offset [0-9]*)$/\1/p'; done | sort -u)"
[ -z "$RPATHS" ] && ok "no run path leads out of the app" || fail "a run path leads out of the app: $(echo "$RPATHS" | head -1)"
# Reel's own FFmpeg refuses endless stream lists (tools/ffmpeg/hls-limits.patch); another build does not.
if LC_ALL=C grep -q -a 'The playlist is too large' "$APP"/Contents/Frameworks/libavformat.*.dylib; then ok "FFmpeg is Reel's own build"
elif [ "${REEL_ANY_FFMPEG:-}" = "1" ]; then echo "  warning: this is not Reel's own FFmpeg (tools/ffmpeg/build.sh)"
else fail "this is not Reel's own FFmpeg (tools/ffmpeg/build.sh; REEL_ANY_FFMPEG=1 accepts another one)"; fi
MAINBAD="$(bad_refs "$APP/Contents/MacOS/Reel")"
[ -z "$MAINBAD" ] && ok "main binary loads only system libraries and bundled ones" || fail "main binary references $(echo "$MAINBAD" | head -1)"

# A library built for a newer macOS than the app asks for must still find every system function on the older one.
SYMBOLS="$(python3 -B "$(dirname "$0")/check-symbols.py" "$APP" 2>&1)" && ok "bundled libraries need nothing newer than LSMinimumSystemVersion" || fail "$(echo "$SYMBOLS" | grep -v '^unchecked' | head -3 | tr '\n' ';')"
echo "$SYMBOLS" | sed -n 's/^unchecked: /  warning: /p'

# Updates: configuration, keys and framework are all there or all absent.
FW="$APP/Contents/Frameworks/Sparkle.framework"
FEED="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$APP/Contents/Info.plist" 2>/dev/null || true)"
KEY="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$APP/Contents/Info.plist" 2>/dev/null || true)"
WEAK="$(otool -l "$APP/Contents/MacOS/Reel" | grep -A2 'LC_LOAD_WEAK_DYLIB' | grep -c Sparkle || true)"
STRONG="$(otool -l "$APP/Contents/MacOS/Reel" | grep -A2 'LC_LOAD_DYLIB$' | grep -c Sparkle || true)"
[ "$WEAK" -ge 1 ] && [ "$STRONG" -eq 0 ] && ok "Sparkle is linked weakly" || fail "Sparkle is not linked weakly (weak=$WEAK strong=$STRONG)"
if [ ! -d "$FW" ] && [ -z "$FEED$KEY" ]; then
  ok "updates off: no framework, no feed, no key"
elif [ -d "$FW" ] && [ -n "$FEED" ] && [ -n "$KEY" ]; then
  for part in XPCServices Headers PrivateHeaders Modules; do
    [ -e "$FW/$part" ] || [ -e "$FW/Versions/B/$part" ] && fail "Sparkle still holds $part"
  done
  APPAUTH="$(codesign -dvv "$APP" 2>&1 | grep '^Authority=' | head -1 || true)"
  for code in "$FW/Versions/B/Autoupdate" "$FW/Versions/B/Updater.app" "$FW"; do
    SIG="$(codesign -dvv "$code" 2>&1 || true)"
    codesign --verify --strict "$code" >/dev/null 2>&1 || fail "$(basename "$code") does not verify"
    case "$SIG" in *"flags="*"runtime"*) ;; *) fail "$(basename "$code") lacks the hardened runtime" ;; esac
    [ "$(echo "$SIG" | grep '^Authority=' | head -1)" = "$APPAUTH" ] || fail "$(basename "$code") is signed differently from the app"
  done
  [ -z "$(codesign -d --entitlements - "$FW/Versions/B/Autoupdate" 2>/dev/null)" ] && ok "Autoupdate has no entitlements" || fail "Autoupdate carries entitlements"
  [ -L "$FW/Sparkle" ] && [ -L "$FW/Versions/Current" ] && ok "updates on: $FEED" || fail "the framework's links were lost"
else
  fail "updates are half configured (framework, feed and key must be all there or all absent)"
fi

# Nothing in the bundle may name the builder's home folder. The bare account name only warns here (it can be a plain
# word or a library author's name); tools/publish.sh refuses on both.
if [ "${REEL_PATHS_CHECK:-}" = "skip" ]; then
  echo "  skip  builder's home path and account name (debug build)"
elif FOUND="$(python3 -B "$(dirname "$0")/check-private.py" bundle "$APP" --names-warn 2>&1)"; then
  ok "no file holds the builder's home path"
  if [ -n "$FOUND" ]; then echo "  warning: the account name appears in the bundle (tools/publish.sh would refuse): $(echo "$FOUND" | head -3 | sed 's/^warning: //' | tr '\n' ';')"; fi
else
  fail "private data in the bundle: $(echo "$FOUND" | head -3 | tr '\n' ';')"
fi

for doc in LICENSE Acknowledgments.txt; do
  [ -s "$APP/Contents/Resources/$doc" ] && ok "$doc present" || fail "$doc missing"
done

PRIV="$APP/Contents/Resources/PrivacyInfo.xcprivacy"
if [ -f "$PRIV" ] && plutil -lint "$PRIV" >/dev/null 2>&1; then ok "PrivacyInfo.xcprivacy present and valid"; else fail "PrivacyInfo.xcprivacy missing or invalid"; fi
[ -s "$APP/Contents/Resources/CHANGELOG.md" ] && ok "CHANGELOG.md present" || fail "CHANGELOG.md missing"
# AppleScript: the dictionary is in the bundle, named by Info.plist, and well formed.
SDEF="$APP/Contents/Resources/Reel.sdef"
if [ -s "$SDEF" ] && xmllint --noout "$SDEF" >/dev/null 2>&1 && [ "$(/usr/libexec/PlistBuddy -c 'Print :OSAScriptingDefinition' "$APP/Contents/Info.plist" 2>/dev/null)" = "Reel.sdef" ] && [ "$(/usr/libexec/PlistBuddy -c 'Print :NSAppleScriptEnabled' "$APP/Contents/Info.plist" 2>/dev/null)" = "true" ]; then ok "AppleScript dictionary (Reel.sdef) present and named by Info.plist"; else fail "AppleScript dictionary missing, malformed or not named by Info.plist"; fi

# Quick Look extensions: each is a sandboxed, signed extension of the right kind whose Info.plist matches the app's version, names a principal class
# and content types, whose binary loads only system libraries or libraries in the app's Frameworks (never Homebrew).
# References of an extension binary that are neither system libraries nor in the app's Frameworks (a function: bash 3.2 cannot parse case inside $(...)).
appex_loose_refs() {
  local ref
  otool -L "$1" | tail -n +2 | awk '{print $1}' | while IFS= read -r ref; do
    case "$ref" in
      /usr/lib/*|/System/Library/*) ;;
      @executable_path/../../../../Frameworks/*) [ -e "$APP/Contents/Frameworks/${ref##*/}" ] || echo "$ref" ;;
      *) echo "$ref" ;;
    esac
  done
}
# A trial copy has none, and nothing else that would take files, links or updates from the installed Reel.
EXTENSIONS="ReelThumbnail ReelPreview"
if [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist" 2>/dev/null)" = "local.reel.app.trial" ]; then
  EXTENSIONS=""
  TAKES=""
  [ -d "$APP/Contents/PlugIns" ] && TAKES="extensions"
  [ -d "$FW" ] && TAKES="$TAKES updates"
  for key in CFBundleDocumentTypes CFBundleURLTypes NSServices; do /usr/libexec/PlistBuddy -c "Print :$key" "$APP/Contents/Info.plist" >/dev/null 2>&1 && TAKES="$TAKES $key"; done
  [ -z "$TAKES" ] && ok "trial copy: takes nothing from the installed Reel" || fail "the trial copy still has: $TAKES"
fi
for NAME in $EXTENSIONS; do
  X="$APP/Contents/PlugIns/$NAME.appex"
  if [ ! -d "$X" ]; then fail "$NAME.appex missing"; continue; fi
  XP="$X/Contents/Info.plist"
  point="$(/usr/libexec/PlistBuddy -c 'Print :NSExtension:NSExtensionPointIdentifier' "$XP" 2>/dev/null || true)"
  cls="$(/usr/libexec/PlistBuddy -c 'Print :NSExtension:NSExtensionPrincipalClass' "$XP" 2>/dev/null || true)"
  types="$(/usr/libexec/PlistBuddy -c 'Print :NSExtension:NSExtensionAttributes:QLSupportedContentTypes' "$XP" 2>/dev/null | grep -c '[a-z]' || true)"
  ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$XP" 2>/dev/null || true)"
  appver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null || true)"
  sandboxed="$(codesign -d --entitlements - "$X" 2>/dev/null | grep -c 'com.apple.security.app-sandbox' || true)"
  loose="$(appex_loose_refs "$X/Contents/MacOS/$NAME")"
  if [ -n "$point" ] && [ -n "$cls" ] && [ "${types:-0}" -ge 3 ] && [ "$ver" = "$appver" ] && [ "${sandboxed:-0}" -ge 1 ] && [ -z "$loose" ] && codesign --verify --strict "$X" 2>/dev/null; then
    ok "$NAME.appex: $point, $cls, $((types - 1)) types, sandboxed, signed, libraries inside the app"
  else
    fail "$NAME.appex is incomplete (point='$point' class='$cls' types=$types version='$ver' sandboxed=$sandboxed loose='$loose')"
  fi
done

PLIST="$APP/Contents/Info.plist"
for key in CFBundleShortVersionString CFBundleVersion; do
  v="$(/usr/libexec/PlistBuddy -c "Print :$key" "$PLIST" 2>/dev/null || true)"
  [ -n "$v" ] && ok "$key = $v" || fail "Info.plist lacks $key"
done

if [ "$FAILS" -eq 0 ]; then echo "Bundle check passed"; else echo "Bundle check FAILED ($FAILS)"; exit 1; fi
