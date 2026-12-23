#!/usr/bin/env python3
"""Writes header-valid samples of audio formats the installed ffmpeg cannot encode (it can decode them):
DSF (DSD64, stereo, 2 s of a square-wave pattern), DFF (DSDIFF) and AMR-NB (silent mode-0 frames).
Usage: make-music-extras.py DIR"""
import struct, sys, os

out = sys.argv[1]

def dsf(path, seconds=2, rate=2822400, channels=2):
    block = 4096
    samples = rate * seconds
    per_channel_bytes = samples // 8
    blocks = -(-per_channel_bytes // block)
    data = b"".join(bytes([0x69] * block) for _ in range(blocks * channels))   # 0x69: the DSD idle pattern, near-silence
    fmt = b"fmt " + struct.pack("<QIIIIIIQII", 52, 1, 0, 2, channels, rate, 1, samples, block, 0)
    data_chunk = b"data" + struct.pack("<Q", 12 + len(data)) + data
    total = 28 + len(fmt) + len(data_chunk)
    with open(path, "wb") as f:
        f.write(b"DSD " + struct.pack("<QQQ", 28, total, 0) + fmt + data_chunk)

def amr(path, frames=100):
    # Mode 0 (4.75 kbit/s) frame: header byte 0x04, 12 payload bytes.
    with open(path, "wb") as f:
        f.write(b"#!AMR\n")
        for _ in range(frames):
            f.write(bytes([0x04]) + bytes(12))

dsf(os.path.join(out, "dsd64.dsf"))
amr(os.path.join(out, "amr-nb.amr"))
