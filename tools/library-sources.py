#!/usr/bin/env python3
"""Run through tools/library-sources.sh."""
import hashlib, os, re, shutil, subprocess, sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "licenses"))
import table  # noqa: E402


def formula(package):
    path = os.path.join(table.brew_opt(), package, ".brew", package.split("@")[0] + ".rb")
    if not os.path.isfile(path):
        path = os.path.join(table.brew_opt(), package, ".brew", package + ".rb")
    if not os.path.isfile(path):
        sys.exit("error: no build recipe at " + path)
    with open(path, encoding="utf-8") as handle:
        return path, handle.read()


def sources(text):
    """The formula's own url and checksum (or git revision): the lines indented by two spaces, not those of blocks inside."""
    url = re.search(r'^  url "([^"]+)"', text, re.MULTILINE)
    checksum = re.search(r'^  sha256 "([0-9a-f]{64})"', text, re.MULTILINE)
    revision = re.search(r'^  url "[^"]+",\s*(?:tag:\s*"[^"]*",\s*)?revision:\s*"([0-9a-f]+)"', text, re.MULTILINE)
    return (url.group(1) if url else None, checksum.group(1) if checksum else None, revision.group(1) if revision else None)


def main():
    arguments = sys.argv[1:]
    if arguments not in ([], ["--download"]):
        sys.exit("usage: tools/library-sources.sh [--download]")
    out = os.path.join(table.ROOT, "dist", "libraries")
    shutil.rmtree(out, ignore_errors=True)
    os.makedirs(os.path.join(out, "recipes"))
    packages = list(dict.fromkeys(r["package"] for r in table.rows() if r["source"]))
    lines = ["Source of the GPL and LGPL libraries in Reel. The build recipes (with any patches they name) are in recipes/.", ""]
    wanted, by_hand = [], []
    for package in packages:
        path, text = formula(package)
        shutil.copyfile(path, os.path.join(out, "recipes", os.path.basename(path)))
        url, checksum, revision = sources(text)
        if not url:
            sys.exit("error: no source address in " + path)
        lines.append("%s %s" % (package, table.version(package)))
        lines.append("  " + url)
        if checksum:
            lines.append("  sha256 " + checksum)
            wanted.append((package, url, checksum))
        else:
            lines.append("  git revision " + (revision or "(see the recipe)"))
            by_hand.append(package)
        lines.append("")
    with open(os.path.join(out, "SOURCES.txt"), "w", encoding="utf-8") as handle:
        handle.write("\n".join(lines))
    print("Listed %d libraries in dist/libraries/SOURCES.txt" % len(packages))
    if "--download" in arguments:
        for package, url, checksum in wanted:
            target = os.path.join(out, url.rsplit("/", 1)[1])
            if subprocess.run(["curl", "--fail", "--location", "--silent", "--show-error", "--proto", "=https", "-o", target, url]).returncode != 0:
                sys.exit("error: could not fetch the source of " + package)
            with open(target, "rb") as handle:
                if hashlib.sha256(handle.read()).hexdigest() != checksum:
                    os.remove(target)
                    sys.exit("error: the source of %s does not match the recipe's checksum" % package)
            print("  fetched " + os.path.basename(target))
    else:
        print("Nothing was downloaded (--download fetches the archives).")
    for package in by_hand:
        print("By hand: %s comes from a git repository; download an archive of the revision in SOURCES.txt." % package)


main()
