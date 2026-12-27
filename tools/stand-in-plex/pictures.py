"""Pictures drawn on the spot: a small PNG writer, each title its own colors. Fast enough for 200 a second."""
import colorsys
import random
import struct
import threading
import zlib
from collections import OrderedDict

from world import mix

GLYPHS = dict(zip("0123456789", [g.split() for g in (
    "111 101 101 101 111", "010 110 010 010 111", "111 001 111 100 111", "111 001 111 001 111", "101 101 111 001 001",
    "111 100 111 001 111", "111 100 111 101 111", "111 001 001 001 001", "111 101 111 101 111", "111 101 111 001 111")]))
NOISE = random.Random(5).getrandbits(8 << 20).to_bytes(1 << 20, "little")


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def png(width, height, data, depth=8, color=2, extra=b""):
    head = struct.pack(">IIBBBBB", width, height, depth, color, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", head) + extra + chunk(b"IDAT", data) + chunk(b"IEND", b"")


def rgb(number, part, light, strength):
    hue = (mix(number, part) % 3600) / 3600
    return bytes(int(c * 255) for c in colorsys.hls_to_rgb(hue, light, strength))


def draw(number, width, height, wide):
    """A color field with the number. The wide one has bands. The last tenth is grain, so that it weighs like a photograph."""
    ground, band, ink = rgb(number, 1, 0.35, 0.55), rgb(number, 2, 0.22, 0.6), b"\xf4\xf4\xf0"
    if wide:
        step = max(1, width // 12)
        plain = b"".join(rgb(number, 10 + x // step, 0.3, 0.5) * min(step, width - x) for x in range(0, width, step))
    else:
        plain = ground * width
    rows = [plain] * height
    for y in range(height * 2 // 3, height * 4 // 5):
        rows[y] = band * width
    text = str(number)
    scale = max(1, width // (len(text) * 4 + 4))
    left = max(0, (width - (len(text) * 4 - 1) * scale) // 2)
    top = height // 4
    for line in range(5):
        dots = "0".join(GLYPHS[c][line] for c in text)
        row = bytearray(plain)
        for x, dot in enumerate(dots):
            start = left + x * scale
            end = min(width, start + scale)
            if dot == "1" and start < width:
                row[start * 3:end * 3] = ink * (end - start)
        for y in range(top + line * scale, min(height, top + (line + 1) * scale)):
            rows[y] = bytes(row)
    size = width * 3
    for y in range(height - height // 10, height):
        at = (number * 977 + y * size) % (len(NOISE) - size)
        rows[y] = NOISE[at:at + size]
    return b"\x00" + b"\x00".join(rows)


class Pictures:
    def __init__(self):
        self.lock = threading.Lock()
        self.cache = OrderedDict()
        self.giant = None

    def picture(self, number, width, height, wide):
        width, height = max(1, min(width, 4000)), max(1, min(height, 4000))
        key = (number, width, height, wide)
        with self.lock:
            found = self.cache.get(key)
        if found is None:
            found = png(width, height, zlib.compress(draw(number, width, height, wide), 1))
            with self.lock:
                self.cache[key] = found
                while len(self.cache) > 300:
                    self.cache.popitem(last=False)
        return found

    def huge(self, number, width, height):
        """A good picture of a bit over 10 MB (a private chunk that decoders skip)."""
        whole = self.picture(number, width, height, False)
        return whole[:-12] + chunk(b"stAn", NOISE * 10) + whole[-12:]

    def enormous(self):
        """A valid 20,000 x 20,000 picture, one bit a pixel: small to send, large to unpack."""
        with self.lock:
            if self.giant is None:
                packer, row = zlib.compressobj(1), b"\x00" * 2501
                data = b"".join([packer.compress(row) for _ in range(20000)] + [packer.flush()])
                self.giant = png(20000, 20000, data, depth=1, color=0)
        return self.giant
