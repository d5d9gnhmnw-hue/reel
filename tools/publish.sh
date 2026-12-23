#!/bin/bash
# Publishes the release that tools/ship.sh (or ./package.sh) left in dist/.
#   tools/publish.sh           shows what would go out and prepares it in dist/publish/; uploads nothing
#   tools/publish.sh --yes     uploads what the dry run prepared (GitHub release with gh), then checks the public files
#   tools/publish.sh --check   downloads every file of the release like a stranger and compares them
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 -B tools/publish.py "$@"
