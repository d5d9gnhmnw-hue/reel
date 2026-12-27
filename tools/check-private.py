#!/usr/bin/env python3
"""Fails when something that goes out holds private data.

  tools/check-private.py bundle APP     every file of a built app: the builder's home path and account name
  tools/check-private.py export DIR     a source export: the same, plus e-mail addresses, private keys, passwords,
                                        access tokens, sign-ins and names of media servers, other people's home paths
                                        and files that must never go out

With --names-warn (a build) the account name and full name only warn: either can be a plain word or a library author's
name. A home path always fails.

Nothing found is printed in full: only the file, the kind and the line.
"""
import argparse, os, pwd, re, subprocess, sys

# Home folders that tests invent. Any other /Users/<name> in a text file is somebody's real folder.
INVENTED_USERS = {"test", "x", "someone", "me", "x6test", "Shared", "..", "name", "you"}
MEDIA = (".mkv", ".mp4", ".m4v", ".mov", ".avi", ".webm", ".ts", ".mp3", ".m4a", ".flac", ".wav", ".iso", ".srt")
KEY_FILES = (".p12", ".pem", ".key", ".keychain", ".keychain-db", ".mobileprovision")
SCRIPTS = (".sh", ".py", ".conf", ".plist", ".env", ".command", "")


def builder(args):
    me = pwd.getpwuid(os.getuid())
    home = args.home if args.home is not None else os.environ.get("HOME", me.pw_dir)
    user = args.user if args.user is not None else me.pw_name
    full = args.full_name if args.full_name is not None else me.pw_gecos
    found = []
    for path in {home, os.path.realpath(home) if home else ""}:
        if path and len(path) > 1:
            found.append(("home path", path.rstrip("/"), False))
    if user:
        found.append(("home path", "/Users/" + user, False))
        if len(user) >= 4:  # a shorter name is found by chance in any binary
            found.append(("account name", user, True))
    if full and full != user and len(full) >= 6 and " " in full:
        found.append(("full name", full, True))
    patterns = []
    for kind, text, word in found:
        for encoding in ("utf-8", "utf-16-le"):
            raw = re.escape(text.encode(encoding))
            if word and encoding == "utf-8":
                raw = rb"(?<![A-Za-z0-9])" + raw + rb"(?![A-Za-z0-9])"
            patterns.append((kind, re.compile(raw, re.IGNORECASE)))
    return patterns


# Written in pieces, so that this file does not find itself.
TEXT_RULES = [
    ("private key", re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE" + r" KEY( BLOCK)?-----")),
    ("access token", re.compile(r"\b(gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}|sk-[A-Za-z0-9_-]{32,}|AKIA[0-9A-Z]{16}|xox[abprs]-[A-Za-z0-9-]{10,})")),
    ("private session folder", re.compile("/private/tmp/" + "claude-")),
    # A media server's sign-in: the field's name and a value with letters and digits (tests spell theirs STAND-IN-TOKEN-1), or a signed web token.
    ("server sign-in", re.compile(r"(?i)(X-Plex-Token|auth_?token|access_?token)[^A-Za-z0-9\n]{1,6}(value:\s*[\"'])?(?!STAND-IN)(?=[a-z_-]*[0-9])(?=[0-9_-]*[a-z])[a-z0-9_-]{16,}")),
    ("server sign-in", re.compile(r"\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.")),
    # The name under which one person's server is reached. (0123456789abcdef twice is an invented one.)
    ("server name", re.compile(r"(?i)\b(?!(0123456789abcdef){2})[0-9a-f]{32}\.plex\.direct")),
]
# The update signing key as Sparkle writes it: 32 bytes in Base64. The public key has the same shape.
UPDATE_KEY = re.compile(r"(?<![A-Za-z0-9+/=])[A-Za-z0-9+/]{43}=(?![A-Za-z0-9+/=])")
SCRIPT_RULES = [
    ("password", re.compile(r"(?i)\b[A-Z_]*(PASSWORD|PASSWD|SECRET)[A-Z_]*=[\"']?[^\s\"'$(){}<>]{3,}")),
    ("password", re.compile(r"(unlock-keychain|create-keychain|set-key-partition-list)\b[^\n]*?\s(-p|-k)\s+[\"']?[^\s\"'$-][^\s\"']*[\"']?(\s|$)")),
    ("password", re.compile(r"\bpass:[A-Za-z0-9][^\s\"']*")),
]
EMAIL = re.compile(r"(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]+@([A-Za-z0-9-]+\.)+[A-Za-z]{2,}(?![A-Za-z0-9])")
HOME = re.compile(r"/Users/([A-Za-z0-9_.-]+)")
RESERVED = re.compile(r"(?i)(^|\.)(example\.(com|net|org)|example|test|invalid|local|localhost)$")


def email_is_private(line, match):
    address = match.group(0)
    domain = address.split("@", 1)[1]
    if RESERVED.search(domain) or address == "noreply@anthropic.com":
        return False
    if re.search(r"\.(png|jpg|icns)$", domain, re.IGNORECASE):  # "icon@2x.png"
        return False
    before = line[:match.start()]
    return not re.search(r"[A-Za-z][A-Za-z0-9+.-]*://[^\s\"'<>/]*$", before)  # a sign-in inside an address


def files_under(root):
    for folder, dirs, names in os.walk(root):
        dirs.sort()
        for name in sorted(names) + [d for d in dirs if os.path.islink(os.path.join(folder, d))]:
            yield os.path.join(folder, name)


def public_keys(*folders):
    """The PUBLIC_KEY values of the updates.conf files under these folders: those may appear anywhere."""
    found = set()
    for folder in folders:
        try:
            with open(os.path.join(folder, "Resources", "updates.conf"), encoding="utf-8") as handle:
                found.update(line.strip().partition("=")[2].strip() for line in handle if line.startswith("PUBLIC_KEY="))
        except OSError:
            pass
    return found


def scan(root, mode, patterns):
    problems = []
    allowed = public_keys(root, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    for path in files_under(root):
        relative = os.path.relpath(path, root)
        lower = relative.lower()
        name = os.path.basename(relative)

        def report(kind, line=None):
            problems.append("%s: %s%s" % (relative, kind, " (line %d)" % line if line else ""))

        for kind, pattern in patterns:
            if pattern.search(relative.encode()):
                report(kind + " in a file name")
        if os.path.islink(path):
            target = os.readlink(path)
            if os.path.isabs(target):
                report("link to an absolute path")
            continue
        if mode == "export":
            if name.startswith(("BACKLOG", "LOOP-STATE")) or name in (".signing-password", ".DS_Store"):
                report("private file")
            if lower.endswith(MEDIA):
                report("media file")
            if lower.endswith(KEY_FILES) or "update-key" in lower:
                report("key file")
        with open(path, "rb") as handle:
            data = handle.read()
        text = None
        if b"\0" not in data[:8192]:
            text = data.decode("utf-8", "replace")
        for kind, pattern in patterns:
            match = pattern.search(data)
            if match:
                report(kind, data.count(b"\n", 0, match.start()) + 1 if text is not None else None)
        if mode != "export" or text is None:
            continue
        third_party = relative.split(os.sep)[0] == "Vendor"  # unchanged copies; their authors' addresses are public
        script = os.path.splitext(name)[1].lower() in SCRIPTS
        for number, line in enumerate(text.split("\n"), 1):
            for kind, pattern in TEXT_RULES:
                if pattern.search(line):
                    report(kind, number)
            # A code signature (_CodeSignature/CodeResources) lists checksums of the same shape.
            if "_CodeSignature" not in relative.split(os.sep) and any(k not in allowed for k in UPDATE_KEY.findall(line)):
                report("update signing key", number)
            if third_party:
                continue
            if script and any(p.search(line) for _, p in SCRIPT_RULES):
                report("password", number)
            if any(email_is_private(line, m) for m in EMAIL.finditer(line)):
                report("e-mail address", number)
            if any(m.group(1).rstrip(".") not in INVENTED_USERS and m.group(1) not in INVENTED_USERS for m in HOME.finditer(line)):
                report("home path", number)
    return sorted(set(problems))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("mode", choices=["bundle", "export"])
    parser.add_argument("root")
    parser.add_argument("--home")
    parser.add_argument("--user")
    parser.add_argument("--full-name")
    parser.add_argument("--names-warn", action="store_true")
    args = parser.parse_args()
    if not os.path.isdir(args.root):
        print("error: %s is not a folder" % args.root, file=sys.stderr)
        return 2
    problems = scan(args.root, args.mode, builder(args))
    warnings = [p for p in problems if args.names_warn and re.search(r": (account|full) name( in a file name)?( \(line \d+\))?$", p)]
    for problem in problems:
        print("warning: " + problem if problem in warnings else problem)
    return 1 if len(problems) > len(warnings) else 0


if __name__ == "__main__":
    sys.exit(main())
