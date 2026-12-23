#!/bin/bash
# Creates a local code-signing identity so every rebuild carries the same
# signature. macOS ties privacy grants (Full Disk Access) to the signing
# certificate, so with this identity the grant survives rebuilds; with
# ad-hoc signing it is lost every time.
#
# The identity lives in its own keychain, kept unlocked, and is never
# trusted system-wide: it only proves "built on this Mac". codesign accepts
# it as is (the designated requirement becomes `certificate leaf = H"…"`,
# which is what makes the grant stable).
#
#   tools/make-signing-identity.sh          # idempotent
#   tools/make-signing-identity.sh --remove # delete the keychain again
set -euo pipefail

KEYCHAIN="$HOME/Library/Keychains/local-signing.keychain-db"
NAME="Local Code Signing"
# The password lets codesign use the keychain from scripts without a prompt (an empty one does not: codesign hangs
# waiting for keychain access). It is never written in a script: it comes from REEL_SIGNING_PASSWORD or the private file
# .signing-password in the project folder, and a new keychain gets a random one, saved there.
PASSWORD_FILE="$(cd "$(dirname "$0")/.." && pwd)/.signing-password"

if [ "${1:-}" = "--remove" ]; then
  [ -f "$KEYCHAIN" ] && security delete-keychain "$KEYCHAIN" && echo "Removed $KEYCHAIN"
  exit 0
fi

# (grep without -q: with pipefail, an early exit would SIGPIPE `security`
# and make an existing identity look missing.)
if [ -f "$KEYCHAIN" ] && security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null | grep "\"$NAME\"" >/dev/null; then
  echo "Identity \"$NAME\" already exists in $KEYCHAIN"
  security find-identity -p codesigning "$KEYCHAIN" | grep "$NAME"
  exit 0
fi

if ! PASSWORD="$("$(dirname "$0")/signing-password.sh")"; then
  if [ -f "$KEYCHAIN" ]; then
    echo "error: $KEYCHAIN exists; put its password in .signing-password or REEL_SIGNING_PASSWORD" >&2
    exit 1
  fi
  PASSWORD="$(openssl rand -hex 24)"
  (umask 077; printf '%s\n' "$PASSWORD" > "$PASSWORD_FILE")
  echo "Wrote a new keychain password to $PASSWORD_FILE (keep it private)"
fi

TMP="$(mktemp -d)"
# Only for the file that carries the new key into the keychain a few lines below.
P12="$(openssl rand -hex 12)"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/ext.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = v3
prompt = no
[dn]
CN = $NAME
[v3]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
CNF
openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -config "$TMP/ext.cnf" 2>/dev/null
# OpenSSL 3 defaults to PKCS12 ciphers the macOS keychain importer rejects
# ("MAC verification failed"); -legacy fixes that. LibreSSL has no -legacy
# flag and needs none.
openssl pkcs12 -export -legacy -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -out "$TMP/id.p12" \
  -passout "pass:$P12" -name "$NAME" 2>/dev/null \
|| openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -out "$TMP/id.p12" \
  -passout "pass:$P12" -name "$NAME" 2>/dev/null

if [ ! -f "$KEYCHAIN" ]; then
  security create-keychain -p "$PASSWORD" "$KEYCHAIN"
fi
security set-keychain-settings "$KEYCHAIN"          # never auto-lock
security unlock-keychain -p "$PASSWORD" "$KEYCHAIN"
security import "$TMP/id.p12" -k "$KEYCHAIN" -P "$P12" -T /usr/bin/codesign -T /usr/bin/security -A >/dev/null
# Lets codesign use the key without an interactive access prompt.
security set-key-partition-list -S "apple-tool:,apple:,codesign:" -s -k "$PASSWORD" "$KEYCHAIN" >/dev/null

echo "Created \"$NAME\" in $KEYCHAIN"
security find-identity -p codesigning "$KEYCHAIN" | grep "$NAME"
echo "Rebuild with ./build-app.sh; grant Full Disk Access once more and it will stick from now on."
