#!/usr/bin/env python3
"""Builds Fixtures/cc-teletext-pages.ts (lane Q): H.264 video plus a DVB Teletext subtitle stream (PID 0x102, descriptor: English subtitle page 888) whose
pages carry real subtitle text, written from the ETS 300 706 / EN 301 775 rules and NOT with the decoder's tables: Hamming 8/4 comes from the parity equations,
text rows from odd parity, and every byte after the framing code is bit-reversed as a data unit sends it. Also writes Fixtures/cc-teletext-pages-expected.json.

Pages, on the stream timeline in seconds: 1.0 two lines (white in a box, yellow in a box), 3.0 erased, 4.0 German national option text, 6.0 another page
(889, must never show), 7.0 English with the pound sign and fractions, 9.0 erased.
"""
import importlib.util, json, os, struct, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("cc", os.path.join(HERE, "make-caption-fixtures.py"))
cc = importlib.util.module_from_spec(spec); spec.loader.exec_module(cc)


def hamming84(d):
    d1, d2, d3, d4 = d & 1, (d >> 1) & 1, (d >> 2) & 1, (d >> 3) & 1
    p1 = 1 ^ d1 ^ d3 ^ d4
    p2 = 1 ^ d1 ^ d2 ^ d4
    p3 = 1 ^ d1 ^ d2 ^ d3
    p4 = 1 ^ p1 ^ d1 ^ p2 ^ d2 ^ p3 ^ d3 ^ d4        # odd parity of the whole byte
    bits = [p1, d1, p2, d2, p3, d3, p4, d4]           # transmitted first to last = least significant bit first
    return sum(b << i for i, b in enumerate(bits))


def odd(c):
    return c | (0x80 if bin(c).count("1") % 2 == 0 else 0)


def rev(b): return int(f"{b:08b}"[::-1], 2)


def unit(magazine, row, payload40):
    a1 = (magazine & 7) | ((row & 1) << 3)
    a2 = row >> 1
    body = bytes([0xE4]) + bytes(rev(b) for b in [hamming84(a1), hamming84(a2)] + list(payload40))
    return bytes([0x03, 0x2C, 0xE7]) + body          # data unit id, length 44, field/line byte, framing code ... 


def header(magazine, page, erase=True, subtitle=True, option=0, inhibit=False):
    units, tens = page & 15, page >> 4
    s2 = 8 if erase else 0
    s4 = 8 if subtitle else 0
    c = [units, tens, 0, s2, 0, s4, 8 if inhibit else 0, (option & 7) << 1]
    return [hamming84(x) for x in c] + [odd(0x20)] * 32


def text_row(cells):
    row = list(cells) + [0x20] * (40 - len(cells))
    return [odd(c) for c in row]


def boxed(text, color=0x07):
    return [color, 0x0B, 0x0B] + [ord(c) if isinstance(c, str) else c for c in text] + [0x0A, 0x0A]


def page_units(magazine, page, rows, **kw):
    out = unit(magazine, 0, header(magazine, page, **kw))
    for row, cells in rows: out += unit(magazine, row, text_row(cells))
    return out


def pes(pts, payload):
    body = bytes([0x84, 0x80, 0x24]) + bytes([0x21 | ((pts >> 29) & 0x0E), (pts >> 22) & 0xFF, ((pts >> 14) & 0xFE) | 1, (pts >> 7) & 0xFF, ((pts << 1) & 0xFE) | 1]) + b"\xff" * 31 + bytes([0x10]) + payload
    return b"\x00\x00\x01\xBD" + struct.pack(">H", len(body)) + body


def write_stream(out, events, frames):
    work = tempfile.mkdtemp(prefix="reel-ttx-")
    base = cc.build_video("h264", 2, work, frames=frames)
    tm = cc.timing(base)
    data = cc.elementary(base, "h264", work)
    aus = cc.inject_h264(data, tm[0], {})
    orders, pts_list, dts, keys = tm
    first = pts_list[0] if min(pts_list) == pts_list[0] else min(pts_list)
    first = min(pts_list)
    def at(seconds): return first + int(seconds * 90000)
    extra = [(at(t), pes(at(t), payload)) for t, payload in events]
    counter = {0: 0, 0x100: 0, 0x101: 0, 0x102: 0}
    pat = cc.section(0x00, struct.pack(">H", 1) + bytes([0xC1, 0x00, 0x00]) + struct.pack(">HH", 1, 0xE000 | 0x100))
    descriptor = bytes([0x56, 5]) + b"eng" + bytes([0x10, 0x88])        # teletext descriptor: type 2 (subtitle) magazine 8 (0) page 88
    es = bytes([0x1B]) + struct.pack(">H", 0xE000 | 0x101) + struct.pack(">H", 0xF000)
    es += bytes([0x06]) + struct.pack(">H", 0xE000 | 0x102) + struct.pack(">H", 0xF000 | len(descriptor)) + descriptor
    pmt = cc.section(0x02, struct.pack(">H", 1) + bytes([0xC1, 0, 0]) + struct.pack(">H", 0xE000 | 0x101) + struct.pack(">H", 0xF000) + es)
    buf = bytearray()
    def psi(pid, sec): return cc.ts_packets(pid, b"\x00" + sec, counter)
    for k in range(len(aus)):
        if k % 15 == 0: buf += psi(0, pat) + psi(0x100, pmt)
        buf += cc.ts_packets(0x101, cc.pes_video(pts_list[k], dts[k], aus[k]), counter, pcr=max(0, dts[k] - 9000) * 300, random_access=keys[k])
        while extra and extra[0][0] <= dts[k] + 3003:
            buf += cc.ts_packets(0x102, extra.pop(0)[1], counter)
    open(out, "wb").write(buf)
    print("wrote", out)


def fill(): return page_units(8, 0xFF, [], erase=False, subtitle=False)


def main():
    out = os.path.join(HERE, "..", "Fixtures", "cc-teletext-pages.ts")
    german = [ord("G"), ord("r"), ord("o"), 0x7E, ord("e"), 0x20, 0x5B, 0x5C, 0x5D, 0x20, 0x7B, 0x7C, 0x7D]
    events = [
        (1.0, page_units(8, 0x88, [(20, boxed("Hello from Teletext")), (21, boxed("second line", 0x03))])),
        (1.5, fill()),
        (3.0, page_units(8, 0x88, [])),
        (3.2, fill()),
        (4.0, page_units(8, 0x88, [(21, boxed(german))], option=1)),
        (4.5, fill()),
        (6.0, page_units(8, 0x89, [(21, boxed("OTHER PAGE"))])),
        (6.5, fill()),
        (7.0, page_units(8, 0x88, [(21, boxed([0x23, ord("5"), ord(" "), ord("a"), ord("n"), ord("d"), 0x20, 0x7B, 0x20, 0x5B, 0x5D]))])),
        (7.5, fill()),
        (9.0, page_units(8, 0x88, [])),
        (9.2, fill()),
    ]
    write_stream(out, events, 330)
    expected = {"page": "888", "cues": [
        {"start": 1.0, "end": 3.0, "text": "Hello from Teletext\nsecond line"},
        {"start": 4.0, "end": 6.0 + 1.0, "text": "Groe ÄÖÜ äöü".replace("Groe", "Große")},
        {"start": 7.0, "end": 9.0, "text": "£5 and ¼ ←→"}]}
    json.dump(expected, open(os.path.join(HERE, "..", "Fixtures", "cc-teletext-pages-expected.json"), "w"), indent=1, ensure_ascii=False)


def long_page():
    """cc-teletext-long.ts (lane K1): one page that stays up for 38 seconds, for seeks away from and into a page that is still open."""
    events = [(2.0, page_units(8, 0x88, [(21, boxed("LONG FIRST PAGE"))]))]
    events += [(t + 0.5, fill()) for t in range(2, 40)]
    events += [(40.0, page_units(8, 0x88, [])), (40.2, fill())]
    events += [(float(t), fill()) for t in range(41, 55)]
    write_stream(os.path.join(HERE, "..", "Fixtures", "cc-teletext-long.ts"), events, 1650)


if __name__ == "__main__":
    long_page() if sys.argv[1:] == ["long"] else main()
