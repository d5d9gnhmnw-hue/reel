#!/usr/bin/env python3
"""tools/make-acknowledgments.py APP

Writes APP/Contents/Resources/Acknowledgments.txt (every bundled library with its license text) and copies LICENSE there.
Fails when the app holds a library that tools/licenses/libraries.tsv does not name, or a license text is missing.
"""
import os, shutil, sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "licenses"))
import table  # noqa: E402


def fail(message):
    print("error: acknowledgments: " + message, file=sys.stderr)
    sys.exit(1)


def read(path):
    if not os.path.isfile(path):
        fail("license text missing: " + path)
    with open(path, encoding="utf-8", errors="replace") as handle:
        return handle.read().strip("\n")


def main():
    if len(sys.argv) != 2:
        fail("usage: tools/make-acknowledgments.py APP")
    app = sys.argv[1]
    frameworks = os.path.join(app, "Contents", "Frameworks")
    resources = os.path.join(app, "Contents", "Resources")
    rows = table.rows()

    used = []  # (row, what it is in the app)
    for name in sorted(os.listdir(frameworks)):
        if name.endswith(".dylib"):
            matching = [r for r in rows if not r["match"].startswith(("static:", "framework:")) and name.startswith(r["match"])]
        elif name.endswith(".framework"):
            matching = [r for r in rows if r["match"] == "framework:" + name[:-len(".framework")]]
        else:
            matching = []
        if not matching:
            fail("%s is bundled but not in tools/licenses/libraries.tsv" % name)
        row = matching[0]
        if name.endswith(".dylib") and not os.path.exists(os.path.join(table.brew_opt(), row["package"], "lib", name)):
            fail("%s does not come from the Homebrew package %s named for it" % (name, row["package"]))
        used.append((row, name))
    for archive in table.static_libraries(os.path.join(table.ROOT, "Package.swift")):
        matching = [r for r in rows if r["match"] == "static:" + archive]
        if not matching:
            fail("%s is linked into Reel but not in tools/licenses/libraries.tsv" % archive)
        used.append((matching[0], "part of the Reel program"))

    packages = {}  # package -> (row, [files], [names])
    for row, item in used:
        key = row["package"] if row["package"] != "-" else row["name"]
        entry = packages.setdefault(key, (row, [], []))
        entry[1].append(item)
        if row["name"] not in entry[2]:
            entry[2].append(row["name"])

    texts = []  # (text, [who uses it]); a text that several libraries share is printed once
    listing = []
    for key in sorted(packages, key=str.lower):
        row, items, _ = packages[key]
        title = row["name"].split(" (")[0]
        ver = table.version(row["package"]) if row["package"] != "-" else read(os.path.join(table.ROOT, "Vendor/Sparkle/VERSION")).split()[0]
        numbers = []
        for file in row["files"]:
            own = row["package"] == "-" or file.startswith("./")
            path = os.path.join(table.ROOT, file) if own else os.path.join(table.brew_opt(), row["package"], file)
            text = read(path)
            for index, (other, users) in enumerate(texts):
                if other == text:
                    users.append(title)
                    numbers.append(index + 1)
                    break
            else:
                texts.append((text, [title]))
                numbers.append(len(texts))
        listing.append("%s %s\n  License: %s\n  In the app: %s\n  Text: %s" %
                       (title, ver, row["license"], ", ".join(items), ", ".join("[%d]" % n for n in numbers)))

    bar = "=" * 72
    out = ["Reel is free software under the GNU General Public License, version 3 or later.\n"
           "It comes with no warranty. Its license text and its source code are part of each release.",
           bar + "\nLibraries in this copy of Reel\n" + bar] + listing
    for index, (text, users) in enumerate(texts):
        out.append("%s\n[%d] %s\n%s\n\n%s" % (bar, index + 1, ", ".join(dict.fromkeys(users)), bar, text))
    os.makedirs(resources, exist_ok=True)
    with open(os.path.join(resources, "Acknowledgments.txt"), "w", encoding="utf-8") as handle:
        handle.write("\n\n".join(out) + "\n")
    shutil.copyfile(os.path.join(table.ROOT, "LICENSE"), os.path.join(resources, "LICENSE"))
    print("Acknowledgments: %d libraries, %d license texts" % (len(packages), len(texts)))


main()
