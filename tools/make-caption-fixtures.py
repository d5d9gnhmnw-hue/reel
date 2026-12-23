#!/usr/bin/env python3
"""Builds the closed-caption fixtures in Fixtures/ from one known caption script.

ffmpeg here can read .scc files but cannot author embedded captions (its encoders only pass A53 side data through when a decoder
already produced it), so the caption bytes are made here: the script below is written as EIA-608 byte pairs with odd parity, the
pairs are put one per video frame (field 1; field 2 carries nulls), and the result is written as
  * Fixtures/cc-captions.scc          the same pairs as a Scenarist file (29.97 fps non-drop time codes)
  * Fixtures/cc-h264.ts / .mp4        H.264 with B-frames, one ATSC A/53 SEI (country B5, provider 0031, GA94) per picture
  * Fixtures/cc-hevc.mp4              the same in HEVC (prefix SEI)
  * Fixtures/cc-mpeg2.ts              MPEG-2 video with user data (GA94) after every picture header
  * Fixtures/cc-rollup.ts             roll-up (RU3) captions in H.264
  * Fixtures/cc-none.ts               H.264 with A53 blocks that carry only nulls (a stream that offers captions but has none yet)
  * Fixtures/cc-captions.mcc         the same through ffmpeg's MacCaption writer
  * Fixtures/cc-c608.mov             a QuickTime movie whose captions are a separate track (c608)
  * Fixtures/cc-teletext.ts          H.264 with captions plus a Teletext stream (junk data; the menu must list it as unavailable)
  * Fixtures/cc-expected.json         what each file should show (times in seconds, text)
Usage: tools/make-caption-fixtures.py   (needs Homebrew ffmpeg; the output is committed, the tests do not need this script)
"""
import json, os, struct, subprocess, sys, tempfile

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
OUT = os.path.join(ROOT, "Fixtures")
FFMPEG = "/opt/homebrew/bin/ffmpeg"
FFPROBE = "/opt/homebrew/bin/ffprobe"
FPS_NUM, FPS_DEN = 30000, 1001
FRAMES = 150                      # about 5 s


def parity(b):
    return b | 0x80 if bin(b & 0x7F).count("1") % 2 == 0 else b & 0x7F


def pair(b1, b2):
    return (parity(b1), parity(b2))


def ctrl(b2, ch=0x14):
    return [pair(ch, b2)] * 2          # control codes are sent twice


PAC_ROWS = {1: (0x11, 0x40), 2: (0x11, 0x60), 3: (0x12, 0x40), 4: (0x12, 0x60), 5: (0x15, 0x40), 6: (0x15, 0x60), 7: (0x16, 0x40),
            8: (0x16, 0x60), 9: (0x17, 0x40), 10: (0x17, 0x60), 11: (0x10, 0x40), 12: (0x13, 0x40), 13: (0x13, 0x60),
            14: (0x14, 0x40), 15: (0x14, 0x60)}


def pac(row, indent=0):
    b1, b2 = PAC_ROWS[row]
    return [pair(b1, b2 + 0x10 + (indent // 4) * 2)] * 2     # white, indent (0x50 base = indent 0)


def text(s):
    data = [ord(c) for c in s]
    if len(data) % 2: data.append(0)
    return [pair(data[i], data[i + 1]) if data[i + 1] else (parity(data[i]), 0x80) for i in range(0, len(data), 2)]


RCL, ENM, EOC, EDM, CR, RU3 = 0x20, 0x2E, 0x2F, 0x2C, 0x2D, 0x26


def popon(lines):
    out = ctrl(RCL) + ctrl(ENM)
    for row, t in lines:
        out += pac(row) + text(t)
    return out


def at(wire, frame, pairs):
    for i, p in enumerate(pairs):
        assert frame + i not in wire, (frame, i)
        wire[frame + i] = p
    return frame + len(pairs)


def popon_script():
    """Two pop-on captions; returns (wire, expected cues). The first EOC pair of each caption is the frame it is shown."""
    wire, cues = {}, []
    body = popon([(14, "HELLO POP ON"), (15, "SECOND LINE")])
    at(wire, 8, body)
    show = 8 + len(body)                       # first EOC pair
    at(wire, show, ctrl(EOC))
    erase = show + 45
    at(wire, erase, ctrl(EDM))
    cues.append((show, erase, "HELLO POP ON\nSECOND LINE"))
    body = popon([(15, "AFTER A GAP")])
    start = erase + 12
    at(wire, start, body)
    show2 = start + len(body)
    at(wire, show2, ctrl(EOC))
    erase2 = show2 + 40
    at(wire, erase2, ctrl(EDM))
    cues.append((show2, erase2, "AFTER A GAP"))
    return wire, cues


def rollup_script():
    wire = {}
    f = at(wire, 6, ctrl(RU3))
    f = at(wire, f, ctrl(CR) + pac(15) + text("ROLL ONE"))
    f += 20
    f = at(wire, f, ctrl(CR) + pac(15) + text("ROLL TWO"))
    f += 20
    f = at(wire, f, ctrl(CR) + pac(15) + text("ROLL THREE"))
    f += 20
    f = at(wire, f, ctrl(CR))
    f += 15
    at(wire, f, ctrl(EDM))
    return wire


def triplets(wire, frame, field2_nulls=True):
    out = bytearray()
    p = wire.get(frame)
    if p is not None:
        out += bytes([0xFC, p[0], p[1]])
    else:
        out += bytes([0xFC, 0x80, 0x80])
    if field2_nulls:
        out += bytes([0xFD, 0x80, 0x80])
    return bytes(out)


def a53_payload(trip):
    count = len(trip) // 3
    return bytes([0xB5, 0x00, 0x31]) + b"GA94" + bytes([0x03, 0x40 | count, 0xFF]) + trip + bytes([0xFF])


def escape(rbsp):
    out = bytearray(); zeros = 0
    for b in rbsp:
        if zeros >= 2 and b <= 3:
            out.append(3); zeros = 0
        out.append(b)
        zeros = zeros + 1 if b == 0 else 0
    return bytes(out)


def sei_message(payload):
    size = len(payload)
    msg = bytes([4]) + bytes([255] * (size // 255)) + bytes([size % 255]) + payload
    return msg + b"\x80"


def sei_nal_h264(trip):
    return b"\x00\x00\x00\x01" + bytes([0x06]) + escape(sei_message(a53_payload(trip)))


def sei_nal_hevc(trip):
    return b"\x00\x00\x00\x01" + bytes([39 << 1, 1]) + escape(sei_message(a53_payload(trip)))


def run(*args):
    r = subprocess.run(args, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    if r.returncode: sys.exit('failed: %s\n%s' % (' '.join(args), r.stderr[-1500:]))


def timing(path):
    """For every video packet of `path`, in decode order: display index, pts and dts in 90 kHz units (pts/dts start at 1 s)."""
    def probe(*args):
        return subprocess.run([FFPROBE, "-v", "error", "-select_streams", "v:0", *args, path], check=True, capture_output=True, text=True).stdout.split()
    rows = [r.split(",") for r in probe("-show_entries", "packet=pts,dts,flags", "-of", "csv=p=0")]
    n, d = [int(x) for x in probe("-show_entries", "stream=time_base", "-of", "csv=p=0")[0].strip(",").split("/")]
    pts = [int(r[0]) for r in rows]; dts = [int(r[1]) for r in rows]
    first = min(pts)
    scale = n * 90000 / d
    orders = [round((p - first) * n / d * FPS_NUM / FPS_DEN) for p in pts]
    base90 = 90000
    return orders, [round((p - first) * scale) + base90 for p in pts], [round((x - first) * scale) + base90 for x in dts], [r[2].startswith("K") for r in rows]


def crc32_mpeg(data):
    crc = 0xFFFFFFFF
    for b in data:
        crc ^= b << 24
        for _ in range(8):
            crc = ((crc << 1) ^ 0x04C11DB7) & 0xFFFFFFFF if crc & 0x80000000 else (crc << 1) & 0xFFFFFFFF
    return crc


def ts_packets(pid, payload, counter, pcr=None, random_access=False):
    out = bytearray(); first = True; i = 0
    while first or i < len(payload):
        af = None                                  # adaptation field bytes after its length byte; None = no field
        if first and pcr is not None:
            base, ext = divmod(pcr, 300)
            base &= (1 << 33) - 1
            af = bytearray([0x10 | (0x40 if random_access else 0), (base >> 25) & 0xFF, (base >> 17) & 0xFF, (base >> 9) & 0xFF, (base >> 1) & 0xFF,
                            ((base & 1) << 7) | 0x7E | (ext >> 8), ext & 0xFF])
        space = 184 - (1 + len(af) if af is not None else 0)
        chunk = payload[i:i + space]
        if len(chunk) < space:
            need = space - len(chunk)
            if af is None:
                af = bytearray() if need == 1 else bytearray([0x00]) + bytearray(b"\xff" * (need - 2))
            else:
                af += bytearray(b"\xff" * need)
        header = bytes([0x47, (0x40 if first else 0) | (pid >> 8), pid & 0xFF, (0x30 if af is not None else 0x10) | (counter[pid] & 0x0F)])
        counter[pid] = (counter[pid] + 1) & 0x0F
        pkt = header + ((bytes([len(af)]) + bytes(af)) if af is not None else b"") + chunk
        assert len(pkt) == 188, (len(pkt), None if af is None else len(af), len(chunk))
        out += pkt
        i += len(chunk); first = False
    return bytes(out)


def section(table_id, body):
    sec = bytes([table_id]) + struct.pack(">H", 0xB000 | (len(body) + 4)) + body
    return sec + struct.pack(">I", crc32_mpeg(sec))


def pes_video(pts, dts, es):
    def stamp(marker, v):
        return bytes([(marker << 4) | ((v >> 29) & 0x0E) | 1, (v >> 22) & 0xFF, ((v >> 14) & 0xFE) | 1, (v >> 7) & 0xFF, ((v << 1) & 0xFE) | 1])
    if pts == dts:
        return b"\x00\x00\x01\xE0\x00\x00\x80\x80\x05" + stamp(2, pts) + es
    return b"\x00\x00\x01\xE0\x00\x00\x80\xC0\x0A" + stamp(3, pts) + stamp(1, dts) + es


def teletext_packets(count, first_pts):
    """PES packets of a Teletext stream (EBU data: identifier 0x10, then 46-byte data units with junk inside): enough for a demuxer to find the stream."""
    out = []
    for k in range(count):
        payload = bytes([0x10]) + (bytes([0x03, 0x2C]) + bytes((0xE4 if i == 1 else (i * 7 + k) & 0xFF) for i in range(44))) * 2
        pts = first_pts + k * 3003 * 15
        pts_bytes = bytes([0x21 | ((pts >> 29) & 0x0E), (pts >> 22) & 0xFF, ((pts >> 14) & 0xFE) | 1, (pts >> 7) & 0xFF, ((pts << 1) & 0xFE) | 1])
        body = bytes([0x84, 0x80, 0x24]) + pts_bytes + b"\xff" * 31 + payload      # header data length 0x24: PTS and stuffing, as the spec has it
        out.append((pts, b"\x00\x00\x01\xBD" + struct.pack(">H", len(body)) + body))
    return out


def write_ts(path, units, stream_type, teletext=False):
    """units: [(pts, dts, bytes of one access unit, is a random access point)] in decode order → a transport stream with the video (PID 0x101)
    and, when asked, a Teletext stream (PID 0x102, private data with the teletext descriptor, language eng)."""
    counter = {0: 0, 0x100: 0, 0x101: 0, 0x102: 0}
    pat = section(0x00, struct.pack(">H", 1) + bytes([0xC1, 0x00, 0x00]) + struct.pack(">HH", 1, 0xE000 | 0x100))
    es = bytes([stream_type]) + struct.pack(">H", 0xE000 | 0x101) + struct.pack(">H", 0xF000)
    if teletext:
        descriptor = bytes([0x56, 5]) + b"eng" + bytes([0x11, 0x88])         # teletext descriptor: subtitle page, magazine 1, page 88
        es += bytes([0x06]) + struct.pack(">H", 0xE000 | 0x102) + struct.pack(">H", 0xF000 | len(descriptor)) + descriptor
    pmt = section(0x02, struct.pack(">H", 1) + bytes([0xC1, 0, 0]) + struct.pack(">H", 0xE000 | 0x101) + struct.pack(">H", 0xF000) + es)
    out = bytearray()
    def psi(pid, sec): return ts_packets(pid, b"\x00" + sec, counter)
    extra = teletext_packets(8, units[0][0]) if teletext else []
    for k, (pts, dts, es_bytes, key) in enumerate(units):
        if k % 15 == 0: out += psi(0, pat) + psi(0x100, pmt)
        out += ts_packets(0x101, pes_video(pts, dts, es_bytes), counter, pcr=max(0, dts - 9000) * 300, random_access=key)
        while extra and extra[0][0] <= dts + 3003:
            out += ts_packets(0x102, extra.pop(0)[1], counter)
    open(path, "wb").write(out)


def split_annexb(data):
    """Start-code positions of every NAL unit of an Annex-B stream."""
    pos, i = [], 0
    while True:
        i = data.find(b"\x00\x00\x01", i)
        if i < 0: break
        start = i - 1 if i > 0 and data[i - 1] == 0 else i
        pos.append((start, i + 3))
        i += 3
    return pos


def h264_units(data, hevc=False):
    """[(is_vcl, nal bytes incl. start code)] in order."""
    marks = split_annexb(data)
    units = []
    for k, (start, payload) in enumerate(marks):
        end = marks[k + 1][0] if k + 1 < len(marks) else len(data)
        nal = data[start:end]
        header = data[payload]
        t = (header >> 1) & 0x3F if hevc else header & 0x1F
        vcl = (t < 32) if hevc else (1 <= t <= 5)
        units.append((vcl, nal))
    return units


def build_video(codec, bframes, workdir, frames=FRAMES, size="160x90"):
    base = os.path.join(workdir, "base-%s.mp4" % codec)
    enc = ["-c:v", "libx264", "-x264-params", "keyint=45:min-keyint=45:scenecut=0:bframes=%d:b-adapt=0:slices=1" % bframes, "-bf", str(bframes)] if codec == "h264" else \
          ["-c:v", "libx265", "-x265-params", "keyint=45:min-keyint=45:scenecut=0:bframes=%d:b-adapt=0:log-level=none:frame-threads=1" % bframes] if codec == "hevc" else \
          ["-c:v", "mpeg2video", "-bf", str(bframes), "-g", "15", "-b:v", "400k"]
    run(FFMPEG, "-y", "-f", "lavfi", "-i", "testsrc2=size=%s:rate=%d/%d" % (size, FPS_NUM, FPS_DEN), "-frames:v", str(frames), "-pix_fmt", "yuv420p",
        *enc, "-an", base)
    return base


def elementary(base, codec, workdir):
    es = os.path.join(workdir, "es.%s" % codec)
    bsf = ["-bsf:v", "h264_mp4toannexb"] if codec == "h264" else ["-bsf:v", "hevc_mp4toannexb"] if codec == "hevc" else []
    fmt = {"h264": "h264", "hevc": "hevc", "mpeg2": "mpeg2video"}[codec]
    run(FFMPEG, "-y", "-i", base, "-c:v", "copy", *bsf, "-f", fmt, es)
    return open(es, "rb").read()


def inject_h264(data, orders, wire, nulls=False, hevc=False):
    """Access units (decode order) with one A/53 SEI NAL before each picture's first slice."""
    aus = []; cur = bytearray(); seen_vcl = False
    for vcl, nal in h264_units(data, hevc=hevc):
        if seen_vcl:
            aus.append(bytes(cur)); cur = bytearray(); seen_vcl = False
        if vcl:
            trip = triplets({} if nulls else wire, orders[len(aus)])
            cur += sei_nal_hevc(trip) if hevc else sei_nal_h264(trip)
            seen_vcl = True
        cur += nal
    aus.append(bytes(cur))
    assert len(aus) == len(orders), (len(aus), len(orders))
    return aus


def inject_mpeg2(data, orders, wire):
    """Access units with user data (start code 000001B2: GA94, type, flags, triplets, marker) between each picture's headers and its first slice."""
    positions = []
    j = 0
    while True:
        j = data.find(b"\x00\x00\x01\x00", j)
        if j < 0: break
        positions.append(j); j += 4
    assert len(positions) == len(orders), (len(positions), len(orders))
    starts = []
    for n, p in enumerate(positions):
        lo = positions[n - 1] + 4 if n else 0
        cands = [x for x in (data.rfind(b"\x00\x00\x01\xB3", lo, p), data.rfind(b"\x00\x00\x01\xB8", lo, p)) if x >= 0]
        starts.append(min(cands) if cands else p)
    starts[0] = 0
    aus = []
    for n, p in enumerate(positions):
        end = starts[n + 1] if n + 1 < len(starts) else len(data)
        body = data[starts[n]:end]
        first_slice = body.find(b"\x00\x00\x01\x01", p - starts[n])
        user = b"\x00\x00\x01\xB2" + a53_payload(triplets(wire, orders[n]))[3:]
        aus.append(body[:first_slice] + user + body[first_slice:])
    return aus


def scc_text(wire, frames):
    def tc(f):
        s, fr = divmod(f, 30)
        return "00:00:%02d:%02d" % (s, fr)
    lines = ["Scenarist_SCC V1.0", ""]
    f = 0
    run_start = None; words = []
    for f in range(frames + 1):
        p = wire.get(f)
        if p is not None:
            if run_start is None: run_start = f
            words.append("%02x%02x" % p)
        elif words:
            lines.append(tc(run_start) + "\t" + " ".join(words)); lines.append("")
            run_start = None; words = []
    if words:
        lines.append(tc(run_start) + "\t" + " ".join(words)); lines.append("")
    return "\n".join(lines)


def mux(aus, timing_rows, stream_type, container, name, workdir, hevc=False, teletext=False):
    """Video-only transport stream written here, then ffmpeg adds a tone and remuxes (copy) into the final container."""
    orders, pts, dts, keys = timing_rows
    video = os.path.join(workdir, "video-only.ts")
    write_ts(video, [(pts[i], dts[i], aus[i], keys[i]) for i in range(len(aus))], stream_type, teletext=teletext)
    out = os.path.join(OUT, name)
    staged = os.path.join(workdir, "with-audio.ts")
    run(FFMPEG, "-y", "-i", video, "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-map", "0:v", "-map", "0:s?", "-map", "0:d?", "-map", "1:a", "-c:v", "copy", "-c:s", "copy", "-c:d", "copy",
        "-c:a", "aac", "-b:a", "48k", "-shortest", staged)
    if container == "ts":
        os.replace(staged, out)
    else:
        run(FFMPEG, "-y", "-i", staged, "-c", "copy", *(["-tag:v", "hvc1"] if hevc else []), out)
    return out


def main():
    os.makedirs(OUT, exist_ok=True)
    work = tempfile.mkdtemp(prefix="reel-cc-")
    wire, cues = popon_script()
    roll = rollup_script()
    expected = {"fps": FPS_NUM / FPS_DEN,
                "popOn": [{"start": a * FPS_DEN / FPS_NUM, "end": b * FPS_DEN / FPS_NUM, "text": t} for a, b, t in cues]}
    open(os.path.join(OUT, "cc-captions.scc"), "w").write(scc_text(wire, FRAMES))
    open(os.path.join(OUT, "cc-rollup.scc"), "w").write(scc_text(roll, FRAMES))
    # MacCaption: ffmpeg's own writer (it also reads the file back, which is what the player relies on)
    run(FFMPEG, "-y", "-i", os.path.join(OUT, "cc-captions.scc"), "-map", "0:s", "-c", "copy", "-override_time_code_rate", "30000/1001", os.path.join(OUT, "cc-captions.mcc"))
    # A QuickTime movie with a separate caption track (c608): plain video, no captions inside the pictures
    plain = build_video("h264", 0, work, frames=90)
    run(FFMPEG, "-y", "-i", plain, "-i", os.path.join(OUT, "cc-captions.scc"), "-map", "0:v", "-map", "1:s", "-c", "copy", os.path.join(OUT, "cc-c608.mov"))
    for codec, container, name in (("h264", "ts", "cc-h264.ts"), ("h264", "mp4", "cc-h264.mp4"), ("hevc", "mp4", "cc-hevc.mp4")):
        base = build_video(codec, 2, work)
        t = timing(base)
        aus = inject_h264(elementary(base, codec, work), t[0], wire, hevc=codec == "hevc")
        mux(aus, t, 0x1B if codec == "h264" else 0x24, container, name, work, hevc=codec == "hevc")
    base = build_video("h264", 2, work)
    t = timing(base)
    data = elementary(base, "h264", work)
    mux(inject_h264(data, t[0], roll), t, 0x1B, "ts", "cc-rollup.ts", work)
    mux(inject_h264(data, t[0], {}, nulls=True), t, 0x1B, "ts", "cc-none.ts", work)
    mux(inject_h264(data, t[0], wire), t, 0x1B, "ts", "cc-teletext.ts", work, teletext=True)
    base = build_video("mpeg2", 2, work)
    t = timing(base)
    mux(inject_mpeg2(elementary(base, "mpeg2", work), t[0], wire), t, 0x02, "ts", "cc-mpeg2.ts", work)
    json.dump(expected, open(os.path.join(OUT, "cc-expected.json"), "w"), indent=1)
    print("wrote caption fixtures to", OUT)


if __name__ == "__main__":
    main()
