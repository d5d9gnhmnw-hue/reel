#!/usr/bin/env python3
"""Prints the test classes that can put the hardware video encoder to work, as one regular expression for `swift test --skip`.

test.sh runs these one at a time. On Dec 22 2026 several endless encodes at once, ended by force, made the Mac's encoder driver
panic the whole system. The list is read from the test sources at every run, so a new test cannot be forgotten.
    tools/encoder-tests.py          the expression
    tools/encoder-tests.py --list   one class a line
    tools/encoder-tests.py --quiet-lines CLASS...   the lines for encoder-quiet.txt

encoder-quiet.txt names classes that match but never started an encoder in three full runs that were watched. They run beside
the others. Each line carries a fingerprint of the class, so a class that is edited is back on the list until it is watched again.
"""
import glob, hashlib, os, re, sys

MARKERS = re.compile(
    r'ConversionQueue|MediaConverter|ConvertRequest\(|StreamProducer|StreamSession|FileRecorder|AVAssetWriter|AVAssetExportSession|_videotoolbox|avconvert|VTCompression'
    r'|RecordingRegistry|BackgroundRecordings|PreRoll|startRecording|toggleRecording|startStreaming|startLive|EditWork|DLNA|FakeReceiver|Chromecast'
    r'|wantsHDRData: true|heic: true'   # HDR stills are HEIC, which the video encoder makes
    r'|"--(?:quit-test|convert|clip|record|stream|cast|stress|soak|shift|pre-?roll|live|airplay|corpus-tools)[a-z-]*"')
# A top-level declaration of a test file: everything from its first line to the next one that starts at the left edge.
DECLARATION = re.compile(r'^(?P<mods>(?:@\w+(?:\([^)]*\))?\s+|(?:public|private|fileprivate|internal|open|final|nonisolated|indirect)\s+)*)'
                         r'(?P<kind>class|struct|enum|actor|protocol|extension|func|let|var|typealias)\s+(?P<name>\w+)(?:\s*:\s*(?P<parent>\w+))?', re.M)

root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Tests", "ReelTests")
found = []   # (file, name, private?, parent, text)
for path in sorted(glob.glob(os.path.join(root, "*.swift"))):
    text = open(path, encoding="utf-8").read()
    marks = list(DECLARATION.finditer(text))
    for mark, following in zip(marks, marks[1:] + [None]):
        body = text[mark.start():following.start() if following else len(text)]
        found.append((path, mark["name"], "private" in mark["mods"], mark["parent"] if mark["kind"] == "class" else None, body))

tests = {"XCTestCase"}   # and every class below it, through shared base classes too
while more := {name for _, name, _, parent, _ in found if parent in tests} - tests: tests |= more

# What has a marker can encode, and so can everything that uses it: a class that calls a helper, a class with such a base class or extension.
hot = {i for i, item in enumerate(found) if MARKERS.search(item[4])}
while True:
    everywhere = {found[i][1] for i in hot if not found[i][2] and found[i][1] != "XCTestCase"}
    here = {}
    for i in hot: here.setdefault(found[i][0], set()).add(found[i][1])
    more = {i for i, item in enumerate(found) if i not in hot and not (everywhere | here.get(item[0], set())).isdisjoint(re.findall(r"\w+", item[4]))}
    if not more: break
    hot |= more

def fingerprint(name): return hashlib.sha256("".join(item[4] for item in found if item[1] == name).encode()).hexdigest()[:16]

if "--quiet-lines" in sys.argv:
    for name in sorted(sys.argv[sys.argv.index("--quiet-lines") + 1:]): print(name, fingerprint(name))
    sys.exit()
quiet = set()
listing = os.path.join(os.path.dirname(os.path.abspath(__file__)), "encoder-quiet.txt")
if os.path.exists(listing):
    for line in open(listing, encoding="utf-8"):
        part = line.split()
        if len(part) == 2 and part[1] == fingerprint(part[0]): quiet.add(part[0])

names = sorted({found[i][1] for i in hot} & tests - quiet)
if not names: sys.exit("encoder-tests: no class found; the test folder is not where it should be")
print("\n".join(names) if "--list" in sys.argv else "^ReelTests\\.(" + "|".join(names) + ")/")
