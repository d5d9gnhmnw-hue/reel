#!/bin/bash
# Regenerates the icon fallbacks from the Icon Composer document, the single source of the app icon:
#   Resources/AppIcon.icns            flattened icns exactly as actool derives it (used when actool is missing)
#   Resources/Icon/AppIcon-1024.png   1024 px render of the Default appearance (README, web pages)
# Run after editing Resources/AppIcon.icon.
set -euo pipefail
cd "$(dirname "$0")/.."
DOC="$(pwd -P)/Resources/AppIcon.icon"
MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Resources/Info.plist)"

ICTOOL=""
for x in /Applications/Xcode.app /Applications/Xcode-beta.app /Applications/Xcode*.app; do
  t="$x/Contents/Applications/Icon Composer.app/Contents/Executables/ictool"
  if [ -x "$t" ]; then ICTOOL="$t"; export DEVELOPER_DIR="$x/Contents/Developer"; break; fi
done
[ -n "$ICTOOL" ] || { echo "error: Icon Composer's ictool not found (install Xcode)" >&2; exit 1; }

OUT="$(mktemp -d)"; trap 'rm -rf "$OUT"' EXIT
# actool needs an absolute document path.
xcrun actool --compile "$OUT" --platform macosx --minimum-deployment-target "$MIN_OS" \
  --app-icon AppIcon --include-all-app-icons --output-partial-info-plist "$OUT/partial.plist" \
  --output-format human-readable-text "$DOC" >"$OUT/actool.log" 2>&1 || { cat "$OUT/actool.log" >&2; exit 1; }
cp "$OUT/AppIcon.icns" Resources/AppIcon.icns
mkdir -p Resources/Icon
"$ICTOOL" "$DOC" --export-image --output-file Resources/Icon/AppIcon-1024.png --platform macOS --rendition Default \
  --width 1024 --height 1024 --scale 1 --design-generation 27 >/dev/null
echo "wrote Resources/AppIcon.icns and Resources/Icon/AppIcon-1024.png from Resources/AppIcon.icon"
