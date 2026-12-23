#!/bin/bash
# package.sh with updates off, on and wrong:  tools/update-test/package-check.sh
# The app is built outside the project (REEL_APP_OUT: nothing is registered); dist/ of this copy is rewritten and removed.
set -uo pipefail
cd "$(dirname "$0")/../.."
[ -e dist ] && { echo "error: dist/ exists here; run this in a copy of the project without one" >&2; exit 2; }
T="$(mktemp -d "${TMPDIR:-/tmp}/reel-package-check.XXXXXX")"
trap 'rm -rf "${T:?}" dist' EXIT
FAILS=0
check() { local what="$1"; shift; if "$@"; then echo "  ok    $what"; else echo "  FAIL  $what"; FAILS=$((FAILS + 1)); fi; }
has() { grep -q -- "$1" "$2"; }
sparkle_in_zip() { unzip -l dist/Reel.zip | grep -c 'Frameworks/Sparkle.framework/' >/dev/null; }
package() { REEL_APP_OUT="$T/Reel.app" REEL_UPDATES_CONF="$1" ./package.sh --skip-tests > "$T/log" 2>&1; }

printf 'REPOSITORY=\nPUBLIC_KEY=\n' > "$T/off.conf"
check "off: packages" package "$T/off.conf"
check "off: says so" has "Updates: off" "$T/log"
check "off: zip, dmg and sums" test -s dist/Reel.zip -a -s dist/Reel.dmg -a -s dist/SHA256SUMS
check "off: no framework in the zip" eval '! sparkle_in_zip'
rm -rf dist
printf 'REPOSITORY=test/test\nPUBLIC_KEY=%s\n' "$(head -c 32 /dev/urandom | base64)" > "$T/on.conf"
check "on: packages" package "$T/on.conf"
check "on: says so" has "Updates: on" "$T/log"
check "on: framework in the zip" sparkle_in_zip
check "on: sums match" eval '(cd dist && shasum -c SHA256SUMS >/dev/null)'
rm -rf dist
printf 'REPOSITORY=test/test\nPUBLIC_KEY=wrong\n' > "$T/bad.conf"
check "wrong key: fails" eval '! package "$T/bad.conf"'
check "wrong key: says why" has "PUBLIC_KEY is not a public key" "$T/log"
check "wrong key: nothing packaged" test ! -e dist
[ "$FAILS" -eq 0 ] && echo "Package check passed" || { echo "Package check FAILED ($FAILS)"; tail -20 "$T/log"; exit 1; }
