#!/usr/bin/env python3
"""tools/export-source.py OUT_DIR [--archive FILE.tar.xz --prefix NAME]
   tools/export-source.py --manifest FILE     only lists the files that would be copied, with their checksums

Copies what may be published, from an allow list, into a new folder OUT_DIR, and checks the copy with check-private.py.
The archive carries no account names or numbers. Nothing else in the project folder is ever copied.
The exported Resources/updates.conf is empty: a copy that somebody builds from the source has no updater.
"""
import argparse, hashlib, os, shutil, subprocess, sys, tarfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ALLOW = ["Package.swift", "Sources", "Tests", "Resources", "Vendor", "tools", "docs/FEATURES.md", "build-app.sh", "package.sh",
         "test.sh", "README.md", "CHANGELOG.md", "LICENSE", ".gitignore"]
REQUIRED = ["Package.swift", "Sources", "README.md", "LICENSE", "build-app.sh"]
# ship.sh installs into the maintainer's Applications folder; Vendor/ffmpeg is built from tools/ffmpeg.
LEFT_OUT = {os.path.join("tools", "ship.sh"), os.path.join("Vendor", "ffmpeg")}


def ignored(folder, names):
    relative = os.path.relpath(folder, ROOT)
    return [n for n in names if n in (".DS_Store", "__pycache__", ".build", ".git", ".swiftpm") or n.endswith(".pyc")
            or os.path.normpath(os.path.join(relative, n)) in LEFT_OUT]


def project_files():
    """Every file that would be copied, as paths relative to the project."""
    found = []
    for name in ALLOW:
        source = os.path.join(ROOT, name)
        if os.path.isfile(source):
            found.append(name)
        for folder, dirs, names in os.walk(source):
            dirs[:] = [d for d in dirs if d not in ignored(folder, dirs)]
            links = [d for d in dirs if os.path.islink(os.path.join(folder, d))]
            skipped = set(ignored(folder, names))
            found += [os.path.relpath(os.path.join(folder, n), ROOT) for n in names + links if n not in skipped]
    return sorted(found)


def checksums():
    """path -> checksum of the project's files (of the target, for a link)."""
    sums = {}
    for name in project_files():
        path = os.path.join(ROOT, name)
        if os.path.islink(path):
            data = os.readlink(path).encode()
        else:
            with open(path, "rb") as handle:
                data = handle.read()
        sums[name] = hashlib.sha256(data).hexdigest()
    return sums


def anonymous(info):
    info.uid = info.gid = 0
    info.uname = info.gname = ""
    info.pax_headers = {}
    return info


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("out", nargs="?")
    parser.add_argument("--manifest")
    parser.add_argument("--archive")
    parser.add_argument("--prefix", default="Reel-source")
    args = parser.parse_args()
    if args.manifest:
        with open(args.manifest, "w", encoding="utf-8") as handle:
            handle.write("".join("%s  %s\n" % (value, name) for name, value in checksums().items()))
        return 0
    if not args.out:
        parser.error("OUT_DIR is missing")
    if os.path.exists(args.out):
        sys.exit("error: %s exists already" % args.out)
    missing = [n for n in REQUIRED if not os.path.exists(os.path.join(ROOT, n))]
    if missing:
        sys.exit("error: missing from the project: " + ", ".join(missing))
    os.makedirs(args.out)
    for name in ALLOW:
        source, target = os.path.join(ROOT, name), os.path.join(args.out, name)
        if os.path.isdir(source):
            shutil.copytree(source, target, symlinks=True, ignore=ignored)
        elif os.path.isfile(source):
            os.makedirs(os.path.dirname(target), exist_ok=True)
            shutil.copy2(source, target)
    updates = os.path.join(args.out, "Resources", "updates.conf")
    if os.path.isfile(updates):
        with open(updates, "w", encoding="utf-8") as handle:
            handle.write("REPOSITORY=\nPUBLIC_KEY=\n")
    check = subprocess.run([sys.executable, "-B", os.path.join(ROOT, "tools", "check-private.py"), "export", args.out])
    if check.returncode != 0:
        print("error: the export holds private data (listed above); nothing was packed", file=sys.stderr)
        return 1
    if args.archive:
        with tarfile.open(args.archive, "w:xz", preset=6) as tar:
            tar.add(args.out, arcname=args.prefix, filter=anonymous)
    return 0


if __name__ == "__main__":
    sys.exit(main())
