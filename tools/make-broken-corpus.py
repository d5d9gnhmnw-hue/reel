#!/usr/bin/env python3
# Builds the broken-file corpus: damaged, truncated, odd and mislabeled media, all generated here with the Homebrew
# ffmpeg CLI plus byte surgery. Nothing is downloaded. Small files (320x180, about 8 s) so a whole run is quick.
#   tools/make-broken-corpus.py OUT_DIR [--only SUBSTRING]
# Then:  .build/debug/Reel --corpus-report OUT_DIR   (one line per file: opens / plays / seeks / error wording)
# The file name says what is wrong: truncated-*, damaged-*, timestamps-*, odd-pixfmt-*, odd-audio-*, ext-*, ...
import os, random, struct, subprocess, sys, shutil

FF = os.environ.get("FFMPEG", "/opt/homebrew/bin/ffmpeg")
out = sys.argv[1] if len(sys.argv) > 1 else "corpus"
only = sys.argv[sys.argv.index("--only") + 1] if "--only" in sys.argv else None
os.makedirs(out, exist_ok=True)
work = os.path.join(out, ".work"); os.makedirs(work, exist_ok=True)
rnd = random.Random(4200)
made = []

def ff(*args, ok=False):
    r = subprocess.run([FF, "-hide_banner", "-loglevel", "error", "-y", *args], capture_output=True, text=True)
    if r.returncode != 0 and not ok:
        print("ffmpeg failed:", " ".join(args), "\n", r.stderr[-400:], file=sys.stderr)
    return r.returncode == 0

V = ["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=8"]
A = ["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=8"]
H264 = ["-c:v", "libx264", "-preset", "ultrafast", "-g", "30", "-pix_fmt", "yuv420p"]
AAC = ["-c:a", "aac", "-b:a", "96k"]

def want(name): return only is None or only in name
def path(name): return os.path.join(out, name)
def read(p): return open(p, "rb").read()
def write(name, data):
    open(path(name), "wb").write(data); made.append(name)
def gen(name, *args):
    if want(name) and ff(*args, path(name)): made.append(name)
def base(name, *args):
    p = os.path.join(work, name)
    if not os.path.exists(p): ff(*V, *A, *args, p)
    return p

# --- base clips --------------------------------------------------------------------------------------------------
b_mp4 = base("b.mp4", *H264, *AAC, "-t", "8", "-movflags", "+faststart")
b_mp4_end = base("b-end.mp4", *H264, *AAC, "-t", "8")   # moov at the end
b_mkv = base("b.mkv", *H264, *AAC, "-t", "8")
b_avi = base("b.avi", "-c:v", "mpeg4", "-g", "30", "-c:a", "libmp3lame", "-t", "8")
b_ts = base("b.ts", *H264, *AAC, "-t", "8")
b_webm = base("b.webm", "-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-g", "30", "-c:a", "libopus", "-t", "8")
b_flv = base("b.flv", "-c:v", "flv", "-g", "30", "-c:a", "libmp3lame", "-ar", "44100", "-t", "8")
b_mov = base("b.mov", *H264, *AAC, "-t", "8")
b_ogg = os.path.join(work, "b.ogg")
if not os.path.exists(b_ogg): ff(*A, "-c:a", "libopus", "-t", "8", b_ogg)
b_wav = os.path.join(work, "b.wav")
if not os.path.exists(b_wav): ff(*A, "-t", "8", b_wav)
b_flac = os.path.join(work, "b.flac")
if not os.path.exists(b_flac): ff(*A, "-t", "8", b_flac)

def cut(src, name, fraction=None, at=None):
    if not want(name): return
    d = read(src); n = at if at is not None else int(len(d) * fraction)
    write(name, d[:n])

# --- 1. truncated, in every container ----------------------------------------------------------------------------
cut(b_mp4_end, "truncated-mp4-no-moov.mp4", 0.7)          # moov at the end cut off: not recoverable from mdat alone
cut(b_mp4, "truncated-mp4-faststart-half.mp4", 0.5)       # moov first, media cut: playable up to the cut
cut(b_mp4, "truncated-mp4-tiny.mp4", at=2000)
cut(b_mov, "truncated-mov-no-moov.mov", 0.8)
d = read(b_mkv)
cut(b_mkv, "truncated-mkv-cut-cluster.mkv", 0.55)
cues = d.rfind(b"\x1c\x53\xbb\x6b")
if cues > 0 and want("truncated-mkv-no-cues"): write("truncated-mkv-no-cues.mkv", d[:cues])
cut(b_mkv, "truncated-mkv-header-only.mkv", at=700)
d = read(b_avi)
idx = d.rfind(b"idx1")
if idx > 0 and want("truncated-avi"):
    write("truncated-avi-no-index.avi", d[:idx])
    z = bytearray(d); z[idx + 8:] = b"\x00" * (len(z) - idx - 8); write("damaged-avi-zeroed-index.avi", bytes(z))
    sh = bytearray(d); sh[idx + 8:idx + 8 + 16 * 40] = bytes(rnd.getrandbits(8) for _ in range(16 * 40)); write("damaged-avi-garbage-index.avi", bytes(sh))
cut(b_avi, "truncated-avi-half.avi", 0.5)
cut(b_ts, "truncated-ts-mid-packet.ts", at=188 * 700 + 77)
cut(b_webm, "truncated-webm-half.webm", 0.5)
cut(b_flv, "truncated-flv-half.flv", 0.5)
cut(b_ogg, "truncated-ogg-half.ogg", 0.5)
cut(b_wav, "truncated-wav-half.wav", 0.5)                 # header claims the full length
cut(b_flac, "truncated-flac-half.flac", 0.5)

# --- 2. damaged inside -------------------------------------------------------------------------------------------
def flip(src, name, start, end, count, chunk=1):
    if not want(name): return
    d = bytearray(read(src)); lo, hi = int(len(d) * start), int(len(d) * end)
    for _ in range(count):
        i = rnd.randrange(lo, hi)
        for k in range(chunk):
            if i + k < len(d): d[i + k] = rnd.getrandbits(8)
    write(name, bytes(d))
flip(b_mkv, "damaged-mkv-flipped-frames.mkv", 0.3, 0.7, 40)
flip(b_mp4, "damaged-mp4-flipped-frames.mp4", 0.3, 0.7, 40)
flip(b_avi, "damaged-avi-flipped-frames.avi", 0.3, 0.7, 40)
flip(b_ts, "damaged-ts-flipped-frames.ts", 0.2, 0.8, 120)
flip(b_webm, "damaged-webm-flipped-frames.webm", 0.3, 0.7, 40)
flip(b_flv, "damaged-flv-flipped-frames.flv", 0.3, 0.7, 40)
flip(b_ogg, "damaged-ogg-flipped.ogg", 0.3, 0.7, 20)
flip(b_flac, "damaged-flac-flipped.flac", 0.3, 0.7, 20)
flip(b_wav, "damaged-wav-flipped.wav", 0.3, 0.7, 200)
flip(b_mkv, "damaged-mkv-header-flipped.mkv", 0.0, 0.01, 6)
flip(b_mp4, "damaged-mp4-header-flipped.mp4", 0.0, 0.02, 6)
if want("damaged-mkv-zeroed-block"):
    z = bytearray(read(b_mkv)); a = int(len(z) * 0.45); z[a:a + 6000] = b"\x00" * 6000; write("damaged-mkv-zeroed-block.mkv", bytes(z))
if want("damaged-ts-dropped-packets"):
    d = read(b_ts); pk = [d[i:i + 188] for i in range(0, len(d) - 187, 188)]
    keep = [p for i, p in enumerate(pk) if i < 60 or rnd.random() > 0.04]
    write("damaged-ts-dropped-packets.ts", b"".join(keep))
if want("damaged-ts-no-keyframe-at-start"):
    d = read(b_ts); write("damaged-ts-no-keyframe-at-start.ts", d[188 * (len(d) // 188 // 4):])
if want("damaged-ts-garbage-between"):
    d = read(b_ts); h = (len(d) // 188 // 2) * 188
    write("damaged-ts-garbage-between.ts", d[:h] + bytes(rnd.getrandbits(8) for _ in range(5000)) + d[h:])
if want("damaged-ts-pcr-jump"):
    # second half carries timestamps 20 minutes later (remuxed with an offset, then joined): a PCR/PTS discontinuity
    p2 = os.path.join(work, "b-late.ts")
    if ff(*V, *A, *H264, *AAC, "-t", "4", "-output_ts_offset", "1200", p2):
        p1 = os.path.join(work, "b-early.ts"); ff(*V, *A, *H264, *AAC, "-t", "4", p1)
        write("damaged-ts-pcr-jump.ts", read(p1) + read(p2))

# --- 3. timestamp chaos ------------------------------------------------------------------------------------------
def setts(name, expr, fmt="matroska", extra=()):
    gen(name, *V, *A, *H264, *AAC, "-t", "8", "-bsf:v", f"setts={expr}", *extra, "-f", fmt)
setts("timestamps-negative-start.mkv", "ts=TS-5/TB")
gen("timestamps-negative-offset.mp4", *V, *A, *H264, *AAC, "-t", "8", "-output_ts_offset", "-3")
gen("timestamps-wrap-33bit.ts", *V, *A, *H264, *AAC, "-t", "8", "-output_ts_offset", "95441")
gen("timestamps-large-start.ts", *V, *A, *H264, *AAC, "-t", "8", "-output_ts_offset", "36000")
setts("timestamps-nonmonotonic.mkv", "ts='TS-if(gt(mod(N,40),35),20/TB,0)'")
setts("timestamps-huge-gap.mkv", "ts='TS+if(gte(N,120),10000/TB,0)'")
setts("timestamps-backwards-jump.mkv", "ts='TS-if(gte(N,120),100/TB,0)'")
setts("timestamps-no-dts.ts", "dts=NOPTS", fmt="mpegts")
gen("timestamps-bframes-no-dts.mkv", *V, *A, "-c:v", "libx264", "-preset", "ultrafast", "-bf", "3", "-g", "30", "-pix_fmt", "yuv420p", *AAC, "-t", "8", "-bsf:v", "setts=dts=NOPTS")
gen("timestamps-duplicate.mkv", *V, *A, *H264, *AAC, "-t", "8", "-bsf:v", "setts=ts='TS-mod(N,2)*0+0':pts='PTS-mod(N,5)/TB'")
gen("timestamps-all-zero-video.mkv", *V, *A, *H264, *AAC, "-t", "8", "-bsf:v", "setts=ts=0")

# --- 4. wrong metadata -------------------------------------------------------------------------------------------
if want("header-wrong-duration"):
    d = bytearray(read(b_mkv)); i = d.find(b"\x44\x89\x84")   # Duration, 4-byte float, in the Info element
    if i > 0: d[i + 3:i + 7] = struct.pack(">f", 90000000.0); write("header-wrong-duration-huge.mkv", bytes(d))
    d = bytearray(read(b_mkv)); i = d.find(b"\x44\x89\x84")
    if i > 0: d[i + 3:i + 7] = struct.pack(">f", 1000.0); write("header-wrong-duration-short.mkv", bytes(d))
    d = bytearray(read(b_mp4)); i = d.find(b"mvhd")
    if i > 0:
        # version 0: after type: version/flags(4) created(4) modified(4) timescale(4) duration(4)
        ts = struct.unpack(">I", d[i + 16:i + 20])[0]
        d[i + 20:i + 24] = struct.pack(">I", ts * 7200); write("header-wrong-duration-mp4-2h.mp4", bytes(d))
gen("zero-track-audio-one-packet.mkv", *V, "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=0.03", *H264, *AAC, "-t", "8", "-map", "0:v", "-map", "1:a")
gen("zero-track-video-one-frame.mkv", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=0.034", *A, *H264, *AAC, "-t", "8")
gen("one-frame.mp4", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30", "-frames:v", "1", *H264)
gen("one-frame-with-audio.mkv", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30", *A, "-frames:v", "1", *H264, *AAC)
if want("zero-bytes"): write("zero-bytes.mp4", b"")
if want("zero-bytes"): write("zero-bytes.mkv", b"")
if want("garbage"): write("garbage-random.mkv", bytes(rnd.getrandbits(8) for _ in range(200000)))
if want("garbage"): write("garbage-text.mp4", b"this is not a video file\n" * 500)
if want("garbage"): write("garbage-zeros.avi", b"\x00" * 100000)
if want("garbage"): write("garbage-riff-header.avi", b"RIFF\xff\xff\xff\x7fAVI LIST" + bytes(rnd.getrandbits(8) for _ in range(3000)))
if want("garbage"): write("garbage-ebml-header.mkv", b"\x1a\x45\xdf\xa3\xff" + bytes(rnd.getrandbits(8) for _ in range(3000)))

# --- 5. odd streams ----------------------------------------------------------------------------------------------
gen("odd-tiny-16x16.mkv", "-f", "lavfi", "-i", "testsrc2=size=16x16:rate=30:duration=4", *A, *H264, *AAC, "-t", "4")
gen("odd-huge-8k.mp4", "-f", "lavfi", "-i", "testsrc2=size=7680x4320:rate=5:duration=2", *A, "-c:v", "libx264", "-preset", "ultrafast", "-g", "5", "-pix_fmt", "yuv420p", *AAC, "-t", "2")
gen("odd-wide-aspect.mkv", "-f", "lavfi", "-i", "testsrc2=size=1920x64:rate=30:duration=4", *A, *H264, *AAC, "-t", "4")
gen("odd-tall.mkv", "-f", "lavfi", "-i", "testsrc2=size=64x1280:rate=30:duration=4", *A, *H264, *AAC, "-t", "4")
gen("odd-fps-1000.mkv", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=1000:duration=1", *A, *H264, *AAC, "-t", "2", "-g", "500")
gen("odd-fps-0.1.mkv", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=0.2:duration=30", "-f", "lavfi", "-i", "sine=frequency=440:duration=30", *H264, "-g", "1", *AAC, "-t", "30")
gen("odd-fps-1.mkv", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=1:duration=8", *A, *H264, *AAC, "-t", "8")
gen("odd-audio-only-after-3s-video-short.mkv", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=3", *A, *H264, *AAC, "-t", "8")
gen("odd-video-only-after-audio-ends.mkv", *V, "-f", "lavfi", "-i", "sine=frequency=440:duration=2", *H264, *AAC, "-t", "8")
gen("odd-late-audio-start.mkv", *V, "-itsoffset", "2", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=6", *H264, *AAC, "-t", "8")
gen("odd-late-video-start.mkv", "-itsoffset", "2", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=6", *A, *H264, *AAC, "-t", "8")
gen("odd-vfr.mkv", *V, *A, "-vf", "select='gt(random(0),0.4)'", "-fps_mode", "vfr", *H264, *AAC, "-t", "8")
gen("odd-vfr-sparse.mkv", *V, *A, "-vf", "select='not(mod(n,17))+not(mod(n,3))*lt(n,40)'", "-fps_mode", "vfr", *H264, *AAC, "-t", "8")
if want("odd-resolution-change"):
    p1 = os.path.join(work, "r1.ts"); p2 = os.path.join(work, "r2.ts")
    ff("-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=3", *A, *H264, *AAC, "-t", "3", p1)
    ff("-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=3", *A, *H264, *AAC, "-t", "3", "-output_ts_offset", "3", p2)
    write("odd-resolution-change.ts", read(p1) + read(p2))
if want("odd-codec-change"):
    p1 = os.path.join(work, "c1.ts"); p2 = os.path.join(work, "c2.ts")
    ff(*V, *A, *H264, *AAC, "-t", "3", p1)
    ff(*V, *A, "-c:v", "mpeg2video", "-g", "15", "-c:a", "mp2", "-t", "3", "-output_ts_offset", "3", p2)
    write("odd-codec-change.ts", read(p1) + read(p2))

for pf in ("yuv422p", "yuv444p", "yuv420p10le", "yuv422p10le", "yuv444p10le", "gray", "gray10le"):
    gen(f"odd-pixfmt-h264-{pf}.mkv", *V, *A, "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", pf, *AAC, "-t", "4")
for pf in ("yuv420p", "yuv420p10le", "yuv422p10le", "yuv444p10le", "yuv420p12le", "yuv422p12le", "yuv444p12le", "gray", "gray12le"):
    gen(f"odd-pixfmt-hevc-{pf}.mkv", *V, *A, "-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "log-level=none", "-pix_fmt", pf, *AAC, "-t", "4")
gen("odd-pixfmt-prores-444-alpha.mov", *V, *A, "-c:v", "prores_ks", "-profile:v", "4444", "-pix_fmt", "yuva444p10le", "-c:a", "pcm_s16le", "-t", "4")
gen("odd-pixfmt-prores-422hq.mov", *V, *A, "-c:v", "prores_ks", "-profile:v", "3", "-pix_fmt", "yuv422p10le", "-c:a", "pcm_s16le", "-t", "4")
gen("odd-pixfmt-vp9-alpha.webm", *V, *A, "-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-pix_fmt", "yuva420p", "-c:a", "libopus", "-t", "4")
gen("odd-pixfmt-vp9-profile2-10bit.webm", *V, *A, "-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-pix_fmt", "yuv420p10le", "-c:a", "libopus", "-t", "4")
gen("odd-pixfmt-ffv1-rgba.mkv", *V, *A, "-c:v", "ffv1", "-pix_fmt", "bgra", *AAC, "-t", "4")
gen("odd-pixfmt-rgb24-raw.avi", *V, *A, "-c:v", "rawvideo", "-pix_fmt", "rgb24", "-c:a", "pcm_s16le", "-t", "3")
gen("odd-pixfmt-mjpeg-422.avi", *V, *A, "-c:v", "mjpeg", "-pix_fmt", "yuvj422p", "-c:a", "pcm_s16le", "-t", "4")
gen("odd-pixfmt-av1-10bit.mkv", *V, *A, "-c:v", "libsvtav1", "-pix_fmt", "yuv420p10le", "-preset", "12", *AAC, "-t", "4")

# audio: sample formats, channel counts and layouts, rates
def audio(name, codec, extra=(), container="wav", src="sine=frequency=440:sample_rate=48000:duration=5"):
    gen(name + "." + container, "-f", "lavfi", "-i", src, "-c:a", codec, *extra, "-t", "5")
audio("odd-audio-u8", "pcm_u8")
audio("odd-audio-s24", "pcm_s24le")
audio("odd-audio-s32", "pcm_s32le")
audio("odd-audio-f32", "pcm_f32le")
audio("odd-audio-f64", "pcm_f64le")
audio("odd-audio-alaw-8k", "pcm_alaw", ("-ar", "8000"))
audio("odd-audio-mulaw-8k", "pcm_mulaw", ("-ar", "8000"))
audio("odd-audio-192k", "pcm_s24le", ("-ar", "192000"))
audio("odd-audio-8k", "pcm_s16le", ("-ar", "8000"))
audio("odd-audio-11025", "pcm_s16le", ("-ar", "11025"))
audio("odd-audio-flac-24bit-96k", "flac", ("-ar", "96000", "-sample_fmt", "s32"), "flac")
for layout, ch in (("mono", 1), ("stereo", 2), ("2.1", 3), ("3.0", 3), ("quad", 4), ("4.0", 4), ("5.0", 5), ("5.1", 6), ("6.1", 7), ("7.1", 8), ("5.1(side)", 6), ("7.1(wide)", 8)):
    safe = layout.replace("(", "-").replace(")", "")
    gen(f"odd-audio-{safe}-layout.mkv", *V, "-f", "lavfi", "-i", f"sine=frequency=440:sample_rate=48000:duration=5,aformat=channel_layouts={layout}", *H264, "-c:a", "flac", "-t", "5")
gen("odd-audio-unspecified-3ch.mkv", *V, "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=5,aformat=channel_layouts=3c", *H264, "-c:a", "flac", "-t", "5")
gen("odd-audio-24ch.mkv", *V, "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=5,aformat=channel_layouts=22.2", *H264, "-c:a", "pcm_s16le", "-t", "5")

# --- 6. wrong extensions (content sniffing) ----------------------------------------------------------------------
def copyas(src, name):
    if want(name): shutil.copy(src, path(name)); made.append(name)
copyas(b_mkv, "ext-mkv-named-mp4.mp4")
copyas(b_mp4, "ext-mp4-named-avi.avi")
copyas(b_avi, "ext-avi-named-mkv.mkv")
copyas(b_flac, "ext-flac-named-wav.wav")
copyas(b_ts, "ext-ts-named-mov.mov")
copyas(b_webm, "ext-webm-named-mp4.mp4")
copyas(b_mp4, "ext-mp4-no-extension")
copyas(b_mkv, "ext-mkv-named-txt.txt")
copyas(b_wav, "ext-wav-named-mp3.mp3")

# --- 7. closed captions (lane P's fixtures) under lane G's mutations ------------------------------------------------
# The caption reader sees the picture data before the decoder does, so damaged caption user data reaches it first. Mutations: cut the file
# in the middle of a caption packet, flip bytes anywhere, and overwrite only the caption payload (the "GA94" ATSC marker and what follows it).
FIX = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Fixtures")
def cc_source(name):
    p = os.path.join(FIX, name)
    return p if os.path.exists(p) else None
def cc_cut(src, name, fraction):
    if not want(name) or not src: return
    d = read(src); write(name, d[:int(len(d) * fraction)])
def cc_cut_inside_payload(src, name):
    # Cut right after the marker of the third caption packet: the count byte is there, the pairs it announces are not.
    if not want(name) or not src: return
    d = read(src); at = -1
    for _ in range(3): at = d.find(b"GA94", at + 1)
    if at > 0: write(name, d[:at + 6])
def cc_flip(src, name, count):
    if not want(name) or not src: return
    d = bytearray(read(src))
    for _ in range(count): d[rnd.randrange(int(len(d) * 0.3), int(len(d) * 0.9))] = rnd.getrandbits(8)   # the media part; a flipped index is the damaged-* index cases
    write(name, bytes(d))
def cc_payload(src, name, span, every=1, huge_count=False):
    if not want(name) or not src: return
    d = bytearray(read(src)); at = -1; n = 0
    if d.find(b"GA94") < 0: return                  # no ATSC caption data in this file (a QuickTime caption track): nothing to overwrite
    while True:
        at = d.find(b"GA94", at + 1)
        if at < 0: break
        n += 1
        if n % every: continue
        if huge_count and at + 5 < len(d): d[at + 5] = 0xFF                 # cc_count 31 with the pairs of a small packet behind it
        else:
            for k in range(span):
                if at + 5 + k < len(d): d[at + 5 + k] = rnd.getrandbits(8)
    write(name, bytes(d))
for src_name, tag, ext in [("cc-h264.ts", "h264-ts", "ts"), ("cc-mpeg2.ts", "mpeg2-ts", "ts"), ("cc-hevc.mp4", "hevc-mp4", "mp4"), ("cc-h264.mp4", "h264-mp4", "mp4"),
                           ("cc-rollup.ts", "rollup-ts", "ts"), ("cc-c608.mov", "c608-mov", "mov")]:
    s = cc_source(src_name)
    cc_cut(s, f"truncated-cc-{tag}-30.{ext}", 0.3)
    cc_cut(s, f"truncated-cc-{tag}-70.{ext}", 0.7)
    cc_cut_inside_payload(s, f"truncated-cc-{tag}-in-payload.{ext}")
    cc_flip(s, f"damaged-cc-{tag}-flipped.{ext}", 200)
    cc_payload(s, f"damaged-cc-{tag}-payload-random.{ext}", 24)
    cc_payload(s, f"damaged-cc-{tag}-payload-every-other.{ext}", 12, every=2)
    cc_payload(s, f"damaged-cc-{tag}-count-huge.{ext}", 0, huge_count=True)
for src_name in ["cc-teletext.ts", "bitmap-dvbsub.ts", "bitmap-xsub.avi", "cc-captions.scc", "cc-captions.mcc"]:
    s = cc_source(src_name)
    if s is None: continue
    stem, ext = os.path.splitext(src_name)
    cc_cut(s, f"truncated-{stem}-50{ext}", 0.5)
    cc_flip(s, f"damaged-{stem}-flipped{ext}", 120)

# --- Ogg audio and video with damaged pages (the seek hold-back in Demuxer reads ahead of a seek, so these must never hang or play wrongly) --
def ogg_pages(d):
    """(offset, length) of every complete page; stops at the first byte that is not a page."""
    pages, i = [], 0
    while i + 27 <= len(d) and d[i:i + 4] == b"OggS":
        n = d[i + 26]
        if i + 27 + n > len(d): break
        length = 27 + n + sum(d[i + 27:i + 27 + n])
        if i + length > len(d): break
        pages.append((i, length)); i += length
    return pages
def ogg_mutate(src, name, how):
    if not want(name) or not os.path.exists(src): return
    d = bytearray(read(src)); pages = ogg_pages(bytes(d))
    if len(pages) < 9: return
    mid = pages[len(pages) // 3: 2 * len(pages) // 3]
    if how == "granule":
        for o, _ in mid[::2]: d[o + 6:o + 14] = struct.pack("<q", rnd.randrange(0, 1 << 40))
    elif how == "granule-minus-one":
        for o, _ in mid: d[o + 6:o + 14] = b"\xff" * 8
    elif how == "crc":
        for o, _ in mid[::2]: d[o + 22:o + 26] = bytes(rnd.getrandbits(8) for _ in range(4))
    elif how == "sequence":
        for o, _ in mid[::2]: d[o + 18:o + 22] = struct.pack("<I", rnd.randrange(0, 1 << 20))
    elif how == "segments":
        for o, _ in mid[::3]: d[o + 26] = rnd.randrange(0, 256)
    elif how == "zeroed-body":
        for o, l in mid[::2]: d[o + 27 + d[o + 26]:o + l] = b"\x00" * (l - 27 - d[o + 26])
    elif how == "dropped":
        drop = {o for k, (o, _) in enumerate(mid) if k % 3 == 1}
        d = bytearray(b"".join(bytes(d[o:o + l]) for o, l in pages if o not in drop))
    elif how == "duplicated":
        o, l = mid[0]; d = d[:o + l] + d[o:o + l] * 3 + d[o + l:]
    elif how == "cut-in-page":
        o, l = pages[len(pages) // 2]; d = d[:o + 27 + (l - 27) // 2]
    elif how == "garbage-between":
        o, l = mid[len(mid) // 2]; d = d[:o] + bytes(rnd.getrandbits(8) for _ in range(30000)) + d[o:]
    elif how == "last-page-cut":
        o, l = pages[-1]; d = d[:o + 20]
    write(name, bytes(d))
o_vorbis = os.path.join(work, "o-vorbis.ogg"); o_flac = os.path.join(work, "o-flac.oga"); o_opus = os.path.join(work, "o-opus.opus"); o_video = os.path.join(work, "o-video.ogv")
LONG = ["-f", "lavfi", "-i", "aevalsrc=0.3*sin(2*PI*(300*t+20*t*t))|0.3*sin(2*PI*(400*t+10*t*t)):s=48000:d=40"]
if not os.path.exists(o_vorbis): ff(*LONG, "-t", "40", "-ac", "2", "-strict", "-2", "-c:a", "vorbis", "-f", "ogg", o_vorbis)
if not os.path.exists(o_flac): ff(*LONG, "-t", "40", "-ac", "2", "-c:a", "flac", "-f", "ogg", o_flac)
if not os.path.exists(o_opus): ff(*LONG, "-t", "40", "-ac", "2", "-c:a", "libopus", "-f", "ogg", o_opus)
if not os.path.exists(o_video): ff(*V, *A, "-c:v", "libvpx", "-g", "15", "-b:v", "200k", "-c:a", "libopus", "-t", "8", "-f", "ogg", o_video)
for tag, src, ext in [("vorbis", o_vorbis, "ogg"), ("flac", o_flac, "oga"), ("opus", o_opus, "opus"), ("video", o_video, "ogv")]:
    cut(src, f"truncated-ogg{tag}-30.{ext}", 0.3)
    cut(src, f"truncated-ogg{tag}-70.{ext}", 0.7)
    flip(src, f"damaged-ogg{tag}-flipped.{ext}", 0.3, 0.7, 30)
    for how in ["granule", "granule-minus-one", "crc", "sequence", "segments", "zeroed-body", "dropped", "duplicated", "cut-in-page", "garbage-between", "last-page-cut"]:
        ogg_mutate(src, f"damaged-ogg{tag}-{how}.{ext}" if not how.startswith(("cut", "last")) else f"truncated-ogg{tag}-{how}.{ext}", how)

# --- done --------------------------------------------------------------------------------------------------------
shutil.rmtree(work, ignore_errors=True)
print(f"{len(made)} files in {out}")
