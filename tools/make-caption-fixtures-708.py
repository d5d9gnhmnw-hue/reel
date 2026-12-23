#!/usr/bin/env python3
"""Builds the second round of closed-caption fixtures (lane Q), on top of tools/make-caption-fixtures.py:

  * Fixtures/cc-708.ts        H.264 with B-frames, 10 s: CEA-708 services 1 (English: pop-on, roll-up, colours/italics, special characters),
                              2 (Spanish: windows typed visibly) and 3 (French: a delay command) AND the 608 CC1 pop-on script; the PMT carries a
                              caption service descriptor (eng, spa, fra)
  * Fixtures/cc-708.mp4       the same pictures in MP4 (AVFoundation reads this one: the independent cross-check)
  * Fixtures/cc-708-only.ts   service 1 only (608 carries nulls)
  * Fixtures/cc-608-more.ts   CC1, CC2, CC3, CC4 and the text channel T1, with XDS packets on field 2
  * Fixtures/cc-xds-only.ts   CC1 plus XDS packets on field 2 (CC3 must not be listed)
  * Fixtures/cc-dvd.ts        MPEG-2 with the DVD user data form ("CC" 0x4343, 0x01, 0xF8)
  * Fixtures/cc-scte20.ts     MPEG-2 with SCTE-20 user data
  * Fixtures/cc-av1.mkv       AV1 with ITU-T T.35 metadata OBUs
  * Fixtures/cc-708-expected.json   what each fixture should show (times in seconds on the stream timeline, text)
The bytes are made here (ffmpeg cannot author embedded captions); the tests do not need this script.
Usage: tools/make-caption-fixtures-708.py
"""
import importlib.util, json, os, struct, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("cc", os.path.join(HERE, "make-caption-fixtures.py"))
cc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cc)

FRAMES = 360
FPS = cc.FPS_NUM / cc.FPS_DEN


def trip(kind, a, b):
    return bytes([0xF8 | 0x04 | kind, a, b])


NULL608 = (0x80, 0x80)


class Frames:
    """What each frame carries: a field 1 pair, a field 2 pair and DTVCC triplets."""
    def __init__(self):
        self.f1, self.f2, self.dtvcc = {}, {}, {}

    def triplets(self, frame):
        p1 = self.f1.get(frame, NULL608)
        p2 = self.f2.get(frame, NULL608)
        out = trip(0, *p1) + trip(1, *p2)
        for t in self.dtvcc.get(frame, []): out += t
        return out


def schedule(table, frame, pairs):
    for i, p in enumerate(pairs):
        assert frame + i not in table, (frame, i)
        table[frame + i] = p
    return frame + len(pairs)


# ---- CEA-708 encoder -------------------------------------------------------------------------------------------------------------------

def DF(win, rows, cols, anchor_point=7, av=90, ah=50, visible=True, wstyle=1, pstyle=1, relative=True, prio=0):
    return bytes([0x98 + win, (0x20 if visible else 0) | 0x10 | 0x08 | prio, (0x80 if relative else 0) | av, ah, (anchor_point << 4) | (rows - 1), cols - 1, (wstyle << 3) | pstyle])


def CW(n): return bytes([0x80 + n])
def DSW(mask): return bytes([0x89, mask])
def HDW(mask): return bytes([0x8A, mask])
def DLW(mask): return bytes([0x8C, mask])
def CLW(mask): return bytes([0x88, mask])
def DLY(tenths): return bytes([0x8D, tenths])
def SPC(fg): return bytes([0x91, fg, 0x00, 0x00])             # foreground byte, black solid background, black edge
def SPA(italic=False, underline=False): return bytes([0x90, 0x01, (0x80 if italic else 0) | (0x40 if underline else 0)])
FF, CR = b"\x0c", b"\x0d"
WHITE, RED, GREEN = 0x3F, 0x30, 0x0C


def G2(code): return bytes([0x10, code])


class Service:
    def __init__(self, number):
        self.number = number
        self.items = []      # (frame, bytes, label)

    def add(self, frame, data, label=None):
        self.items.append((frame, data, label))


class Packer:
    """Puts the services' commands into DTVCC packets, a few bytes per frame, and remembers on which frame the last byte of each labelled command left."""
    def __init__(self, services, budget=18):
        self.services, self.budget = services, budget
        self.sent = {}

    def run(self, frames, last):
        pending = {s.number: sorted([(f, d, l) for f, d, l in s.items], key=lambda x: x[0]) for s in self.services}
        queues = {s.number: [] for s in self.services}       # bytes with the label of the command they end
        sequence = 0
        for frame in range(last):
            for s in self.services:
                while pending[s.number] and pending[s.number][0][0] <= frame:
                    f, data, label = pending[s.number].pop(0)
                    for k, b in enumerate(data): queues[s.number].append((b, label if k == len(data) - 1 else None))
            blocks, used = [], 0
            for s in self.services:
                q = queues[s.number]
                take = min(len(q), 31, self.budget - used - 1) if self.budget - used > 1 else 0
                if take <= 0: continue
                chunk, queues[s.number] = q[:take], q[take:]
                blocks.append(bytes([(min(s.number, 7) << 5) | take]) + (bytes([s.number]) if s.number >= 7 else b"") + bytes(b for b, _ in chunk))
                used += 1 + take
                for b, label in chunk:
                    if label: self.sent[(s.number, label)] = frame
            if not blocks: continue
            body = b"".join(blocks)
            if (1 + len(body)) % 2: body += b"\x00"
            packet = bytes([(sequence << 6) | ((1 + len(body)) // 2)]) + body
            sequence = (sequence + 1) & 3
            trips = [trip(3, packet[0], packet[1])]
            for i in range(2, len(packet), 2): trips.append(trip(2, packet[i], packet[i + 1] if i + 1 < len(packet) else 0))
            frames.dtvcc[frame] = trips


def text708(s): return s.encode("latin-1")


def service_scripts():
    """Returns (services, expected) for cc-708.ts. Expected times come from the packer afterwards (labels)."""
    s1, s2, s3 = Service(1), Service(2), Service(3)
    # Service 1, pop-on: a hidden window is filled, then shown (DSW) and hidden again (HDW).
    s1.add(6, DF(0, 2, 32, visible=False) + CW(0) + text708("HELLO 708 POP ON") + CR + text708("SECOND LINE"))
    s1.add(12, DSW(0x01), "show1")
    s1.add(70, HDW(0x01), "hide1")
    s1.add(80, CW(0) + FF + text708("AFTER A GAP"))
    s1.add(86, DSW(0x01), "show2")
    s1.add(130, HDW(0x01), "hide2")
    # Roll-up window (style 4), three rows.
    s1.add(140, DF(1, 3, 32, wstyle=4) + CW(1) + text708("ROLL ONE"), "roll1")
    s1.add(160, CR + text708("ROLL TWO"), "roll2")
    s1.add(180, CR + text708("ROLL THREE"), "roll3")
    s1.add(205, DLW(0x02), "rolldone")
    # Colours and italics in a visible window.
    s1.add(215, DF(2, 1, 32, wstyle=3) + CW(2) + SPC(RED) + SPA(italic=True) + text708("RED ITALIC") + SPA() + SPC(WHITE) + text708(" AND PLAIN"), "styled")
    s1.add(250, DLW(0x04), "styleddone")
    # Special characters: G1 e-acute, G2 curly quotes, the music note (G0 0x7F).
    s1.add(258, DF(3, 1, 32, wstyle=3) + CW(3) + b"CAF" + bytes([0xE9]) + b" " + G2(0x33) + b"QUOTE" + G2(0x34) + b" " + bytes([0x7F]), "special")
    s1.add(300, DLW(0x08), "specialdone")
    # Service 2 (Spanish): a visible window typed in place.
    s2.add(20, DF(0, 1, 32, wstyle=3) + CW(0) + text708("HOLA SERVICIO DOS"), "hola")
    s2.add(110, DLW(0x01), "holadone")
    # Service 3 (French): a delay. The second text is sent with the first and shows one second after the delay command is reached.
    s3.add(24, DF(0, 1, 32, wstyle=3) + CW(0) + text708("AVANT LE DELAI") + DLY(10) + FF + text708("APRES LE DELAI"), "delay")
    return [s1, s2, s3]


# ---- CEA-608 more channels --------------------------------------------------------------------------------------------------------------

def pac2(row, channel2=False):
    b1, b2 = cc.PAC_ROWS[row]
    return [cc.pair(b1 | (0x08 if channel2 else 0), b2 + 0x10)] * 2


def ctrl2(code, field, channel2):
    first = (0x14 if field == 0 else 0x15) | (0x08 if channel2 else 0)
    return [cc.pair(first, code)] * 2


def popon_channel(field, channel2, lines):
    out = ctrl2(cc.RCL, field, channel2) + ctrl2(cc.ENM, field, channel2)
    for row, t in lines: out += pac2(row, channel2) + cc.text(t)
    return out


def xds_packet(kind, payload):
    """An XDS packet: start byte, type, data pairs, end 0x0F and a checksum."""
    data = [0x01, kind] + list(payload)
    if len(data) % 2: data.append(0)
    pairs = [(data[i], data[i + 1]) for i in range(0, len(data), 2)]
    total = sum(data) + 0x0F
    checksum = (128 - (total % 128)) % 128
    pairs.append((0x0F, checksum))
    return [cc.pair(a, b) for a, b in pairs]


def more608():
    f = Frames()
    exp = {}
    # CC1 pop-on (the standard script) on field 1 frames 8..; CC2 pop-on later on the same field.
    wire, cues = cc.popon_script()
    for k, v in wire.items(): f.f1[k] = v
    end1 = max(wire) + 1
    start = end1 + 5
    body = popon_channel(0, True, [(15, "SEGUNDO CANAL")])
    nxt = schedule(f.f1, start, body)
    schedule(f.f1, nxt, ctrl2(cc.EOC, 0, True)); exp["cc2show"] = nxt
    schedule(f.f1, nxt + 40, ctrl2(cc.EDM, 0, True)); exp["cc2hide"] = nxt + 40
    # Field 2: XDS first (program name), then CC3 pop-on, an XDS packet in the middle of nothing, then CC4.
    f2 = 6
    f2 = schedule(f.f2, f2, xds_packet(0x03, [ord(c) for c in "SOME PROGRAM"]))
    f2 = schedule(f.f2, f2 + 4, popon_channel(1, False, [(14, "THIRD CHANNEL")]))
    schedule(f.f2, f2, ctrl2(cc.EOC, 1, False)); exp["cc3show"] = f2
    schedule(f.f2, f2 + 50, ctrl2(cc.EDM, 1, False)); exp["cc3hide"] = f2 + 50
    g = schedule(f.f2, f2 + 60, xds_packet(0x01, [0x40, 0x41, 0x42, 0x43]))
    g = schedule(f.f2, g + 4, popon_channel(1, True, [(14, "FOURTH CHANNEL")]))
    schedule(f.f2, g, ctrl2(cc.EOC, 1, True)); exp["cc4show"] = g
    schedule(f.f2, g + 50, ctrl2(cc.EDM, 1, True)); exp["cc4hide"] = g + 50
    # Text channel T1 on field 1 after the captions: TR, then two lines.
    t = nxt + 60
    t = schedule(f.f1, t, ctrl2(0x2A, 0, False))
    t = schedule(f.f1, t, pac2(1) + cc.text("TEXT SERVICE LINE ONE"))
    t = schedule(f.f1, t, ctrl2(cc.CR, 0, False) + pac2(1) + cc.text("LINE TWO OF TEXT"))
    exp["t1"] = t
    return f, wire, cues, exp


# ---- MPEG-2 user data variants ---------------------------------------------------------------------------------------------------------

def reverse8(b): return int(f"{b:08b}"[::-1], 2)


def dvd_user_data(frames, frame):
    """DVD: 'CC' 01 F8, a flags byte, then 6-byte groups: marker FF/FE + 2 bytes for each of two fields."""
    p1 = frames.f1.get(frame, NULL608); p2 = frames.f2.get(frame, NULL608)
    flags = 0x80 | (1 << 1) | 1                # frame count 1, top field first
    return b"CC\x01\xf8" + bytes([flags]) + bytes([0xFF, p1[0], p1[1], 0xFE, p2[0], p2[1]])


def scte20_user_data(frames, frame):
    """SCTE 20: 0x03, 0x01, five-bit count, then per entry priority(2) field(2) line(5) cc1(8, bit reversed) cc2(8) marker(1)."""
    entries = [(1, 21, frames.f1.get(frame, NULL608)), (2, 21, frames.f2.get(frame, NULL608))]
    bits = f"{len(entries):05b}"
    for field, line, (a, b) in entries:
        bits += "11" + f"{field:02b}" + f"{line:05b}" + f"{reverse8(a):08b}" + f"{reverse8(b):08b}" + "1"
    bits += "1" * (-len(bits) % 8)
    body = bytes(int(bits[i:i + 8], 2) for i in range(0, len(bits), 8))
    return bytes([0x03, 0x01]) + body


def inject_mpeg2_user(data, orders, frames, maker):
    positions = []
    j = 0
    while True:
        j = data.find(b"\x00\x00\x01\x00", j)
        if j < 0: break
        positions.append(j); j += 4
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
        user = b"\x00\x00\x01\xB2" + maker(frames, orders[n])
        aus.append(body[:first_slice] + user + body[first_slice:])
    return aus


# ---- Muxing with a caption service descriptor ---------------------------------------------------------------------------------------------

def caption_service_descriptor(entries):
    """ATSC A/65 caption_service_descriptor (tag 0x86): number of services, then language, digital_cc + service number, flags per service."""
    body = bytes([0xE0 | len(entries)])
    for lang, number in entries:
        body += lang.encode() + bytes([0x80 | 0x40 | number, 0x7F, 0xFF])
    return bytes([0x86, len(body)]) + body


def write_ts_with_descriptor(path, units, stream_type, descriptor=b""):
    counter = {0: 0, 0x100: 0, 0x101: 0}
    pat = cc.section(0x00, struct.pack(">H", 1) + bytes([0xC1, 0x00, 0x00]) + struct.pack(">HH", 1, 0xE000 | 0x100))
    es = bytes([stream_type]) + struct.pack(">H", 0xE000 | 0x101) + struct.pack(">H", 0xF000 | len(descriptor)) + descriptor
    pmt = cc.section(0x02, struct.pack(">H", 1) + bytes([0xC1, 0, 0]) + struct.pack(">H", 0xE000 | 0x101) + struct.pack(">H", 0xF000) + es)
    out = bytearray()
    for k, (pts, dts, es_bytes, key) in enumerate(units):
        if k % 15 == 0: out += cc.ts_packets(0, b"\x00" + pat, counter) + cc.ts_packets(0x100, b"\x00" + pmt, counter)
        out += cc.ts_packets(0x101, cc.pes_video(pts, dts, es_bytes), counter, pcr=max(0, dts - 9000) * 300, random_access=key)
    open(path, "wb").write(out)


def mux(aus, timing_rows, stream_type, container, name, work, descriptor=b"", hevc=False):
    orders, pts, dts, keys = timing_rows
    video = os.path.join(work, "v.ts")
    write_ts_with_descriptor(video, [(pts[i], dts[i], aus[i], keys[i]) for i in range(len(aus))], stream_type, descriptor)
    out = os.path.join(cc.OUT, name)
    staged = os.path.join(work, "a.ts")
    cc.run(cc.FFMPEG, "-y", "-i", video, "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-map", "0:v", "-map", "1:a", "-c:v", "copy",
           "-c:a", "aac", "-b:a", "48k", "-shortest", staged)
    if container == "ts":
        # remuxing with ffmpeg rewrites the PMT and drops the descriptor: keep ours by writing the transport stream with audio muxed in ourselves is more work; instead
        # copy the stream and put the descriptor back afterwards.
        os.replace(staged, out)
        if descriptor: patch_descriptor(out, descriptor)
    else:
        cc.run(cc.FFMPEG, "-y", "-i", staged, "-c", "copy", *(["-tag:v", "hvc1"] if hevc else []), out)


def patch_descriptor(path, descriptor):
    """ffmpeg's mpegts muxer writes no caption descriptor: rewrite the PMT sections of the file with the descriptor on the video stream."""
    data = bytearray(open(path, "rb").read())
    pmt_pid = None
    for i in range(0, len(data), 188):
        pkt = data[i:i + 188]
        pid = ((pkt[1] & 0x1F) << 8) | pkt[2]
        if pid == 0 and pkt[1] & 0x40:
            sec = 5 + pkt[4]
            pmt_pid = ((pkt[sec + 10] & 0x1F) << 8) | pkt[sec + 11]
            break
    for i in range(0, len(data), 188):
        pkt = data[i:i + 188]
        pid = ((pkt[1] & 0x1F) << 8) | pkt[2]
        if pid != pmt_pid or not pkt[1] & 0x40: continue
        pointer = pkt[4]
        s = 5 + pointer
        assert pkt[s] == 0x02
        length = ((pkt[s + 1] & 0x0F) << 8) | pkt[s + 2]
        body = bytes(pkt[s + 3:s + 3 + length - 4])
        program_info = ((body[7] & 0x0F) << 8) | body[8]
        pos = 9 + program_info
        new = bytearray(body[:pos])
        while pos + 5 <= len(body):
            stype = body[pos]; epid = ((body[pos + 1] & 0x1F) << 8) | body[pos + 2]; info = ((body[pos + 3] & 0x0F) << 8) | body[pos + 4]
            desc = bytes(body[pos + 5:pos + 5 + info])
            if stype in (0x1B, 0x02, 0x24): desc += descriptor
            new += bytes([stype]) + struct.pack(">H", 0xE000 | epid) + struct.pack(">H", 0xF000 | len(desc)) + desc
            pos += 5 + info
        sec = bytes([0x02]) + struct.pack(">H", 0xB000 | (len(new) + 4)) + bytes(new)
        sec += struct.pack(">I", cc.crc32_mpeg(sec))
        payload = bytes([0]) + sec
        assert len(payload) <= 184
        data[i + 4:i + 188] = payload + b"\xff" * (184 - len(payload))
    open(path, "wb").write(data)


# ---- AV1 -------------------------------------------------------------------------------------------------------------------------------------

def leb128(n):
    out = bytearray()
    while True:
        b = n & 0x7F; n >>= 7
        if n: out.append(b | 0x80)
        else: out.append(b); return bytes(out)


def av1_metadata_obu(trip_bytes):
    payload = cc.a53_payload(trip_bytes)                    # B5 00 31 GA94 03 flags em_data triplets marker: the same T.35 payload
    body = leb128(4) + payload + b"\x80"                    # metadata_type 4: ITU-T T.35, then the trailing bits every OBU but frames ends with
    return bytes([(5 << 3) | 0x02]) + leb128(len(body)) + body


def read_obus(data):
    pos, out = 0, []
    while pos < len(data):
        header = data[pos]; typ = (header >> 3) & 0xF; ext = (header >> 2) & 1; has_size = (header >> 1) & 1
        assert has_size, "OBU without size"
        p = pos + 1 + ext
        size = 0; shift = 0
        while True:
            b = data[p]; p += 1
            size |= (b & 0x7F) << shift; shift += 7
            if not b & 0x80: break
        out.append((typ, data[pos:p + size])); pos = p + size
    return out


def make_av1(frames, work):
    base = os.path.join(work, "av1.mkv"); obu = os.path.join(work, "av1.obu")
    cc.run(cc.FFMPEG, "-y", "-f", "lavfi", "-i", f"testsrc2=size=160x90:rate=30000/1001", "-frames:v", "150", "-c:v", "libsvtav1", "-g", "30", "-preset", "10", "-pix_fmt", "yuv420p", base)
    cc.run(cc.FFMPEG, "-y", "-i", base, "-c", "copy", "-f", "obu", obu)
    obus = read_obus(open(obu, "rb").read())
    units, cur = [], []
    for typ, raw in obus:
        if typ == 2 and cur: units.append(cur); cur = []
        cur.append((typ, raw))
    units.append(cur)
    out = bytearray()
    for n, unit in enumerate(units):
        md = av1_metadata_obu(frames.triplets(n))
        placed = False
        for typ, raw in unit:
            if typ in (3, 6) and not placed: out += md; placed = True
            out += raw
    ivf = os.path.join(work, "cc.obu"); open(ivf, "wb").write(out)
    final = os.path.join(cc.OUT, "cc-av1.mkv")
    cc.run(cc.FFMPEG, "-y", "-framerate", "30000/1001", "-f", "obu", "-i", ivf, "-c", "copy", final)
    return len(units)


def main():
    os.makedirs(cc.OUT, exist_ok=True)
    work = tempfile.mkdtemp(prefix="reel-cc708-")
    expected = {"fps": FPS}

    # cc-708.ts: services + the 608 pop-on script
    frames = Frames()
    wire, cues608 = cc.popon_script()
    for k, v in wire.items(): frames.f1[k] = v
    services = service_scripts()
    packer = Packer(services)
    packer.run(frames, FRAMES)
    sent = packer.sent
    def t(frame): return frame / FPS
    expected["services"] = {
        "1": {"language": "eng", "popOn": [{"showFrame": sent[(1, "show1")], "hideFrame": sent[(1, "hide1")], "text": "HELLO 708 POP ON\nSECOND LINE"},
                                          {"showFrame": sent[(1, "show2")], "hideFrame": sent[(1, "hide2")], "text": "AFTER A GAP"}],
              "rollUp": {"frames": [sent[(1, "roll1")], sent[(1, "roll2")], sent[(1, "roll3")]], "doneFrame": sent[(1, "rolldone")],
                         "texts": ["ROLL ONE", "ROLL ONE\nROLL TWO", "ROLL ONE\nROLL TWO\nROLL THREE"]},
              "styled": {"frame": sent[(1, "styled")], "doneFrame": sent[(1, "styleddone")], "text": "RED ITALIC AND PLAIN"},
              "special": {"frame": sent[(1, "special")], "doneFrame": sent[(1, "specialdone")], "text": "CAFé “QUOTE” ♪"}},
        "2": {"language": "spa", "frame": sent[(2, "hola")], "doneFrame": sent[(2, "holadone")], "text": "HOLA SERVICIO DOS"},
        "3": {"language": "fra", "frame": sent[(3, "delay")], "delaySeconds": 1.0, "first": "AVANT LE DELAI", "second": "APRES LE DELAI"},
    }
    expected["popOn608"] = [{"showFrame": a, "hideFrame": b, "text": tx} for a, b, tx in cues608]
    descriptor = caption_service_descriptor([("eng", 1), ("spa", 2), ("fra", 3)])
    base = cc.build_video("h264", 2, work, frames=FRAMES)
    tm = cc.timing(base)
    data = cc.elementary(base, "h264", work)
    cc.triplets = lambda w, f: w.triplets(f)
    mux(cc.inject_h264(data, tm[0], frames), tm, 0x1B, "ts", "cc-708.ts", work, descriptor)
    mux(cc.inject_h264(data, tm[0], frames), tm, 0x1B, "mp4", "cc-708.mp4", work)

    # cc-708-only.ts: service 1 only, nulls on 608
    only = Frames()
    s1 = service_scripts()[0]
    p2 = Packer([s1]); p2.run(only, FRAMES)
    mux(cc.inject_h264(data, tm[0], only), tm, 0x1B, "ts", "cc-708-only.ts", work, caption_service_descriptor([("eng", 1)]))

    # cc-608-more.ts
    f, wire2, cues2, exp = more608()
    expected["more608"] = {k: v for k, v in exp.items()}
    expected["more608"]["popOn1"] = [{"showFrame": a, "hideFrame": b, "text": tx} for a, b, tx in cues2]
    mux(cc.inject_h264(data, tm[0], f), tm, 0x1B, "ts", "cc-608-more.ts", work)

    # cc-xds-only.ts: CC1 script on field 1, only XDS packets (program name, rating) on field 2: the menu must not list CC3
    xonly = Frames()
    for k, v in wire.items(): xonly.f1[k] = v
    pos = 3
    for n in range(6):
        pos = schedule(xonly.f2, pos, xds_packet(0x03, [ord(c) for c in "SOME PROGRAM"])) + 20
    mux(cc.inject_h264(data, tm[0], xonly), tm, 0x1B, "ts", "cc-xds-only.ts", work)

    # MPEG-2 variants carry the plain 608 script
    plain = Frames()
    for k, v in wire.items(): plain.f1[k] = v
    mp2 = cc.build_video("mpeg2", 2, work, frames=FRAMES)
    t2 = cc.timing(mp2)
    es = cc.elementary(mp2, "mpeg2", work)
    mux(inject_mpeg2_user(es, t2[0], plain, dvd_user_data), t2, 0x02, "ts", "cc-dvd.ts", work)
    # SCTE 20 names fields by their order in time: the stream is interlaced, top field first, so "first field" is field 1
    tff = os.path.join(work, "base-tff.mp4")
    cc.run(cc.FFMPEG, "-y", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=%d/%d" % (cc.FPS_NUM, cc.FPS_DEN), "-frames:v", str(FRAMES), "-pix_fmt", "yuv420p",
           "-vf", "setfield=tff", "-flags", "+ildct+ilme", "-c:v", "mpeg2video", "-bf", "2", "-g", "15", "-b:v", "400k", "-an", tff)
    t3 = cc.timing(tff)
    es3 = cc.elementary(tff, "mpeg2", work)
    mux(inject_mpeg2_user(es3, t3[0], plain, scte20_user_data), t3, 0x02, "ts", "cc-scte20.ts", work)

    # AV1 (needs libsvtav1): the 608 script plus service 1 in T.35 metadata OBUs
    try:
        make_av1(frames, work)
    except SystemExit as e:
        print("AV1 fixture skipped:", e)
    json.dump(expected, open(os.path.join(cc.OUT, "cc-708-expected.json"), "w"), indent=1)
    print("wrote 708 fixtures")


if __name__ == "__main__":
    main()
