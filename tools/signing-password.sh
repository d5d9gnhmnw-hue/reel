#!/bin/bash
# Prints the password of the local signing keychain: REEL_SIGNING_PASSWORD, or the first line of .signing-password in the
# project folder (never exported or published). Exits 1 when neither is set.
if [ -n "${REEL_SIGNING_PASSWORD:-}" ]; then printf '%s' "$REEL_SIGNING_PASSWORD"; exit 0; fi
FILE="$(cd "$(dirname "$0")/.." && pwd)/.signing-password"
[ -s "$FILE" ] || exit 1
head -n 1 "$FILE" | tr -d '\r\n'
