#!/bin/bash
# The exact source of the GPL and LGPL libraries in Reel, as the Homebrew formulas name it.
#   tools/library-sources.sh             writes dist/libraries/SOURCES.txt and copies the build recipes; downloads nothing
#   tools/library-sources.sh --download  also fetches the archives and checks each against the formula's checksum
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 -B tools/library-sources.py "$@"
