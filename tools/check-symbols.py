#!/usr/bin/env python3
"""Can every bundled library start on the oldest macOS the app says it runs on?

    tools/check-symbols.py Reel.app [--sdks FOLDER]

Homebrew builds its libraries for the macOS of the day, so one may be made for a newer macOS than the app's LSMinimumSystemVersion.
That alone does no harm; a system function that the older macOS lacks would stop Reel at launch there. For each such library the system
functions it needs are looked up in the SDK of the app's minimum version. Prints one line per finding: "missing …" (exit 1) or
"unchecked …" (exit 0: that SDK is not installed, or it does not describe a library).
"""
import glob
import os
import plistlib
import re
import subprocess
import sys

SDKS = ["/Library/Developer/CommandLineTools/SDKs", "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs"]


def number(text):
    parts = [int(p) for p in re.findall(r"\d+", text)[:3]]
    return tuple(parts + [0] * (3 - len(parts)))


def output(*command):
    return subprocess.run(command, capture_output=True, text=True, errors="replace").stdout


def minimum(library):
    """The macOS a library was built for; None when it does not say."""
    found = re.search(r"\bminos (\S+)", output("otool", "-l", library)) or re.search(r"LC_VERSION_MIN_MACOSX[^\n]*\n[^\n]*\n\s*version (\S+)", output("otool", "-l", library))
    return found.group(1) if found else None


def needed(library):
    """Library name -> the functions taken from it. Weak ones are left out: a missing one does not stop the launch."""
    result = {}
    for line in output("nm", "-um", library).splitlines():
        found = re.search(r"(\bweak )?external (\S+) \(from (\S+)\)", line)
        if found and not found.group(1):
            result.setdefault(found.group(3), set()).add(found.group(2))
    return result


def described(sdk, source):
    """Every name in the SDK's description of a system library; None when it has none."""
    files = [f for f in glob.glob(os.path.join(glob.escape(sdk), "usr/lib", source + "*.tbd")) if re.match(re.escape(source) + r"(\.[\w.]*)?\.tbd$", os.path.basename(f))]
    files += glob.glob(os.path.join(glob.escape(sdk), "System/Library/*Frameworks", source + ".framework", source + ".tbd"))
    names = set()
    for name in files:
        with open(name, errors="replace") as handle:
            names.update(re.findall(r"[_$A-Za-z][\w$.]*", handle.read()))
    return names if files else None


def main():
    arguments = sys.argv[1:]
    sdks = SDKS
    if "--sdks" in arguments:
        at = arguments.index("--sdks")
        sdks = [arguments[at + 1]]
        del arguments[at:at + 2]
    app = arguments[0] if arguments else "Reel.app"
    with open(os.path.join(app, "Contents/Info.plist"), "rb") as handle:
        oldest = plistlib.load(handle).get("LSMinimumSystemVersion", "0")
    libraries = [f for f in sorted(glob.glob(os.path.join(glob.escape(app), "Contents/Frameworks/*.dylib"))) if not os.path.islink(f)]
    newer = [(f, minimum(f)) for f in libraries]
    newer = [(f, built) for f, built in newer if built and number(built) > number(oldest)]
    if not newer:
        return 0
    wanted = "MacOSX%d.%d.sdk" % number(oldest)[:2]
    sdk = next((os.path.join(folder, wanted) for folder in sdks if os.path.isdir(os.path.join(folder, wanted))), None)
    bundled = {os.path.basename(f).split(".")[0] for f in libraries}
    failed = False
    for library, built in newer:
        name = os.path.basename(library)
        if sdk is None:
            print("unchecked: %s was built for macOS %s, the app says %s, and %s is not installed" % (name, built, oldest, wanted))
            continue
        for source, functions in sorted(needed(library).items()):
            if source.split(".")[0] in bundled:
                continue
            known = described(sdk, source)
            if known is None:
                print("unchecked: %s needs %s, which %s does not describe" % (name, source, wanted))
                continue
            missing = sorted(f for f in functions if f not in known and re.sub(r"^_OBJC_(CLASS|METACLASS|EHTYPE)_\$_", "", f) not in known)
            if missing:
                failed = True
                print("missing: %s (built for macOS %s) needs %s from %s, which macOS %s does not have" % (name, built, ", ".join(missing[:5]), source, oldest))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
