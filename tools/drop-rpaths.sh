#!/bin/bash
# Takes every run path that leads out of the app (Homebrew, the project folder) out of the given programs and libraries.
#   tools/drop-rpaths.sh FILE...
set -euo pipefail
for file in "$@"; do
  otool -l "$file" | sed -n '/LC_RPATH/,/ path /s/^ *path \(.*\) (offset [0-9]*)$/\1/p' | sort -u | while IFS= read -r path; do
    case "$path" in
      @*) ;;
      # A path that is there twice is taken out twice.
      *) while install_name_tool -delete_rpath "$path" "$file" 2>/dev/null; do :; done ;;
    esac
  done
done
