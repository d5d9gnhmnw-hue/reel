#!/usr/bin/env python3
"""Run through tools/publish.sh.

The dry run prepares dist/publish/; --yes uploads exactly those files and makes nothing again.
The update feed is signed with the key in the login keychain (account "ed25519", the name generate_keys gives it); REEL_UPDATE_KEY_FILE names a key file
instead (the tests use a throwaway one). Nothing is uploaded without --yes, and never while anything is wrong.
"""
import hashlib, json, os, plistlib, re, shutil, subprocess, sys, tarfile, tempfile, time
import xml.etree.ElementTree as ET

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DIST = os.path.join(ROOT, "dist")
OUT = os.path.join(DIST, "publish")
RELEASE = os.path.join(OUT, "release")
READY = os.path.join(OUT, "ready.json")  # written by a dry run that found nothing wrong
PUBLISHED = os.path.join(ROOT, ".published-files")  # the source files of the last release that was seen public
BIN = os.path.join(ROOT, "Vendor", "Sparkle", "bin")
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
BUNDLE_ID = "local.reel.app"
ACCOUNT = "ed25519"


class Refused(Exception):
    pass


MAYBE_PUBLIC = ("The release may already be public, in whole or in part: look at the repository's Releases page, add the files "
                "that are missing there, then run tools/publish.sh --check.")


def run(*command, **options):
    return subprocess.run(list(command), capture_output=True, text=True, **options)


def plist(path):
    with open(path, "rb") as handle:
        return plistlib.load(handle)


def digest(path):
    sha = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            sha.update(block)
    return sha.hexdigest()


def configuration():
    values = {}
    with open(os.path.join(ROOT, "Resources", "updates.conf"), encoding="utf-8") as handle:
        for line in handle:
            key, separator, value = line.strip().partition("=")
            if separator and not key.startswith("#"):
                values[key] = value.strip()
    return values.get("REPOSITORY", ""), values.get("PUBLIC_KEY", "")


def signing_arguments():
    key_file = os.environ.get("REEL_UPDATE_KEY_FILE")
    return ["--ed-key-file", key_file] if key_file else ["--account", ACCOUNT]


def signer_public_key():
    key_file = os.environ.get("REEL_UPDATE_KEY_FILE")
    if key_file:
        result = run("xcrun", "swift", os.path.join(ROOT, "tools", "public-key.swift"), key_file)
    else:
        result = run(os.path.join(BIN, "generate_keys"), "--account", ACCOUNT, "-p")
    if result.returncode != 0:
        raise Refused("the update signing key cannot be read")
    return result.stdout.strip()


def release_notes(version):
    result = run(sys.executable, "-B", os.path.join(ROOT, "tools", "release-notes.py"), version, os.path.join(ROOT, "CHANGELOG.md"))
    if result.returncode != 0:
        raise Refused(result.stderr.strip().replace("error: ", ""))
    return result.stdout


def check_app(temporary, version, build):
    """The app inside dist/Reel.zip is the one that goes out: its version, signature and contents are checked."""
    for name in ("Reel.dmg", "Reel.zip", "SHA256SUMS"):
        if not os.path.isfile(os.path.join(DIST, name)):
            raise Refused("dist/%s is missing (run tools/ship.sh or ./package.sh)" % name)
    sums = run("shasum", "-a", "256", "-c", "SHA256SUMS", cwd=DIST)
    if sums.returncode != 0 or "Reel.dmg" not in sums.stdout or "Reel.zip" not in sums.stdout:
        raise Refused("dist/ and dist/SHA256SUMS disagree; package again")
    if run("ditto", "-x", "-k", os.path.join(DIST, "Reel.zip"), temporary).returncode != 0:
        raise Refused("dist/Reel.zip cannot be unpacked")
    app = os.path.join(temporary, "Reel.app")
    info = plist(os.path.join(app, "Contents", "Info.plist"))
    have = (info.get("CFBundleShortVersionString"), info.get("CFBundleVersion"))
    if have != (version, build):
        raise Refused("dist/Reel.zip holds version %s (build %s), Resources/Info.plist says %s (build %s)" % (have + (version, build)))
    if info.get("CFBundleIdentifier") != BUNDLE_ID:
        raise Refused("the app's identifier is not " + BUNDLE_ID)
    signature = run("codesign", "-dvv", app)
    text = signature.stdout + signature.stderr
    if signature.returncode != 0 or "Signature=adhoc" in text or "Authority=" not in text:
        raise Refused("the app is not signed with the signing certificate (ad hoc builds are not published)")
    if run("codesign", "--verify", "--deep", "--strict", app).returncode != 0:
        raise Refused("the app's signature does not verify")
    private = run(sys.executable, "-B", os.path.join(ROOT, "tools", "check-private.py"), "bundle", temporary)
    if private.returncode != 0:
        raise Refused("the app holds private data:\n    " + "\n    ".join(private.stdout.split("\n")[:8]))
    return info


def make_feed(temporary, info, version, build, repository, public_key, notes):
    feed_address = "https://github.com/%s/releases/latest/download/appcast.xml" % repository
    if info.get("SUFeedURL") != feed_address or info.get("SUPublicEDKey") != public_key:
        raise Refused("the app was not built with what Resources/updates.conf says now; package again")
    if signer_public_key() != public_key:
        raise Refused("the signing key is not the one the app trusts")
    folder = os.path.join(temporary, "feed")
    os.makedirs(folder)
    archive = os.path.join(folder, "Reel-%s.zip" % version)
    shutil.copyfile(os.path.join(DIST, "Reel.zip"), archive)
    with open(os.path.join(folder, "Reel-%s.md" % version), "w", encoding="utf-8") as handle:
        handle.write(notes)
    address = "https://github.com/%s/releases/download/v%s/" % (repository, version)
    feed = os.path.join(folder, "appcast.xml")
    made = run(os.path.join(BIN, "generate_appcast"), *signing_arguments(), "--download-url-prefix", address,
               "--link", "https://github.com/" + repository, "--embed-release-notes", "--maximum-versions", "1",
               "--maximum-deltas", "0", "-o", feed, folder)
    if made.returncode != 0 or not os.path.isfile(feed):
        raise Refused("generate_appcast failed: " + (made.stderr or made.stdout).strip()[-400:])
    sign = os.path.join(BIN, "sign_update")
    if run(sign, *signing_arguments(), "--verify", feed).returncode != 0:
        raise Refused("the feed's signature does not verify")
    items = ET.parse(feed).getroot().findall("./channel/item")
    if len(items) != 1:
        raise Refused("the feed holds %d items instead of one" % len(items))
    item = items[0]
    enclosure = item.find("enclosure")
    signature = "" if enclosure is None else enclosure.get(SPARKLE + "edSignature", "")
    checks = [(item.findtext(SPARKLE + "version"), build, "build number"),
              (item.findtext(SPARKLE + "shortVersionString"), version, "version"),
              (None if enclosure is None else enclosure.get("url"), address + "Reel-%s.zip" % version, "download address")]
    for have, want, what in checks:
        if have != want:
            raise Refused("the feed's %s is %s, not %s" % (what, have, want))
    if not signature or run(sign, *signing_arguments(), "--verify", archive, signature).returncode != 0:
        raise Refused("the zip has no valid signature in the feed")
    shutil.copyfile(feed, os.path.join(RELEASE, "appcast.xml"))
    return feed_address


def fetch(url, target):
    """The HTTP status of a public download, or "" when nothing answered."""
    result = run("curl", "--location", "--silent", "--proto", "=https", "--output", target, "--write-out", "%{http_code}", url)
    return result.stdout.strip() if result.returncode == 0 else ""


def public_build(feed_address, temporary):
    target = os.path.join(temporary, "public.xml")
    status = fetch(feed_address, target)
    if status == "404":
        return None  # the first release
    if status != "200":
        raise Refused("the public feed cannot be read (status %s), so the build number cannot be compared" % (status or "none"))
    builds = [int(e.text) for e in ET.parse(target).getroot().iter(SPARKLE + "version")]
    return max(builds) if builds else None


def source_files(archive):
    """The files in the source archive, without its top folder."""
    with tarfile.open(archive) as tar:
        return sorted(m.name.split("/", 1)[1] for m in tar.getmembers() if "/" in m.name and not m.isdir())


def compare_public(temporary):
    """Downloads every file of the release like a stranger. Returns what is missing or different, one line each."""
    feed = os.path.join(RELEASE, "appcast.xml")
    enclosure = ET.parse(feed).getroot().find("./channel/item/enclosure")
    repository = configuration()[0]
    base = enclosure.get("url").rsplit("/", 1)[0]
    pairs = [("https://github.com/%s/releases/latest/download/appcast.xml" % repository, "appcast.xml")]
    pairs += [("%s/%s" % (base, name), name) for name in sorted(os.listdir(RELEASE))]
    wrong, same = [], []
    for number, (url, name) in enumerate(pairs):
        target = os.path.join(temporary, "public-%d" % number)
        if os.path.exists(target):
            os.remove(target)
        status = fetch(url, target)
        if status != "200":
            wrong.append("%s answers with status %s" % (url, status or "none"))
        elif digest(target) != digest(os.path.join(RELEASE, name)):
            wrong.append("%s is not the file that was prepared here" % url)
        else:
            same.append(url)
    return wrong, same


def check_public(temporary, attempts=1):
    """With several attempts it waits for GitHub, which can take a moment to show a new release."""
    if not os.path.isfile(os.path.join(RELEASE, "appcast.xml")):
        raise Refused("dist/publish/release has no feed; run tools/publish.sh first")
    pause = float(os.environ.get("REEL_PUBLISH_PAUSE", "5"))
    for attempt in range(attempts):
        wrong, same = compare_public(temporary)
        if not wrong:
            break
        if attempt + 1 < attempts:
            time.sleep(pause)
    for url in same:
        print("  same as here: " + url)
    if wrong:
        raise Refused("the public release is not complete:\n    " + "\n    ".join(wrong))
    for name in os.listdir(RELEASE):
        if name.endswith("-source.tar.xz"):
            with open(PUBLISHED, "w", encoding="utf-8") as handle:
                handle.write("\n".join(source_files(os.path.join(RELEASE, name))) + "\n")
    print("OK: the public release is the one in dist/publish/release.")


def check_source_is_the_built_one(temporary):
    """package.sh notes the source before it builds (dist/SOURCE.sums)."""
    noted = os.path.join(DIST, "SOURCE.sums")
    if not os.path.isfile(noted):
        raise Refused("dist/SOURCE.sums is missing; package again (tools/ship.sh or ./package.sh)")
    now = os.path.join(temporary, "SOURCE.sums")
    if run(sys.executable, "-B", os.path.join(ROOT, "tools", "export-source.py"), "--manifest", now).returncode != 0:
        raise Refused("the source files cannot be listed")

    def read(path):
        with open(path, encoding="utf-8") as handle:
            return {line.rstrip("\n").split("  ", 1)[1]: line.split("  ", 1)[0] for line in handle if "  " in line}

    built, current = read(noted), read(now)
    changed = sorted(n for n in set(built) | set(current) if built.get(n) != current.get(n))
    if changed:
        raise Refused("this is not the source the app was built from; package again. Changed since then:\n    " + "\n    ".join(changed[:12]))


def prepare(temporary, version, build):
    problems = []
    repository, public_key = configuration()
    configured = bool(repository and public_key)
    notes = release_notes(version)
    info = check_app(temporary, version, build)
    shutil.rmtree(OUT, ignore_errors=True)
    os.makedirs(RELEASE)

    archive = os.path.join(RELEASE, "Reel-%s-source.tar.xz" % version)
    export = run(sys.executable, "-B", os.path.join(ROOT, "tools", "export-source.py"), os.path.join(OUT, "source"),
                 "--archive", archive, "--prefix", "Reel-" + version)
    if export.returncode != 0:
        raise Refused("the source cannot be published:\n    " + "\n    ".join((export.stdout + export.stderr).strip().split("\n")[:12]))
    check_source_is_the_built_one(temporary)
    shutil.copyfile(os.path.join(DIST, "Reel.dmg"), os.path.join(RELEASE, "Reel.dmg"))
    shutil.copyfile(os.path.join(DIST, "Reel.zip"), os.path.join(RELEASE, "Reel-%s.zip" % version))

    feed_address = None
    if not re.fullmatch(r"[A-Za-z0-9._-]+/[A-Za-z0-9._-]+", repository) or not configured:
        problems.append("updates are not configured (tools/configure-updates.sh); friends could never update this copy")
    else:
        feed_address = make_feed(temporary, info, version, build, repository, public_key, notes)

    with open(os.path.join(RELEASE, "SHA256SUMS"), "w", encoding="utf-8") as handle:
        for name in sorted(os.listdir(RELEASE)):
            if name != "SHA256SUMS":
                handle.write("%s  %s\n" % (digest(os.path.join(RELEASE, name)), name))
    with open(os.path.join(OUT, "notes.md"), "w", encoding="utf-8") as handle:
        handle.write(notes + "\n---\n\nFirst install: open Reel.dmg, drag Reel to Applications, open it once, then use "
                     "System Settings > Privacy & Security > Open Anyway. Needs Apple silicon and macOS 27.\n\n"
                     "Reel is free software (GPL-3.0-or-later); Reel-%s-source.tar.xz is its complete source. The source of "
                     "the GPL and LGPL libraries is in the newest \"libraries\" release.\n" % version)
    return repository, feed_address, notes, problems


def describe(repository, version, notes):
    print("Repository: %s\nTag:        v%s\n\nFiles (dist/publish/release/):" % (repository or "(not set)", version))
    for name in sorted(os.listdir(RELEASE)):
        print("  %9.1f MB  %s" % (os.path.getsize(os.path.join(RELEASE, name)) / 1e6, name))
    source = os.path.join(OUT, "source")
    count = sum(len(names) for _, _, names in os.walk(source))
    print("\nSource export: dist/publish/source/ (%d files: %s)" % (count, ", ".join(sorted(os.listdir(source)))))
    files = source_files(os.path.join(RELEASE, "Reel-%s-source.tar.xz" % version))
    if os.path.isfile(PUBLISHED):
        with open(PUBLISHED, encoding="utf-8") as handle:
            seen = set(handle.read().split("\n"))
        new, title = [n for n in files if n not in seen], "New since the last published release"
    else:
        new = [n for n in files if not n.startswith(("Sources/", "Tests/", "Vendor/"))]
        title = "First release, so read this list (without Sources/, Tests/ and Vendor/)"
    print("%s (%d):" % (title, len(new)) + "".join("\n  new: " + n for n in new))
    print("\nRelease notes:\n" + "".join("  " + l + "\n" for l in notes.rstrip().split("\n")))
    print("On the web page, without gh:\n"
          "  1. https://github.com/%s/releases/new\n"
          "  2. Choose a tag: v%s, \"Create new tag\". Title: Reel %s.\n"
          "  3. Paste dist/publish/notes.md as the description.\n"
          "  4. Drag in every file of dist/publish/release/. Keep \"Set as the latest release\" on; Publish release.\n"
          "  5. tools/publish.sh --check\n"
          "Library sources (first release, and when a library version changes): tools/library-sources.sh --download, then a\n"
          "release tagged libraries-DATE with those files and \"Set as the latest release\" OFF (with gh: gh release create\n"
          "libraries-DATE FILES --repo %s --latest=false). A latest release without appcast.xml ends the updates of every copy\n"
          "without a word, so then run tools/publish.sh --check again.\n"
          % (repository or "OWNER/REPOSITORY", version, version, repository or "OWNER/REPOSITORY"))


def sums_of_release():
    return {name: digest(os.path.join(RELEASE, name)) for name in sorted(os.listdir(RELEASE))}


def prepared(version, build):
    """What the last dry run left, when it is still what it was."""
    try:
        with open(READY, encoding="utf-8") as handle:
            ready = json.load(handle)
        files, notes = sums_of_release(), digest(os.path.join(OUT, "notes.md"))
    except (OSError, ValueError):
        raise Refused("nothing is prepared: run tools/publish.sh first and read what it shows")
    if files != ready["files"] or notes != ready["notes"]:
        raise Refused("dist/publish/ changed since the dry run; run tools/publish.sh again")
    repository, public_key = configuration()
    if [version, build, repository, public_key] != ready["for"]:
        raise Refused("the version or Resources/updates.conf changed since the dry run; run tools/publish.sh again")
    for packaged, released in (("Reel.dmg", "Reel.dmg"), ("Reel.zip", "Reel-%s.zip" % version)):
        path = os.path.join(DIST, packaged)
        if not os.path.isfile(path) or digest(path) != files.get(released):
            raise Refused("dist/%s changed since the dry run; run tools/publish.sh again" % packaged)
    return repository, ready["feed"]


def upload(temporary, version, build):
    repository, feed_address = prepared(version, build)
    public = public_build(feed_address, temporary)
    if public is not None and int(build) <= public:
        raise Refused("build %s is not higher than the public one (%d): installed copies would not see it" % (build, public))
    if not shutil.which("gh"):
        raise Refused("gh is not installed; follow the web page steps that tools/publish.sh shows")
    files = [os.path.join(RELEASE, n) for n in sorted(os.listdir(RELEASE))]
    # From here on something may be public, whatever goes wrong.
    try:
        created = subprocess.run(["gh", "release", "create", "v" + version, *files, "--repo", repository, "--title",
                                  "Reel " + version, "--notes-file", os.path.join(OUT, "notes.md"), "--latest"])
        if created.returncode != 0:
            raise Refused("gh did not finish (see above)")
        check_public(temporary, attempts=13)
    except (Refused, OSError, ET.ParseError, KeyboardInterrupt) as reason:
        print("error: %s\n%s" % (str(reason) or "interrupted", MAYBE_PUBLIC), file=sys.stderr)
        return 1
    return 0


def main():
    arguments = sys.argv[1:]
    if arguments not in ([], ["--yes"], ["--check"]):
        print("usage: tools/publish.sh [--yes | --check]", file=sys.stderr)
        return 2
    info = plist(os.path.join(ROOT, "Resources", "Info.plist"))
    version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    with tempfile.TemporaryDirectory(prefix="reel-publish.") as temporary:
        try:
            if arguments == ["--check"]:
                check_public(temporary)
                return 0
            if arguments == ["--yes"]:
                return upload(temporary, version, build)
            if os.path.exists(READY):
                os.remove(READY)
            repository, feed_address, notes, problems = prepare(temporary, version, build)
            describe(repository, version, notes)
            if problems:
                print("NOT READY TO PUBLISH:\n" + "".join("  - %s\n" % p for p in problems), file=sys.stderr)
                return 1
            with open(READY, "w", encoding="utf-8") as handle:
                json.dump({"for": [version, build] + list(configuration()), "feed": feed_address, "files": sums_of_release(),
                           "notes": digest(os.path.join(OUT, "notes.md"))}, handle)
            print("Nothing was uploaded. tools/publish.sh --yes publishes these files.")
            return 0
        except Refused as reason:
            print("error: %s\nNothing was uploaded." % reason if arguments != ["--check"] else "error: %s" % reason, file=sys.stderr)
            return 1


if __name__ == "__main__":
    sys.exit(main())
