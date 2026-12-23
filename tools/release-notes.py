#!/usr/bin/env python3
"""tools/release-notes.py VERSION [CHANGELOG.md]

Prints the lines of that version's section as Markdown, grouped as Added, Changed and Fixed like Reel's What's New window.
"""
import re, sys


def classify(raw):
    line = raw.strip()
    if line.startswith("! "):
        line = line[2:]
    for prefix, kind in (("Added:", "Added"), ("New:", "Added"), ("Changed:", "Changed"), ("Fixed:", "Fixed")):
        if line.startswith(prefix):
            rest = line[len(prefix):].strip()
            return kind, rest[:1].upper() + rest[1:] if rest else line
    if line.startswith("Fixed "):
        return "Fixed", line
    return "", line


def section(text, version):
    lines, inside, bullet = [], False, False
    for raw in text.splitlines():
        line = raw.strip()
        if line.startswith("## "):
            inside = re.split(r"\s+[\u2014\u2013-]\s+", line[3:].strip())[0] == version
            bullet = False
        elif not inside:
            continue
        elif line.startswith(("- ", "* ")):
            lines.append(line[2:].strip())
            bullet = True
        elif not line or line.startswith("#"):
            bullet = False
        elif bullet:
            lines[-1] += " " + line
    return [l for l in lines if l]


def markdown(lines):
    groups = {}
    for raw in lines:
        kind, text = classify(raw)
        groups.setdefault(kind, []).append(text)
    out = []
    for kind in ("", "Added", "Changed", "Fixed"):
        if kind in groups:
            out.append((["### " + kind, ""] if kind else []) + ["- " + t for t in groups[kind]])
    return "\n\n".join("\n".join(block) for block in out) + "\n"


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3):
        sys.exit(__doc__)
    with open(sys.argv[2] if len(sys.argv) > 2 else "CHANGELOG.md", encoding="utf-8") as handle:
        found = section(handle.read(), sys.argv[1])
    if not found:
        sys.exit("error: the changelog has no lines for version " + sys.argv[1])
    sys.stdout.write(markdown(found))
