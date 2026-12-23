#!/bin/bash
# Fills in Resources/updates.conf:  tools/configure-updates.sh OWNER/REPO PUBLIC_KEY [--cut-off-old-copies]
set -euo pipefail
cd "$(dirname "$0")/.."
CONF="${REEL_UPDATES_CONF:-Resources/updates.conf}"
[ $# -ge 2 ] || { echo "usage: $0 OWNER/REPO PUBLIC_KEY [--cut-off-old-copies]" >&2; exit 2; }
REPO="$1"; KEY="$2"; CUT="${3:-}"
[[ "$REPO" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$ ]] || { echo "error: the repository must look like OWNER/REPO" >&2; exit 1; }
# 32 bytes in Base64: 43 characters and one '='. A private key has the same shape: give only what generate_keys printed as PUBLIC.
[[ "$KEY" =~ ^[A-Za-z0-9+/]{43}=$ ]] || { echo "error: that is not a public key (44 Base64 characters)" >&2; exit 1; }
for pair in "REPOSITORY=$REPO" "PUBLIC_KEY=$KEY"; do
  old="$(sed -n "s/^${pair%%=*}=//p" "$CONF" 2>/dev/null | head -1 || true)"
  if [ -n "$old" ] && [ "$old" != "${pair#*=}" ] && [ "$CUT" != "--cut-off-old-copies" ]; then
    echo "error: ${pair%%=*} is already set. Changing it means copies already out there never update again (--cut-off-old-copies)." >&2; exit 1
  fi
done
printf 'REPOSITORY=%s\nPUBLIC_KEY=%s\n' "$REPO" "$KEY" > "$CONF"
echo "Updates configured for https://github.com/$REPO. The next build includes them."
