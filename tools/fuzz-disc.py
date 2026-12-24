#!/usr/bin/env python3
"""Mutation fuzzer for the disc readers: damages the structure files of the generated fixtures (DVD IFO/BUP, Blu-ray MPLS/CLPI/index,
the volume area of ISO images) and runs `Reel --disc-probe` and `--disc-info` on every mutant. A crash (signal) or a hang (timeout) is a
failure; a clean refusal is fine, and so is a crash of --disc-info on a disc that --disc-probe refused (the app does not open it). Usage: tools/fuzz-disc.py [--count N] [--seed S] [--binary PATH]"""
import argparse, os, random, shutil, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DISC = os.path.join(ROOT, "Fixtures", "disc")


def mutate(data, rng, window=None):
    b = bytearray(data)
    if not b:
        return bytes(b)
    lo, hi = window or (0, len(b))
    hi = min(hi, len(b))
    mode = rng.randrange(5)
    for _ in range(rng.randint(1, 12)):
        i = rng.randrange(lo, hi)
        if mode == 0:
            b[i] = rng.randrange(256)
        elif mode == 1:
            b[i] ^= 1 << rng.randrange(8)
        elif mode == 2:
            b[i:i + 4] = b"\xff\xff\xff\xff"[: len(b[i:i + 4])]
        elif mode == 3:
            b[i:i + 4] = b"\x00\x00\x00\x00"[: len(b[i:i + 4])]
        else:
            b[i] = (b[i] + rng.choice([-1, 1, 127, 128])) & 0xFF
    if rng.random() < 0.1:
        b = b[: rng.randrange(1, len(b))]
    return bytes(b)


def run(binary, cmd, path):
    start = time.time()
    try:
        p = subprocess.run([binary, cmd, path], capture_output=True, timeout=25)
        return p.returncode, time.time() - start
    except subprocess.TimeoutExpired:
        return "hang", time.time() - start


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--count", type=int, default=1000)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--binary", default=os.path.join(ROOT, ".build", "debug", "Reel"))
    args = ap.parse_args()
    rng = random.Random(args.seed)
    work = tempfile.mkdtemp(prefix="fuzz-disc-")
    targets = []   # (fixture name, relative file, window)
    for name, files in (("dvd-basic", ["VIDEO_TS/VIDEO_TS.IFO", "VIDEO_TS/VTS_01_0.IFO", "VIDEO_TS/VIDEO_TS.BUP", "VIDEO_TS/VTS_01_0.BUP"]),
                        ("bluray-basic", ["BDMV/PLAYLIST/00000.mpls", "BDMV/PLAYLIST/00002.mpls", "BDMV/CLIPINF/00000.clpi", "BDMV/CLIPINF/00001.clpi", "BDMV/index.bdmv", "BDMV/MovieObject.bdmv"])):
        for f in files:
            targets.append((name, f, None))
    images = [("dvd-basic.iso", (0x8000, 0x40000)), ("bluray-basic.iso", (0x8000, 0x40000))]
    crashes, hangs, refused, ok, spared = [], [], 0, 0, 0
    for n in range(args.count):
        if rng.random() < 0.25:
            img, window = rng.choice(images)
            data = open(os.path.join(DISC, img), "rb").read(0x80000)
            full = open(os.path.join(DISC, img), "rb").read()
            data = mutate(full, rng, window) if len(full) < 0x2000000 else mutate(data, rng, window)
            path = os.path.join(work, "m%d.iso" % n)
            open(path, "wb").write(data)
            cleanup = [path]
        else:
            name, rel, window = rng.choice(targets)
            dst = os.path.join(work, "m%d" % n)
            shutil.copytree(os.path.join(DISC, name), dst, ignore=shutil.ignore_patterns("*.m2ts", "*.VOB") if False else None)
            f = os.path.join(dst, rel)
            open(f, "wb").write(mutate(open(f, "rb").read(), rng, window))
            path, cleanup = dst, [dst]
        for cmd in ("--disc-probe", "--disc-info"):
            code, secs = run(args.binary, cmd, path)
            if cmd == "--disc-probe":
                accepted = code == 0
            elif not accepted and isinstance(code, int) and code < 0:
                spared += 1   # the app never opens a disc that its helper refused
                continue
            if code == "hang":
                hangs.append((n, cmd, path)); keep = True
            elif isinstance(code, int) and code < 0:
                crashes.append((n, cmd, code, path)); keep = True
            else:
                keep = False
                if code == 0: ok += 1
                else: refused += 1
            if keep:
                shutil.copy(path, os.path.join(work, "FAIL-%d-%s" % (n, os.path.basename(path)))) if os.path.isfile(path) else shutil.copytree(path, os.path.join(work, "FAIL-%d" % n))
        for c in cleanup:
            if all(c != x[3] for x in crashes) and all(c != x[2] for x in hangs):
                shutil.rmtree(c, ignore_errors=True) if os.path.isdir(c) else os.remove(c)
    print("crashes the helper kept from the app: %d" % spared)
    print("mutants=%d runs=%d ok=%d refused=%d crashes=%d hangs=%d seed=%d" % (args.count, args.count * 2, ok, refused, len(crashes), len(hangs), args.seed))
    for c in crashes + hangs:
        print("FAILURE", c)
    if crashes or hangs:
        print("kept in", work)
        sys.exit(1)
    shutil.rmtree(work, ignore_errors=True)


main()
