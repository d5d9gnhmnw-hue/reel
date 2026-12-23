#!/usr/bin/env python3
"""Spoils a signed feed or archive in one chosen way.  forge-feed.py HOW FOLDER SIGN_UPDATE KEY OTHER_KEY
FOLDER holds appcast.xml and Reel.zip, both rightly signed. Where the feed is changed and the case is about something else,
it is signed again with the right key."""
import os, re, subprocess, sys

how, folder, sign, key, other = sys.argv[1:6]
feed = os.path.join(folder, "appcast.xml")
archive = os.path.join(folder, "Reel.zip")


def read():
    with open(feed, "r", encoding="utf-8") as f:
        return f.read()


def write(text):
    with open(feed, "w", encoding="utf-8") as f:
        f.write(text)


def unsigned(text):
    out = re.sub(r"\n?<!--\s*sparkle-signatures:.*?-->\s*", "\n", text, flags=re.S)
    assert out != text, "no signature block found"
    return out


def sign_feed(with_key):
    subprocess.run([sign, "--ed-key-file", with_key, feed], check=True, stdout=subprocess.DEVNULL)


def change(pattern, replacement):
    text = unsigned(read())
    out, n = re.subn(pattern, replacement, text)
    assert n >= 1, "nothing matched " + pattern
    write(out)
    sign_feed(key)


if how == "zip-byte":
    with open(archive, "r+b") as f:
        f.seek(os.path.getsize(archive) // 2)
        b = f.read(1)
        f.seek(-1, 1)
        f.write(bytes([b[0] ^ 1]))
elif how == "zip-other-key":
    made = subprocess.run([sign, "--ed-key-file", other, "-p", archive], check=True, capture_output=True, text=True).stdout.strip()
    change(r'sparkle:edSignature="[^"]*"', 'sparkle:edSignature="%s"' % made)
elif how == "feed-other-key":
    write(unsigned(read()))
    sign_feed(other)
elif how == "feed-unsigned":
    write(unsigned(read()))
elif how == "notes-word":
    text = read()
    assert "SAFEWORD" in text
    write(text.replace("SAFEWORD", "EVILWORD"))
elif how == "claims-102":
    change(r"<sparkle:version>99</sparkle:version>", "<sparkle:version>102</sparkle:version>")
elif how == "other-app":
    change(r"local\.reel\.update-test(?=</sparkle:bundleIdentifier>)", "local.reel.update-other")
else:
    sys.exit("unknown case " + how)
