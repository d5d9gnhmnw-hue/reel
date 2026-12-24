#!/usr/bin/env python3
"""Run through tools/library-sources.sh."""
import hashlib, os, re, shutil, subprocess, sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "licenses"))
import table  # noqa: E402


def own_recipe(package):
    """The folder with Reel's own build recipe and patches, when the package in the app was built with it."""
    if package == "ffmpeg" and os.path.isfile(os.path.join(table.folder(package), "VERSION")):
        return os.path.join(table.ROOT, "tools", "ffmpeg")
    return None


def formula(package):
    own = own_recipe(package)
    if own:
        with open(os.path.join(own, "SOURCE"), encoding="utf-8") as handle:
            return os.path.join(own, "SOURCE"), handle.read()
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


def digest(path):
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()


def addresses(text, url):
    """The recipe's address first (GNU's own server instead of its mirrors, some of which have bad certificates), then its mirrors."""
    found = [url] + re.findall(r'^  mirror "([^"]+)"', text, re.MULTILINE)
    return list(dict.fromkeys(re.sub(r"^https?://ftpmirror\.gnu\.org/(?:gnu/)?", "https://ftp.gnu.org/gnu/", u) for u in found))


def fetch(places, target, checksum):
    for place in places:
        part = target + ".part"
        got = subprocess.run(["curl", "--fail", "--location", "--silent", "--show-error", "--proto", "=https", "--max-time", "600", "-o", part, place]).returncode == 0
        if got and digest(part) == checksum:
            os.replace(part, target)
            return True
        if got:
            print("  not what the recipe names: " + place, file=sys.stderr)
        if os.path.exists(part):
            os.remove(part)
    return False


def main():
    arguments = sys.argv[1:]
    if arguments not in ([], ["--download"]):
        sys.exit("usage: tools/library-sources.sh [--download]")
    out = os.path.join(table.ROOT, "dist", "libraries")
    # Archives that are here already stay: package.sh keeps this folder, and nothing is fetched twice.
    shutil.rmtree(os.path.join(out, "recipes"), ignore_errors=True)
    os.makedirs(os.path.join(out, "recipes"))
    packages = list(dict.fromkeys(r["package"] for r in table.rows() if r["source"]))
    lines = ["Source of the GPL and LGPL libraries in Reel. The build recipes (with any patches they name) are in recipes/.", ""]
    wanted, by_hand = [], []
    for package in packages:
        path, text = formula(package)
        if own_recipe(package):
            shutil.copytree(own_recipe(package), os.path.join(out, "recipes", package))
        else:
            shutil.copyfile(path, os.path.join(out, "recipes", os.path.basename(path)))
        url, checksum, revision = sources(text)
        if not url:
            sys.exit("error: no source address in " + path)
        lines.append("%s %s" % (package, table.version(package)))
        lines.append("  " + url)
        if own_recipe(package):   # a change of the patches alone also changes this list, so that the sources are published again
            with open(os.path.join(table.folder(package), "RECIPE"), encoding="utf-8") as handle:
                lines.append("  built with recipes/%s (checksum %s)" % (package, handle.read().strip()))
        if checksum:
            lines.append("  sha256 " + checksum)
            wanted.append((package, addresses(text, url), checksum))
        else:
            lines.append("  git revision " + (revision or "(see the recipe)"))
            by_hand.append(package)
        lines.append("")
    with open(os.path.join(out, "SOURCES.txt"), "w", encoding="utf-8") as handle:
        handle.write("\n".join(lines))
    print("Listed %d libraries in dist/libraries/SOURCES.txt" % len(packages))
    if "--download" in arguments:
        for package, places, checksum in wanted:
            target = os.path.join(out, places[0].rsplit("/", 1)[1])
            if os.path.isfile(target) and digest(target) == checksum:
                print("  is here already: " + os.path.basename(target))
            elif fetch(places, target, checksum):
                print("  fetched " + os.path.basename(target))
            else:
                sys.exit("error: could not fetch the source of %s (or it does not match the recipe's checksum)" % package)
    else:
        print("Nothing was downloaded (--download fetches the archives).")
    for package in by_hand:
        print("By hand: %s comes from a git repository; download an archive of the revision in SOURCES.txt." % package)


main()
