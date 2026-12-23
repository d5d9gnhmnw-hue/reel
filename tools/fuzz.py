#!/usr/bin/env python3
# Feeds truncated, bit-flipped, spliced and garbage variants of every fixture through the headless debug flags
# (`--probe`, `--decode-test`, `--thumbnail`, `--save-frame`, `--subtitle-test`) and reports crashes (signals, fatal
# errors), hangs (> HANG_SECONDS) and runaway memory (> MEMORY_MB peak). Covers every format the player knows:
# MKV/MP4/AVI/WebM/WMV/FLV/MOV, MPEG-TS, AC-3/E-AC-3 (Dolby fixtures), interlaced MPEG-2/H.264, rotated files, and
# subtitle files in odd encodings (Latin-1, Windows-1252, UTF-16 with and without BOM, Shift-JIS, ASS, WebVTT, MicroDVD…).
#   tools/fuzz.py OUTPUT_DIR [MUTATED_FILE_COUNT=2000] [WORKERS=8] [SEED=9]   (uses .build/debug/Reel; run `swift build` first)
# Also checks afterwards that nothing was left in the temp folder and that the real defaults domain did not change.
import os, random, subprocess, sys, signal, time, resource, concurrent.futures as cf, glob, plistlib

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# REEL_FUZZ_BINARY: a copy of the binary, so a rebuild during a long run cannot kill the processes under test.
binary = os.environ.get("REEL_FUZZ_BINARY") or f"{root}/.build/debug/Reel"
out = sys.argv[1]
target = int(sys.argv[2]) if len(sys.argv) > 2 else 2000
workers = int(sys.argv[3]) if len(sys.argv) > 3 else 8
seed = int(sys.argv[4]) if len(sys.argv) > 4 else 9
HANG_SECONDS, MEMORY_MB = 20, 3000
os.makedirs(out, exist_ok=True)
random.seed(seed)

media = [
    "pattern-h264-aac.mkv", "pattern-hevc10-ac3-vorbis.mkv", "pattern-h264-aac.mp4", "pattern-hevc-aac.mp4", "pattern-xvid-mp3.avi",
    "pattern-vp9-opus.webm", "pattern-mpeg2-mp2.ts", "pattern-wmv2-wma.wmv", "pattern-flv1-mp3.flv", "pattern-av1-opus.mkv",
    "hdr10-pq.mkv", "hlg.mkv", "subs-movtext.mp4", "tone.flac", "tone.dts",
    # Dolby Vision (system path with and without a real RPU, profile 5 and 8.4 records) and HDR10+ (T.35 SEI on every frame)
    "dv-p81-rpu.mkv", "dv-p81-norpu.mkv", "dv-p5-tagged.mkv", "dv-p84-rpu.mkv", "hdr10plus.mkv",
    # Dolby: AC-3 / E-AC-3 in MKV and TS, 2.0 / 5.1 / 3.1
    "dolby-ac3-20.mkv", "dolby-ac3-20.ts", "dolby-ac3-51.mkv", "dolby-ac3-51.ts", "dolby-eac3-20.mkv", "dolby-eac3-20.ts",
    "dolby-eac3-51.mkv", "dolby-eac3-51.ts", "dolby-two-31.mkv",
    # interlaced and rotated
    "interlaced-mpeg2-bff.mkv", "interlaced-mpeg2-tff.ts", "interlaced-mpeg2-rotated.mkv", "interlaced-h264-1080i.mkv",
    "interlaced-hevc.mkv", "progressive-tagged-interlaced.mkv",
]
subtitle_text = "1\n00:00:01,000 --> 00:00:03,000\nCafé naïve — «señor» 日本語 <i>italic</i>\n\n2\n00:00:04,000 --> 00:00:06,500\nZwei Zeilen\nüber ß\n\n"
ass = ("[Script Info]\nScriptType: v4.00+\nPlayResX: 640\nPlayResY: 360\n\n[V4+ Styles]\nFormat: Name, Fontname, Fontsize, PrimaryColour\n"
       "Style: Default,Arial,20,&H00FFFFFF\n\n[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n"
       "Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,{\\pos(10,10)\\b1}Café {\\p1}m 0 0 l 100 0 100 100{\\p0}\n")
vtt = "WEBVTT\n\n00:01.000 --> 00:03.000 align:start\nCafé <b>bold</b>\n\n00:04.000 --> 00:05.000\n日本語\n"
microdvd = "{25}{75}Café naïve|zweite Zeile\n{100}{150}Ende\n"
smi = "<SAMI><BODY><SYNC Start=1000><P Class=EN>Café</P><SYNC Start=3000><P Class=EN>&nbsp;</P></BODY></SAMI>\n"
# REEL_FUZZ_EXTRA=DIR: every regular file in DIR is one more media seed (the audio codec matrix, odd-timestamp files).
for extra_media in sorted(glob.glob(os.path.join(os.environ.get("REEL_FUZZ_EXTRA", "/nonexistent"), "*"))):
    if os.path.isfile(extra_media): media.append(extra_media)
subs = {
    "utf8.srt": subtitle_text.encode("utf-8"),
    "utf8bom.srt": b"\xef\xbb\xbf" + subtitle_text.encode("utf-8"),
    "latin1.srt": subtitle_text.encode("latin-1", "replace"),
    "cp1252.srt": subtitle_text.replace("—", "-").replace("«", "<<").encode("cp1252", "replace"),
    "utf16le.srt": b"\xff\xfe" + subtitle_text.encode("utf-16-le"),
    "utf16be.srt": b"\xfe\xff" + subtitle_text.encode("utf-16-be"),
    "utf16nobom.srt": subtitle_text.encode("utf-16-le"),
    "sjis.srt": subtitle_text.replace("«", "").replace("»", "").replace("—", "-").encode("shift_jis", "replace"),
    "crlf.srt": subtitle_text.replace("\n", "\r\n").encode("latin-1", "replace"),
    "highbytes.srt": bytes(random.getrandbits(8) | 0x80 for _ in range(4000)),
    "nul.srt": subtitle_text.encode("utf-8") + b"\x00" * 50 + subtitle_text.encode("latin-1", "replace"),
    "latin1.ass": ass.encode("latin-1", "replace"), "utf8.ass": ass.encode("utf-8"), "latin1.ssa": ass.encode("latin-1", "replace"),
    "utf8.vtt": vtt.encode("utf-8"), "latin1.vtt": vtt.replace("日本語", "x").encode("latin-1", "replace"),
    "micro.sub": microdvd.encode("latin-1", "replace"), "latin1.smi": smi.encode("latin-1", "replace"),
    "empty.srt": b"", "onebyte.srt": b"1", "newlines.srt": b"\n" * 5000,
}
# Playlist files (File > Open Playlist) go through `--playlist-test`: M3U/M3U8 (plain, extended, CRLF, Windows paths, legacy encoding), PLS, XSPF (with an entity), HLS.
playlists = {
    "plain.m3u": b"a.mkv\nsub/b.mp4\nhttps://example.com/c.ts\n",
    "ext.m3u8": "#EXTM3U\n#EXTINF:12,Caf\u00e9\nshow/e1.mkv\n#EXTINF:-1 tvg-id=\"x,y\",Live, Now\nhttp://example.com/live.ts\n".encode("utf-8"),
    "crlf-win.m3u": b"#EXTM3U\r\n#EXTINF:5,Win\r\nC:\\Media\\Show\\e1.mkv\r\n..\\x\\e2.mkv\r\n",
    "latin1.m3u": "#EXTM3U\n#EXTINF:5,Caf\u00e9 cr\u00e8me\nc.mkv\n".encode("latin-1"),
    "utf16.m3u": b"\xff\xfe" + "#EXTM3U\n#EXTINF:5,T\na.mkv\n".encode("utf-16-le"),
    "list.pls": b"[playlist]\nFile1=a.mkv\nTitle1=A\nLength1=30\nFile2=http://example.com/b.ts\nNumberOfEntries=2\nVersion=2\n",
    "list.xspf": b"<?xml version=\"1.0\"?><!DOCTYPE playlist [<!ENTITY e SYSTEM \"file:///etc/hosts\">]><playlist version=\"1\" xmlns=\"http://xspf.org/ns/0/\"><title>T</title><trackList><track><location>file:///tmp/a%20b.mkv</location><title>&e;</title><duration>5000</duration></track><track><location>rel/c.mkv</location></track></trackList></playlist>",
    "hls.m3u8": b"#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\nseg0.ts\n#EXT-X-ENDLIST\n",
    "loop.m3u": b"loop.m3u\nother.m3u8\n",
    "empty.m3u": b"", "nul.pls": b"[playlist]\x00File1=\x00\n" * 50,
}
# A bitmap subtitle source (VobSub idx/sub pair) when the fixture exists.
# Closed captions inside the picture data (SEI / user data in H.264, HEVC and MPEG-2), a caption track, Teletext and DVB / XSUB bitmaps.
for name in ("bitmap-dvdsub.mkv", "bitmap-dvbsub.ts", "bitmap-xsub.avi", "cc-h264.ts", "cc-h264.mp4", "cc-hevc.mp4", "cc-mpeg2.ts", "cc-rollup.ts", "cc-teletext.ts", "cc-c608.mov",
             # lane Q: CEA-708 services, CC2/CC4/text channels with XDS, the DVD and SCTE-20 user data, AV1 metadata OBUs, Teletext pages
             "cc-708.ts", "cc-708.mp4", "cc-708-only.ts", "cc-608-more.ts", "cc-xds-only.ts", "cc-dvd.ts", "cc-scte20.ts", "cc-av1.mkv", "cc-teletext-pages.ts"):
    if os.path.exists(f"{root}/Fixtures/{name}"): media.append(name)

seeds = []   # (path, kind) kind in media | subtitle | playlist
for name in media:
    if os.path.isabs(name) and os.path.exists(name): seeds.append((name, "media"))
    elif os.path.exists(f"{root}/Fixtures/{name}"): seeds.append((f"{root}/Fixtures/{name}", "media"))
for name, data in subs.items():
    p = f"{out}/seed-{name}"; open(p, "wb").write(data); seeds.append((p, "subtitle"))
for extra in glob.glob(f"{root}/Fixtures/*.srt") + glob.glob(f"{root}/Fixtures/*.scc") + glob.glob(f"{root}/Fixtures/*.mcc"): seeds.append((extra, "subtitle"))
for name, data in playlists.items():
    p = f"{out}/seed-{name}"; open(p, "wb").write(data); seeds.append((p, "playlist"))
# REEL_FUZZ_TRANSLATE=1: only the subtitle seeds, and every case also goes through `--translate-subtitles` (the real on-device
# translator, English to German, alternating with the language worked out from the text). About a second per case.
translate_too = os.environ.get("REEL_FUZZ_TRANSLATE") == "1"
if translate_too: seeds = [x for x in seeds if x[1] == "subtitle"]
# REEL_FUZZ_ONLY=playlist|subtitle: only those seeds (a quick run of one parser family).
only = os.environ.get("REEL_FUZZ_ONLY")
if only: seeds = [x for x in seeds if x[1] == only]

def mutate(data: bytes, kind: str, n: int) -> bytes:
    """One of nine mutation operators, chosen by n so every operator is used on every seed."""
    b = bytearray(data)
    if not b: return bytes(b)
    op = n % 9
    if op == 0:   # truncate at a random point
        return bytes(b[:max(1, random.randrange(len(b)))])
    if op == 1:   # flip ~0.5% of the bytes
        for _ in range(max(1, len(b) // 200)): b[random.randrange(len(b))] ^= random.randrange(1, 256)
    elif op == 2: # flip a handful of bytes in the first 4 KB (headers)
        for _ in range(random.randrange(1, 12)): b[random.randrange(min(len(b), 4096))] ^= 1 << random.randrange(8)
    elif op == 3: # intact head, random body
        b = bytearray(data[:random.choice((64, 512, 4096))]) + bytearray(random.getrandbits(8) for _ in range(min(len(data), 120000)))
    elif op == 4: # zero a run
        i = random.randrange(len(b)); b[i:i + random.randrange(1, 20000)] = b"\x00" * min(len(b) - i, random.randrange(1, 20000))
    elif op == 5: # duplicate a chunk somewhere else
        i = random.randrange(len(b)); chunk = b[i:i + random.randrange(1, 30000)]; j = random.randrange(len(b)); b[j:j] = chunk
    elif op == 6: # delete a chunk
        i = random.randrange(len(b)); del b[i:i + random.randrange(1, 30000)]
    elif op == 7: # set 0xFF / 0x7F runs (huge sizes and lengths)
        for _ in range(random.randrange(1, 40)):
            i = random.randrange(len(b)); b[i:i + 4] = random.choice((b"\xff\xff\xff\xff", b"\x7f\xff\xff\xff", b"\x80\x00\x00\x00", b"\x00\x00\x00\x00"))
    else:         # swap two chunks
        i, j = sorted(random.randrange(len(b)) for _ in range(2)); k = min(len(b) - j, j - i, 20000)
        b[i:i + k], b[j:j + k] = b[j:j + k], b[i:i + k]
    return bytes(b[:30_000_000])

# Bound big seeds so a run stays quick: only the first 3 MB of a large fixture is mutated and kept.
def load(path): return open(path, "rb").read()

jobs = []
n = 0
while len(jobs) < target:
    path, kind = seeds[n % len(seeds)]
    base, ext = os.path.splitext(os.path.basename(path))
    data = load(path)
    if kind == "media" and len(data) > 3_000_000 and ext not in (".ts",): data = data[:3_000_000]
    mutated = mutate(data, kind, n // len(seeds) + n)
    p = f"{out}/m{len(jobs):05d}-{base}{ext}"
    open(p, "wb").write(mutated)
    # Flags per file: subtitle files go through the subtitle loader and the probe; media through probe + decode,
    # a tenth also through the hover-thumbnail and Save Frame renderers.
    if kind == "playlist":
        jobs.append((p, [["--playlist-test", p]]))
    elif kind == "subtitle":
        runs = [["--subtitle-test", p], ["--encoding-test", p, "--lang", random.choice(["en", "ru", "ja", "he", "tr"])], ["--probe", p]]
        if ext in (".scc", ".mcc"): runs.append(["--captions", p])
        if translate_too: runs.append(["--translate-subtitles", p, "--to", "de"] + (["--from", "en"] if len(jobs) % 2 == 0 else []))
        jobs.append((p, runs))
    else:
        runs = [["--probe", p], ["--decode-test", p, "1.2"]]
        if base.startswith(("cc-", "bitmap-")) or ext == ".mov":
            # rotate through the channels: CC1..CC4, T1, services 1..6 (lane Q)
            channel = ["cc1", "cc2", "cc3", "cc4", "t1", "s1", "s2", "s3", "s6"][len(jobs) % 9]
            runs.append(["--captions", p, "--channel", channel])
            if len(jobs) % 3 == 0: runs.append(["--export-captions", p, f"{p}.out.srt", "--channel", channel, "--styled"])
            if "teletext" in base: runs.append(["--teletext-report", p])
        if len(jobs) % 8 == 0: runs.append(["--thumbnail", p, "0.5", f"{p}.thumb.png"])
        if len(jobs) % 16 == 0: runs.append(["--save-frame", p, "0.5", f"{p}.frame.png"])
        jobs.append((p, runs))
    n += 1

def run_one(args):
    start = time.time()
    # /usr/bin/time -l reports the child's peak resident set size on its stderr; it is stripped again below.
    proc = subprocess.Popen(["/usr/bin/time", "-l", binary] + args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, errors="replace", start_new_session=True)
    try:
        so, se = proc.communicate(timeout=HANG_SECONDS)
        timed_out = False
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL); so, se = proc.communicate(); timed_out = True
    peak_mb = 0
    for line in se.splitlines():
        parts = line.split()
        if len(parts) >= 5 and parts[1:5] == ["maximum", "resident", "set", "size"] and parts[0].isdigit(): peak_mb = int(parts[0]) // 1_048_576
    return args, proc.returncode, se, timed_out, time.time() - start, peak_mb

def real_defaults():
    # The unbundled binary's domain; the bundled app's is local.reel.app.
    try:
        return subprocess.run(["defaults", "export", "Reel", "-"], capture_output=True).stdout
    except Exception: return b""

before_defaults = real_defaults()
temp_before = set(glob.glob(os.path.join(os.environ.get("TMPDIR", "/tmp"), "reel-sub-*")))
crashes, hangs, slow, ran, bigmem = [], [], [], 0, []
t0 = time.time()
flat = [(args) for _, runs in jobs for args in runs]
with cf.ThreadPoolExecutor(max_workers=workers) as pool:
    for done, (args, code, err, timed_out, secs, peak_mb) in enumerate(pool.map(run_one, flat), 1):
        ran += 1
        name = os.path.basename(args[1] if args[0] != "--thumbnail" else args[1])
        if peak_mb > MEMORY_MB: bigmem.append((name, args[0], peak_mb))
        if timed_out:
            hangs.append((name, args[0]))
        elif code is not None and (code < 0 or code >= 128 or "Fatal error" in err or "EXC_" in err):
            crashes.append((name, args[0], code, (err.strip().splitlines() or [""])[-1][:200]))
        elif secs > 12:
            slow.append((name, args[0], round(secs, 1)))
        if done % 200 == 0: print(f"  {done}/{len(flat)} runs, {len(crashes)} crashes, {len(hangs)} hangs, {int(time.time() - t0)}s", flush=True)

print(f"ran {ran} invocations over {len(jobs)} mutated files ({len(seeds)} seeds, seed {seed}) in {int(time.time() - t0)}s")
print("CRASHES:", len(crashes))
for c in crashes: print("  ", c)
print("HANGS:", len(hangs))
for h in hangs: print("  ", h)
print(f"MEMORY (> {MEMORY_MB} MB peak):", len(bigmem))
for b in bigmem: print("  ", b)
print("SLOW (>12 s):", len(slow))
for s in slow: print("  ", s)
leftover = set(glob.glob(os.path.join(os.environ.get("TMPDIR", "/tmp"), "reel-sub-*"))) - temp_before
print("LEFTOVER reel-sub-* temp copies:", len(leftover))
print("REAL DEFAULTS CHANGED:", "yes" if real_defaults() != before_defaults else "no")
