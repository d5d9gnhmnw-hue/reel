#!/bin/bash
# Bumps the version: patch by default, or "minor" / "major".
#   tools/bump-version.sh [minor|major]
# Reads the "## Unreleased" lines in CHANGELOG.md, writes the new version into
# Resources/Info.plist and turns Unreleased into a dated release section.
# REEL_PLIST and REEL_CHANGELOG override the file locations (used by the tests).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PLIST="${REEL_PLIST:-$ROOT/Resources/Info.plist}"
LOG="${REEL_CHANGELOG:-$ROOT/CHANGELOG.md}"
KIND="${1:-patch}"
case "$KIND" in patch|minor|major) ;; *) echo "usage: bump-version.sh [minor|major]" >&2; exit 2 ;; esac

# Bullet lines between "## Unreleased" and the next "## " heading.
BULLETS="$(awk '/^## /{f=($0=="## Unreleased"); next} f && /^[[:space:]]*[-*][[:space:]]+[^[:space:]]/{n++} END{print n+0}' "$LOG")"
if [ "$BULLETS" -eq 0 ]; then
  echo "error: CHANGELOG.md has no lines under \"## Unreleased\". Add at least one plain-language bullet first." >&2
  exit 1
fi

OLD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")"
# Refuse anything the arithmetic below cannot handle, before a single file is touched.
case "$OLD" in
  ""|*[!0-9.]*|.*|*.|*..*|*.*.*.*) echo "error: version \"$OLD\" in $PLIST is not like 1, 1.2 or 1.2.3; nothing was changed." >&2; exit 1 ;;
esac
case "$BUILD" in
  ""|*[!0-9]*) echo "error: build number \"$BUILD\" in $PLIST is not a whole number; nothing was changed." >&2; exit 1 ;;
esac
MAJOR=0; MINOR=0; PATCH=0
IFS=. read -r MAJOR MINOR PATCH <<EOT
$OLD
EOT
MAJOR="${MAJOR:-0}"; MINOR="${MINOR:-0}"; PATCH="${PATCH:-0}"
case "$KIND" in
  major) MAJOR=$((MAJOR + 1)); MINOR=0; PATCH=0 ;;
  minor) MINOR=$((MINOR + 1)); PATCH=0 ;;
  patch) PATCH=$((PATCH + 1)) ;;
esac
NEW="$MAJOR.$MINOR.$PATCH"
NEWBUILD=$((BUILD + 1))
TODAY="$(date +%Y-%m-%d)"

TMP="$(mktemp "${TMPDIR:-/tmp}/reel-changelog.XXXXXX")"
awk -v heading="## $NEW — $TODAY" '
  $0=="## Unreleased" && !done { print "## Unreleased"; print ""; print heading; done=1; next }
  { print }
' "$LOG" > "$TMP"
cat "$TMP" > "$LOG"; rm -f "$TMP"

/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $NEW" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $NEWBUILD" "$PLIST"
echo "Reel $OLD → $NEW (build $NEWBUILD)"
