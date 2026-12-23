#!/bin/bash
# End-to-end test of the updater, against a server on 127.0.0.1:  tools/update-test/run.sh [case numbers…]
# Reel itself is never started: a stand-in (Host.swift, identifier local.reel.update-test) takes the place of its program in
# a copy of the built bundle. Keys are made here and thrown away; the keychain holds no update key and is not asked for one.
# The run folder (REEL_UPDATE_TEST_WORK) is kept out of Desktop and Documents, because Sparkle's helper runs under launchd
# and would raise a permission prompt there; the processes get a home folder inside it (CFFIXED_USER_HOME and HOME).
set -uo pipefail
cd "$(dirname "$0")/../.."
ROOT="$PWD"
TOOLS="$ROOT/tools/update-test"
WORK="${REEL_UPDATE_TEST_WORK:-${TMPDIR:-/private/tmp}/reel-update-test}"
ID="local.reel.update-test"
SPARKLE="$ROOT/Vendor/Sparkle"
CASES="${*:-1 2 3 4 5 6 7 8 9 10 11 12 13 14 15}"
case "$WORK" in "$HOME/Desktop"*|"$HOME/Documents"*|"$HOME/Downloads"*) echo "error: the run folder must not be in a protected folder" >&2; exit 2 ;; esac
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

# --- What is in ~/Library under the test's name before the run ------------------------------------------------------------
library_entries() {
  local d
  for d in Caches Preferences Preferences/ByHost HTTPStorages "Saved Application State" "Application Support" LaunchAgents Logs WebKit Cookies Containers "Application Scripts"; do
    ls -1d "$HOME/Library/$d/"* 2>/dev/null
  done | grep -i -E 'update-test|sparkle|org\.sparkle' | sort
}
before="$(library_entries)"

our_jobs() { launchctl list 2>/dev/null | awk '{print $3}' | grep -F "$ID" || true; }
[ -z "$(our_jobs)" ] || { echo "error: jobs of an earlier run are still loaded: $(our_jobs)" >&2; exit 2; }

SERVER=""
cleanup() {
  [ -n "$SERVER" ] && kill "$SERVER" 2>/dev/null
  local job p after new
  for job in $(our_jobs); do echo "removing left-over job $job"; launchctl remove "$job" 2>/dev/null; done
  for p in $(pgrep -f "$WORK/" 2>/dev/null); do [ "$p" != "$$" ] && kill "$p" 2>/dev/null; done
  # The preferences are written by the system's settings daemon, in the real home and some seconds late: have it forget the
  # test's domains (unless they were there before the run), so that no file appears after this script has left.
  local domain
  for domain in "$ID" "$ID.updater"; do
    case "$before" in *"/Preferences/$domain.plist"*) ;; *) sleep 2; env -u CFFIXED_USER_HOME defaults delete "$domain" >/dev/null 2>&1; rm -f "$HOME/Library/Preferences/$domain.plist" ;; esac
  done
  after="$(library_entries)"
  new="$(comm -13 <(echo "$before") <(echo "$after") | grep . || true)"
  if [ -n "$new" ]; then
    echo "$new" | while IFS= read -r entry; do
      case "$(basename "$entry")" in
        "$ID"*) echo "removing what the run left: ~${entry#$HOME}"; rm -rf "${entry:?}" ;;
        *) echo "NOTE: new in ~/Library, not under the test's identifier, left alone: ~${entry#$HOME}" ;;
      esac
    done
  else
    echo "~/Library: nothing new under the test's name"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

rm -rf "${WORK:?}"; mkdir -p "$WORK/home/Library/Caches" "$WORK/home/Library/Preferences" "$WORK/www" "$WORK/keys" "$WORK/logs"
WORK="$(cd "$WORK" && pwd -P)"

# --- Keys, server, the built bundle and the stand-in program ----------------------------------------------------------------
echo "▸ Keys, server, build"
PUBLIC="$(swift "$TOOLS/make-key.swift" "$WORK/keys/right")" || exit 1
swift "$TOOLS/make-key.swift" "$WORK/keys/other" >/dev/null || exit 1
python3 -I "$TOOLS/serve.py" "$WORK/www" "$WORK/logs/server.log" "$WORK/port" & SERVER=$!
for i in $(seq 1 100); do [ -s "$WORK/port" ] && break; sleep 0.1; done
PORT="$(cat "$WORK/port")" || exit 1
BASE="http://127.0.0.1:$PORT"
printf 'REPOSITORY=test/test\nPUBLIC_KEY=%s\n' "$PUBLIC" > "$WORK/updates.conf"
# The real build with updates on, so that embed-sparkle.sh, the signing order and check-bundle.sh run as they will for a release.
REEL_APP_OUT="$WORK/base/Reel.app" REEL_UPDATES_CONF="$WORK/updates.conf" ./build-app.sh release > "$WORK/logs/build.log" 2>&1 \
  || { tail -30 "$WORK/logs/build.log"; exit 1; }
grep -E "Updates:|updates on|Sparkle|Autoupdate|Bundle check" "$WORK/logs/build.log"
xcrun swiftc -O -swift-version 5 -parse-as-library -D UPDATE_TEST_HOST -target arm64-apple-macos27.0 -module-name Reel \
  -F "$SPARKLE" -Xfrontend -disable-autolink-framework -Xfrontend Sparkle \
  -Xlinker -weak_framework -Xlinker Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  "$TOOLS/Host.swift" Sources/Reel/Updates/UpdateConfiguration.swift Sources/Reel/Updates/UpdateController.swift Sources/Reel/Updates/UpdateBusy.swift \
  -o "$WORK/host" || exit 1

LOCAL_KEYCHAIN="$HOME/Library/Keychains/local-signing.keychain-db"
HASH="$(security find-identity -p codesigning "$LOCAL_KEYCHAIN" 2>/dev/null | grep '"Local Code Signing"' | grep -o '[0-9A-F]\{40\}' | head -1)"
[ -n "$HASH" ] || { echo "error: the local signing identity is missing" >&2; exit 1; }
PASSWORD="$(tools/signing-password.sh)" || { echo "error: no signing keychain password (.signing-password)" >&2; exit 1; }
security unlock-keychain -p "$PASSWORD" "$LOCAL_KEYCHAIN" 2>/dev/null || true
sign() { codesign --force --options runtime --keychain "$LOCAL_KEYCHAIN" --sign "$HASH" "$@"; }
sign_app() { # inside out, as build-app.sh does
  local app="$1" fw="$1/Contents/Frameworks/Sparkle.framework" lib
  for lib in "$app"/Contents/Frameworks/*.dylib; do sign "$lib" 2>/dev/null || return 1; done
  if [ -d "$fw" ]; then
    sign "$fw/Versions/B/Autoupdate" 2>/dev/null && sign "$fw/Versions/B/Updater.app" 2>/dev/null && sign "$fw" 2>/dev/null || return 1
  fi
  sign --entitlements Resources/Reel.entitlements "$app" 2>/dev/null && codesign --verify --deep --strict "$app"
}
PB=/usr/libexec/PlistBuddy
make_app() { # make_app VERSION DESTINATION
  local v="$1" app="$2" plist="$2/Contents/Info.plist" key
  mkdir -p "$(dirname "$app")"; cp -cR "$WORK/base/Reel.app" "$app"
  cp "$WORK/host" "$app/Contents/MacOS/Reel"
  # Nothing that would make the system offer the stand-in for the owner's files or links.
  rm -rf "${app:?}/Contents/PlugIns"
  for key in CFBundleDocumentTypes CFBundleURLTypes NSServices UTImportedTypeDeclarations UTExportedTypeDeclarations NSAppleScriptEnabled OSAScriptingDefinition NSUserActivityTypes; do
    $PB -c "Delete :$key" "$plist" >/dev/null 2>&1
  done
  $PB -c "Set :CFBundleIdentifier $ID" -c "Set :CFBundleName Reel Update Test" -c "Set :CFBundleVersion $v" -c "Set :CFBundleShortVersionString $v.0" "$plist" || return 1
  $PB -c "Add :LSUIElement bool true" -c "Add :UTHome string $WORK/home" -c "Add :UTLog string $WORK/logs/host.log" "$plist" || return 1
  REEL_UPDATES_CONF="$WORK/updates.conf" REEL_UPDATES_FEED="$BASE/appcast.xml" tools/embed-sparkle.sh "$app" >/dev/null || return 1
  # Sparkle's own progress app gets the test's name too, so that anything it leaves behind carries it.
  $PB -c "Set :CFBundleIdentifier $ID.updater" "$app/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app/Contents/Info.plist" || return 1
  sign_app "$app"
}
in_home() { env CFFIXED_USER_HOME="$WORK/home" HOME="$WORK/home" "$@"; }
make_feed() { # make_feed NAME VERSION: www/NAME holds a rightly signed feed and archive of build VERSION
  local dir="$WORK/www/$1"
  mkdir -p "$dir"; cp -c "$WORK/zips/$2/Reel.zip" "$dir/Reel.zip"
  printf '# Changes\n\n- Fixed: the SAFEWORD of this test.\n' > "$dir/Reel.md"
  in_home "$SPARKLE/bin/generate_appcast" --ed-key-file "$WORK/keys/right" --download-url-prefix "$BASE/" --embed-release-notes \
    --maximum-versions 1 --maximum-deltas 0 -o "$dir/appcast.xml" "$dir" >> "$WORK/logs/appcast.log" 2>&1 || return 1
  rm -f "$dir/Reel.md"
}
echo "▸ Bundles and feeds"
make_app 100 "$WORK/v100/Reel.app" || { echo "error: could not make the stand-in" >&2; exit 1; }
for v in 99 101; do
  make_app "$v" "$WORK/v$v/Reel.app" || exit 1
  mkdir -p "$WORK/zips/$v"; ditto -c -k --sequesterRsrc --keepParent "$WORK/v$v/Reel.app" "$WORK/zips/$v/Reel.zip" || exit 1
done
mkdir -p "$WORK/zips/100"; ditto -c -k --sequesterRsrc --keepParent "$WORK/v100/Reel.app" "$WORK/zips/100/Reel.zip"
make_feed good 101 && make_feed same 100 && make_feed older 99 || { tail -20 "$WORK/logs/appcast.log"; exit 1; }
"$SPARKLE/bin/sign_update" --ed-key-file "$WORK/keys/right" --verify "$WORK/www/good/appcast.xml" || exit 1
cp "$WORK/www/good/appcast.xml" "$WORK/logs/good-appcast.xml"
forge() { # forge NAME FROM HOW
  cp -cR "$WORK/www/$2" "$WORK/www/$1"
  python3 -I "$TOOLS/forge-feed.py" "$3" "$WORK/www/$1" "$SPARKLE/bin/sign_update" "$WORK/keys/right" "$WORK/keys/other"
}
forge zip-byte good zip-byte && forge zip-key good zip-other-key && forge feed-key good feed-other-key && forge feed-unsigned good feed-unsigned \
  && forge notes good notes-word && forge claims older claims-102 && forge other-app good other-app || exit 1

# --- Running a case ------------------------------------------------------------------------------------------------------
PASSED=0; FAILED=0; APP=""; HOSTPID=""
tree_hash() { (cd "$1" && { find . -type f -print0 | sort -z | xargs -0 shasum; find . -type l -exec sh -c 'echo "$1 -> $(readlink "$1")"' _ {} \; | sort; } | shasum | cut -d' ' -f1); }
fresh() { # fresh CASE FEED [SOURCE_APP]: a new copy of build 100, a clean home and log
  local job
  for job in $(our_jobs); do echo "  (removing a job the last case left: $job)"; launchctl remove "$job" 2>/dev/null; done
  rm -rf "${WORK:?}/home/Library/Caches" "${WORK:?}/home/Library/Preferences"; mkdir -p "$WORK/home/Library/Caches" "$WORK/home/Library/Preferences"
  APP="$WORK/case$1/Reel.app"; rm -rf "${WORK:?}/case$1"; mkdir -p "$WORK/case$1"; cp -cR "${3:-$WORK/v100/Reel.app}" "$APP"
  echo "$2" > "$WORK/www/current"; rm -f "$WORK/www/cut"
  : > "$WORK/logs/host.log"; : > "$WORK/logs/server.log"
  HASH_BEFORE="$(tree_hash "$APP")"
}
run_host() { # run_host MODE: starts the stand-in and waits for that process to end
  in_home "$APP/Contents/MacOS/Reel" "$1" >> "$WORK/logs/stdout.log" 2>&1 & HOSTPID=$!
  local i
  for i in $(seq 1 1000); do kill -0 "$HOSTPID" 2>/dev/null || break; sleep 0.1; done
  if kill -0 "$HOSTPID" 2>/dev/null; then echo "  the stand-in did not end"; kill "$HOSTPID"; fi
  wait "$HOSTPID"; HOSTEXIT=$?
}
settle() { # until the helpers are gone (at most 30 s)
  local i
  for i in $(seq 1 100); do [ -z "$(our_jobs)" ] && return 0; sleep 0.3; done
  echo "  helpers still loaded after 30 s: $(our_jobs)"
}
version_on_disk() { $PB -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist"; }
logged() { grep -q -E "$1" "$WORK/logs/host.log"; }
asked() { grep -c -E " $1\$" "$WORK/logs/server.log" || true; }
WHY=""
need() { # need "what" command…
  local what="$1"; shift
  "$@" || WHY="$WHY; $what"
}
same_bundle() { [ "$(tree_hash "$APP")" = "$HASH_BEFORE" ] && [ "$(version_on_disk)" = 100 ]; }
installed() { [ "$(version_on_disk)" = 101 ] && codesign --verify --deep --strict "$APP"; }
verdict() { # verdict NUMBER NAME
  cp "$WORK/logs/host.log" "$WORK/logs/case$1.host.log"; cp "$WORK/logs/server.log" "$WORK/logs/case$1.server.log"
  if [ -z "$WHY" ]; then echo "  PASS  $1 $2"; PASSED=$((PASSED + 1)); else
    echo "  FAIL  $1 $2: ${WHY#; }"; FAILED=$((FAILED + 1)); sed 's/^/        /' "$WORK/logs/host.log"; sed 's/^/        server: /' "$WORK/logs/server.log"
  fi
  WHY=""
}
prompted() { # a permission question from the system about the stand-in or Sparkle's helpers
  /usr/bin/log show --last 3m --style compact --predicate 'subsystem == "com.apple.TCC"' 2>/dev/null \
    | grep -i -E 'update-test|Autoupdate|sparkle' | grep -i -E 'AUTHREQ_PROMPTING|Prompting policy.*(allow|deny)|SystemPolicyAppBundles|kTCCServiceSystemPolicy'
}
downgrade_refused() { # the driver only hears "failed to start installer"; Sparkle's reason is in the system log
  /usr/bin/log show --last 1m --style compact --predicate 'subsystem == "org.sparkle-project.Sparkle"' 2>/dev/null | grep -c "Refusing to downgrade app from version 100 to 99" >/dev/null
}
waitfor() { local i; for i in $(seq 1 150); do logged "$1" && return 0; sleep 0.2; done; return 1; }

refusal() { # refusal NUMBER NAME FEED REASON ARCHIVE_REQUESTS(0 or any)
  fresh "$1" "$3"; run_host --check; settle
  need "no reason logged ($4)" logged "$4"
  need "bundle changed" same_bundle
  [ "$5" = 0 ] && need "the archive was requested" [ "$(asked Reel.zip)" = 0 ]
  need "the old process did not end by itself" [ "$HOSTEXIT" = 0 ]
  verdict "$1" "$2"
}

echo "▸ Cases (run folder $WORK)"
CASE1=no
for n in $CASES; do
  case "$n" in
    1) fresh 1 good; run_host --check; need "not reopened as 101" waitfor "v101 reopened"; settle
       need "old process exit $HOSTEXIT" [ "$HOSTEXIT" = 0 ]; need "not installed or not verifying" installed
       need "not asked to quit the normal way" logged "v100 asked to quit"
       verdict 1 "build 100 finds 101, installs, reopens"; [ "$FAILED" = 0 ] && CASE1=yes
       P="$(prompted)"; if [ -n "$P" ]; then echo "STOP: the system's permission log mentions the test:"; echo "$P" | head -20; exit 3; fi ;;
    2) fresh 2 same; run_host --check; settle
       need "no 'up to date'" logged "not found"; need "archive requested" [ "$(asked Reel.zip)" = 0 ]; need "bundle changed" same_bundle
       verdict 2 "same version: up to date" ;;
    3) fresh 3 good; run_host --busy-then-finish; need "not reopened as 101" waitfor "v101 reopened"; settle
       need "not told why" logged "told: Reel is still recording"; need "window not taken away" logged "dismissed"; need "did not stay open while busy" logged "still open waiting=true disk=100"
       need "quit before the work was finished" [ "$(grep -n 'asked to quit' "$WORK/logs/host.log" | head -1 | cut -d: -f1)" -gt "$(grep -n 'work finished' "$WORK/logs/host.log" | head -1 | cut -d: -f1)" ]
       need "not installed" installed
       verdict 3 "Install while busy, then finished" ;;
    4) fresh 4 good; run_host --busy-then-quit
       need "not told why" logged "told: Reel is still recording"; need "the bundle was touched while Reel ran" logged "still open waiting=true disk=100"; settle; sleep 5
       need "not installed after the quit" installed
       echo "        reopened after that quit: $(logged 'reopened' && echo yes || echo no)"
       verdict 4 "Install while busy, then quit" ;;
    5) refusal 5 "one byte of the archive changed" zip-byte "error .*(improperly signed|signature|validat)" any
       logged "unpacking" && echo "        (unpacking was announced)" ;;
    6) refusal 6 "archive signed with another key" zip-key "error .*(improperly signed|signature|validat)" any ;;
    7) refusal 7 "feed signed with another key" feed-key "error .*feed is improperly signed" 0 ;;
    8) refusal 8 "feed without a signature" feed-unsigned "error .*feed is improperly signed" 0 ;;
    9) refusal 9 "one word of the notes changed" notes "error .*feed is improperly signed" 0 ;;
    10) fresh 10 older; run_host --check; settle
        need "an older build was not refused" logged "not found"; need "archive requested" [ "$(asked Reel.zip)" = 0 ]; need "bundle changed" same_bundle
        verdict 10 "feed offers build 99" ;;
    11) fresh 11 claims; run_host --check; settle
        need "no error" logged "error "; need "bundle changed" same_bundle
        sleep 2; need "not refused as a downgrade" downgrade_refused
        verdict 11 "feed says 102, the archive holds 99" ;;
    12) fresh 12 other-app; run_host --check; settle
        need "no refusal logged" logged "error |not found"; need "bundle changed" same_bundle; need "archive requested" [ "$(asked Reel.zip)" = 0 ]
        verdict 12 "feed of another app" ;;
    13) fresh 13 good; : > "$WORK/www/cut"; run_host --retry; need "not reopened as 101" waitfor "v101 reopened"; settle
        need "no error for the cut download" logged "v100 error "; need "archive not asked for twice" [ "$(asked Reel.zip)" = 2 ]; need "second try did not install" installed
        verdict 13 "download cut, second try" ;;
    14) for variant in empty-key empty-feed isolated isolated-after-start; do
          fresh 14 good; mode=--check
          case "$variant" in
            empty-key) $PB -c 'Set :SUPublicEDKey ""' "$APP/Contents/Info.plist"; sign_app "$APP" ;;
            empty-feed) $PB -c 'Set :SUFeedURL ""' "$APP/Contents/Info.plist"; sign_app "$APP" ;;
            *) mode="--$variant" ;;
          esac
          run_host "$mode"; settle
          need "$variant: the server was asked" [ ! -s "$WORK/logs/server.log" ]
          if [ "$variant" = isolated-after-start ]; then need "$variant: never started" logged "started"; else need "$variant: an updater was made" logged "no updater"; fi
          need "$variant: did not end cleanly" [ "$HOSTEXIT" = 0 ]
          verdict 14 "no request: $variant"
        done ;;
    15) fresh 15 good; rm -rf "${APP:?}/Contents/Frameworks/Sparkle.framework"; sign_app "$APP"; run_host --check
        need "did not start without the framework" [ "$HOSTEXIT" = 0 ]; need "an updater was made" logged "no updater"; need "the server was asked" [ ! -s "$WORK/logs/server.log" ]
        verdict 15 "framework removed" ;;
  esac
done
case " $CASES " in *" 5 "*|*" 6 "*|*" 7 "*|*" 8 "*|*" 9 "*|*" 11 "*|*" 12 "*)
  [ "$CASE1" = yes ] || { echo "Refusals prove nothing without case 1 passing in the same run."; FAILED=$((FAILED + 1)); } ;;
esac
echo "Update test: $PASSED passed, $FAILED failed"
[ "$FAILED" = 0 ]
