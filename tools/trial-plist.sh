#!/bin/bash
# Turns the Info.plist of a built app into the one of the trial copy, which stands beside the installed Reel and takes nothing from it:
# no file types, no reel:// links, no services, its own identifier (so its own settings and caches), and the new feature switched on.
#   tools/trial-plist.sh "Reel 2 Trial.app/Contents/Info.plist"      (run by build-app.sh with REEL_TRIAL=1, before signing)
set -euo pipefail
PLIST="$1"
NAME="Reel 2 Trial"
change() { /usr/libexec/PlistBuddy -c "$1" "$PLIST"; }
change "Set :CFBundleIdentifier local.reel.app.trial"
change "Set :CFBundleName $NAME"
change "Set :CFBundleDisplayName $NAME"
change "Delete :CFBundleDocumentTypes"
change "Delete :CFBundleURLTypes"
change "Delete :NSServices"
# The same name as in ActivityDonation.swift (TrialCopy.identifier).
change "Delete :NSUserActivityTypes"
change "Add :NSUserActivityTypes array"
change "Add :NSUserActivityTypes:0 string local.reel.app.playing.trial"
# (Already there since 2.0; a copy made from an older Reel gets it.)
/usr/libexec/PlistBuddy -c "Print :ReelShowsPlex" "$PLIST" >/dev/null 2>&1 || change "Add :ReelShowsPlex bool true"
plutil -lint "$PLIST" >/dev/null
echo "Trial copy: $NAME (local.reel.app.trial)"
