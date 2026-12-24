#!/bin/bash
# Copies the FFmpeg dylibs (and the Homebrew libraries they depend on) into
# APP/Contents/Frameworks and rewrites every install name to
# @loader_path/<lib> between libraries (so the app and its Quick Look extensions share one set) and @executable_path/../Frameworks/<lib> in the app. Idempotent.
#   tools/bundle-dylibs.sh Reel.app
set -euo pipefail
APP="$1"
BIN="$APP/Contents/MacOS/Reel"
FW="$APP/Contents/Frameworks"
mkdir -p "$FW"

# Homebrew paths referenced by a binary.
deps() { otool -L "$1" | tail -n +2 | awk '{print $1}' | grep -E '^(/opt/homebrew|/usr/local/(Cellar|opt|lib))' || true; }

# Libraries that name a dependency @rpath/<lib> (brotli, from freetype) carry an rpath into Homebrew; find the file there.
rpath_refs() { otool -L "$1" | tail -n +2 | awk '{print $1}' | grep -E '^@rpath/' || true; }
rpath_source() {
  local name; name="$(basename "$1")"
  for dir in /opt/homebrew/lib /opt/homebrew/opt/*/lib; do
    if [ -f "$dir/$name" ]; then echo "$dir/$name"; return; fi
  done
}

queue=()
while IFS= read -r d; do queue+=("$d"); done < <(deps "$BIN")
copied=()
while [ ${#queue[@]} -gt 0 ]; do
  src="${queue[0]}"; queue=("${queue[@]:1}")
  real="$(python3 -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$src")"
  name="$(basename "$src")"
  dst="$FW/$name"
  if [ ! -f "$dst" ]; then
    cp "$real" "$dst"
    chmod u+w "$dst"
    copied+=("$name")
    while IFS= read -r d; do queue+=("$d"); done < <(deps "$dst")
    for r in $(rpath_refs "$dst"); do
      found="$(rpath_source "$r")"
      if [ -n "$found" ]; then queue+=("$found"); fi
    done
  fi
done

# libbluray looks for helper libraries (decryption, Java) in a shared folder outside the app as well. Reel bundles none and wants none from there
# (Sources/CDisc/shim.c says why), so the bundled copy looks inside the app instead, where nothing of that name is. Same length, so nothing moves.
for lib in "$FW"/libbluray*.dylib; do
  [ -f "$lib" ] || continue
  python3 - "$lib" <<'PY'
import sys
path = sys.argv[1]
data = open(path, "rb").read()
old, new = b"\0/usr/local/lib/\0", b"\0@loader_path/x/\0"
assert len(old) == len(new)
if old in data:
    open(path, "wb").write(data.replace(old, new))
PY
done

# Rewrite ids and references.
for lib in "$FW"/*.dylib; do
  name="$(basename "$lib")"
  install_name_tool -id "@loader_path/$name" "$lib" 2>/dev/null
  for ref in $(deps "$lib"); do
    install_name_tool -change "$ref" "@loader_path/$(basename "$ref")" "$lib" 2>/dev/null
  done
  for ref in $(rpath_refs "$lib"); do
    install_name_tool -change "$ref" "@loader_path/$(basename "$ref")" "$lib" 2>/dev/null
  done
done
for ref in $(deps "$BIN"); do
  install_name_tool -change "$ref" "@executable_path/../Frameworks/$(basename "$ref")" "$BIN"
done

remaining="$(deps "$BIN"; for lib in "$FW"/*.dylib; do deps "$lib"; done)"
if [ -n "$remaining" ]; then
  echo "error: unresolved Homebrew references remain:" >&2; echo "$remaining" >&2; exit 1
fi
echo "Bundled $(ls "$FW" | wc -l | tr -d ' ') libraries into Contents/Frameworks ($(du -sh "$FW" | cut -f1))"
