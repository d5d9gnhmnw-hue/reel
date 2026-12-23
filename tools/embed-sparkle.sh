#!/bin/bash
# Puts Sparkle and the update keys into a built app, only when Resources/updates.conf is filled in.
#   tools/embed-sparkle.sh Reel.app      (run by build-app.sh, after bundle-dylibs.sh and before signing)
set -euo pipefail
cd "$(dirname "$0")/.."
APP="$1"; CONF="${REEL_UPDATES_CONF:-Resources/updates.conf}"; PLIST="$APP/Contents/Info.plist"
# A bundle built elsewhere is a check, not a release: it must not ask anybody for updates.
if [ -n "${REEL_APP_OUT:-}" ] && [ -z "${REEL_UPDATES_CONF:-}" ]; then echo "Updates: off (REEL_APP_OUT)"; exit 0; fi
value() { sed -n "s/^$1=//p" "$CONF" | head -1; }
REPO="$(value REPOSITORY)"; KEY="$(value PUBLIC_KEY)"
if [ -z "$REPO" ] || [ -z "$KEY" ]; then echo "Updates: off ($CONF is empty)"; exit 0; fi
# The app quietly has no updates when it cannot read these, and copies already given out could then never update: stop here instead.
[[ "$REPO" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$ ]] || { echo "error: $CONF: REPOSITORY must look like OWNER/REPO" >&2; exit 1; }
[[ "$KEY" =~ ^[A-Za-z0-9+/]{43}=$ ]] || { echo "error: $CONF: PUBLIC_KEY is not a public key (44 Base64 characters)" >&2; exit 1; }
FEED="${REEL_UPDATES_FEED:-https://github.com/$REPO/releases/latest/download/appcast.xml}"
# Only the update test serves a feed from this Mac; anything else the app would refuse.
case "$FEED" in https://github.com/*|http://127.0.0.1:*) ;; *) echo "error: the feed must be on https://github.com: $FEED" >&2; exit 1 ;; esac
FW="$APP/Contents/Frameworks/Sparkle.framework"
rm -rf "${FW:?}"
ditto Vendor/Sparkle/Sparkle.framework "$FW"
for x in XPCServices Headers PrivateHeaders Modules; do rm -rf "${FW:?}/$x" "${FW:?}/Versions/B/$x"; done
put() { /usr/libexec/PlistBuddy -c "Delete :$1" "$PLIST" >/dev/null 2>&1 || true; /usr/libexec/PlistBuddy -c "Add :$1 $2 $3" "$PLIST"; }
put SUFeedURL string "$FEED"
put SUPublicEDKey string "$KEY"
put SUVerifyUpdateBeforeExtraction bool true
put SURequireSignedFeed bool true
put SURequireFeedBundleIdentifier bool true
put SUSignedFeedFailureExpirationInterval integer 0
put SUAllowsKeyRotationBeforeExtraction bool false
put SUAllowsPackageUpdates bool false
put SUAllowsAutomaticUpdates bool false
put SUEnableAutomaticChecks bool true
put SUScheduledCheckInterval integer 86400
echo "Updates: on ($FEED)"
