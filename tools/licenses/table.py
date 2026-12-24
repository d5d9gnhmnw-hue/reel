"""Reads libraries.tsv and finds where Homebrew keeps a package. Used by make-acknowledgments.py and library-sources.sh."""
import os, re

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))


def rows(table=None):
    out = []
    with open(table or os.path.join(HERE, "libraries.tsv"), encoding="utf-8") as handle:
        for line in handle:
            line = line.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            match, package, name, license_name, files, source = line.split("\t")
            out.append({"match": match, "package": package, "name": name, "license": license_name,
                        "files": files.split(","), "source": source == "yes"})
    return out


def brew_opt():
    return os.environ.get("REEL_BREW_OPT") or "/opt/homebrew/opt"


def folder(package):
    """Where a package is: Homebrew's folder, but for ffmpeg the one Reel is built with (FFMPEG_PREFIX, or Reel's own build in Vendor/ffmpeg)."""
    if package == "ffmpeg" and not os.environ.get("REEL_BREW_OPT"):
        for place in (os.environ.get("FFMPEG_PREFIX"), os.path.join(ROOT, "Vendor", "ffmpeg")):
            if place and os.path.isdir(os.path.join(place, "lib")):
                return place
    return os.path.join(brew_opt(), package)


def version(package):
    note = os.path.join(folder(package), "VERSION")
    if package == "ffmpeg" and os.path.isfile(note):
        with open(note, encoding="utf-8") as handle:
            return handle.read().strip()
    return os.path.basename(os.path.realpath(folder(package)))


def static_libraries(package_swift):
    """The libraries Package.swift links into the program itself (named there as .a files)."""
    with open(package_swift, encoding="utf-8") as handle:
        return sorted(set(re.findall(r'/(lib[A-Za-z0-9_+-]+\.a)"', handle.read())))
