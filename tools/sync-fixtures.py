#!/usr/bin/env python3
"""Fixtures and the check for Subtitles ▸ Sync Subtitles to Sound… (Reel --sync-subtitles).

  tools/sync-fixtures.py make DIR [--minutes 6]      builds DIR/sync.mkv (spoken sentences made with `say`, a test picture) and the thirteen
                                                     subtitle files, plus DIR/truth.json (where every cue really belongs)
  tools/sync-fixtures.py run DIR [--bin PATH]        runs --sync-subtitles on each case, corrects the file and prints the table:
                                                     offset and rate found, the worst and median error after correction, time, method

Nothing is downloaded: the audio is made with the system voice, the picture with ffmpeg's test source.
"""
import json, os, random, re, subprocess, sys, time, wave

FPS_RATIO = 25.0 / 23.976
ADJ = "old quiet bright heavy narrow golden hidden gentle broken distant frozen crowded patient restless ancient curious careful hollow steady thin".split()
NOUN = "harbor lantern engine mirror garden window thunder bridge candle orchard ladder pocket river meadow anchor ribbon castle shadow compass blanket forest island jacket kitchen letter market needle ocean palace rocket tunnel valley wagon basket cabin desert falcon glacier hammer jungle kettle magnet pepper sailor violin".split()
VERB = "crossed followed carried watched remembered painted measured answered lifted borrowed discovered repaired described".split()
PREP = "beside beyond behind under across toward near inside around".split()
DE_ADJ = "alte stille helle schwere enge goldene verborgene sanfte zerbrochene ferne gefrorene volle geduldige unruhige uralte neugierige".split()
DE_NOUN = "Hafen Laterne Maschine Spiegel Garten Fenster Donner Brücke Kerze Wiese Leiter Tasche Fluss Anker Schleife Burg Schatten Kompass Decke Wald Insel Jacke Küche Brief Markt Nadel Ozean Palast Rakete Tunnel Tal Wagen Korb Hütte Wüste Falke Gletscher Hammer Dschungel Kessel Magnet Pfeffer Seemann Geige".split()
DE_VERB = "überquerte folgte trug beobachtete erinnerte malte maß antwortete hob lieh entdeckte reparierte beschrieb".split()
DE_PREP = "neben jenseits hinter unter über gegen nahe innerhalb um".split()


def sentence(rng, lang="en"):
    A, N, V, P = (ADJ, NOUN, VERB, PREP) if lang == "en" else (DE_ADJ, DE_NOUN, DE_VERB, DE_PREP)
    if lang == "en":
        return f"The {rng.choice(A)} {rng.choice(N)} {rng.choice(V)} the {rng.choice(A)} {rng.choice(N)} {rng.choice(P)} the {rng.choice(N)}."
    return f"Der {rng.choice(A)} {rng.choice(N)} {rng.choice(V)} den {rng.choice(A)} {rng.choice(N)} {rng.choice(P)} dem {rng.choice(N)}."


def srt_time(t):
    t = max(0.0, t)
    ms = int(round(t * 1000))
    return f"{ms // 3600000:02d}:{ms // 60000 % 60:02d}:{ms // 1000 % 60:02d},{ms % 1000:03d}"


def write_srt(path, cues):
    with open(path, "w") as f:
        for i, (s, e, text) in enumerate(cues, 1):
            f.write(f"{i}\n{srt_time(s)} --> {srt_time(e)}\n{text}\n\n")


def parse_srt(path):
    out = []
    text = open(path).read().replace("\r", "")
    for block in re.split(r"\n\n+", text.strip()):
        lines = block.split("\n")
        m = re.match(r"(\d+):(\d+):(\d+)[,.](\d+) --> (\d+):(\d+):(\d+)[,.](\d+)", lines[1] if len(lines) > 1 else "")
        if m:
            g = [int(x) for x in m.groups()]
            out.append((g[0] * 3600 + g[1] * 60 + g[2] + g[3] / 1000, g[4] * 3600 + g[5] * 60 + g[6] + g[7] / 1000))
    return out


def make(out, minutes):
    os.makedirs(out, exist_ok=True)
    rng = random.Random(2610)
    rate = 22050
    pcm = bytearray()
    cues = []          # (start, end, english, german)
    t = 2.0
    pcm += b"\0\0" * int(rate * t)
    rng_de = random.Random(77)
    while t < minutes * 60 - 8:
        text = sentence(rng)
        wav = os.path.join(out, "_s.wav")
        subprocess.run(["say", "-v", "Samantha", "-r", "170", "--file-format=WAVE", "--data-format=LEI16@22050", "-o", wav, text], check=True)
        with wave.open(wav) as w:
            frames = w.readframes(w.getnframes())
            length = w.getnframes() / w.getframerate()
        pcm += frames
        cues.append((t, t + length, text, sentence(rng_de, "de")))
        t += length
        gap = rng.uniform(1.3, 3.2)
        pcm += b"\0\0" * int(rate * gap)
        t += gap
    pcm += b"\0\0" * int(rate * 4)
    os.remove(os.path.join(out, "_s.wav"))
    audio = os.path.join(out, "sync.wav")
    with wave.open(audio, "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(rate); w.writeframes(bytes(pcm))
    total = len(pcm) / 2 / rate
    video = os.path.join(out, "sync.mkv")
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", f"testsrc2=size=640x360:rate=24:duration={total:.2f}", "-i", audio,
                    "-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "96k", "-shortest",
                    "-metadata:s:a:0", "language=eng", video], check=True)
    base = [(s, e, en) for s, e, en, _ in cues]
    german = [(s, e, de) for s, e, _, de in cues]
    rng2 = random.Random(5)
    other = []
    u = 4.0
    while u < total - 10:
        d = rng2.uniform(1.6, 4.5)
        other.append((u, u + d, sentence(random.Random(rng2.random()))))
        u += d + rng2.uniform(0.4, 6)
    cases = {}

    def add(name, cue_list, truth_starts):
        write_srt(os.path.join(out, name + ".srt"), cue_list)
        cases[name] = {"subtitle": name + ".srt", "truth": truth_starts}

    add("1-exact", base, [c[0] for c in base])
    add("2-shift+2.4", [(s + 2.4, e + 2.4, x) for s, e, x in base], [c[0] for c in base])
    shifted = [(s - 7, e - 7, x, s) for s, e, x in base if s - 7 >= 0]
    add("3-shift-7", [c[:3] for c in shifted], [c[3] for c in shifted])
    add("4-stretch-25-23.976", [(s * FPS_RATIO, e * FPS_RATIO, x) for s, e, x in base], [c[0] for c in base])
    add("5-shift+stretch", [(s * FPS_RATIO + 3.1, e * FPS_RATIO + 3.1, x) for s, e, x in base], [c[0] for c in base])
    add("6-different-text", other, [])
    half = [(s + 2.4, e + 2.4, x, s) for i, (s, e, x) in enumerate(base) if i % 2 == 0]
    add("7-half-removed", [c[:3] for c in half], [c[3] for c in half])
    add("8-translated+2.4", [(s + 2.4, e + 2.4, x) for s, e, x in german], [c[0] for c in german])
    # Subtitles from another release are often off by more than a minute (a studio logo, a recap): these must apply, with the shift carried by
    # the correction (the subtitle delay keeps its own range).
    for off in (61, -75, 200, -200, 600):
        moved = [(s + off, e + off, x, s) for s, e, x in base if s + off >= 0]
        add(f"{9 + (61, -75, 200, -200, 600).index(off)}-shift{off:+d}", [c[:3] for c in moved], [c[3] for c in moved])
    # Past the ten minutes the search covers: refused with the plain message. (Needs a file longer than the shift.)
    if total > 760:
        moved = [(s + 700, e + 700, x, s) for s, e, x in base if s + 700 < total]
        add("14-shift+700", [c[:3] for c in moved], [c[3] for c in moved])
    # Another cut of the film: scenes removed here and there, so no single offset fits the whole file.
    rng3 = random.Random(9)
    drift, cut = 0.0, []
    for i, (s, e, x) in enumerate(base):
        if i % 4 == 0:
            drift += rng3.choice((-1, 1)) * rng3.uniform(8, 40)
        cut.append((max(0.0, s + drift), max(0.1, e + drift), x))
    add("15-other-cut", cut, [])
    json.dump({"duration": total, "cases": cases}, open(os.path.join(out, "truth.json"), "w"), indent=1)
    print(f"made {video} ({total:.0f} s, {len(base)} sentences) and {len(cases)} subtitle files in {out}")


def run(out, binary, sandbox):
    truth = json.load(open(os.path.join(out, "truth.json")))
    video = os.path.join(out, "sync.mkv")
    rows = []
    for name, case in truth["cases"].items():
        fixed = os.path.join(out, "fixed-" + name + ".srt")
        if os.path.exists(fixed): os.remove(fixed)
        cmd = [binary, "--sync-subtitles", video, "--subtitle", os.path.join(out, case["subtitle"]), "--out", fixed]
        if sandbox:
            cmd = ["sandbox-exec", "-p", "(version 1)(allow default)(deny network*)"] + cmd
        t0 = time.time()
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        secs = time.time() - t0
        text = p.stdout
        open(os.path.join(out, "log-" + name + ".txt"), "w").write(text + p.stderr)
        g = lambda pat: (re.search(pat, text) or [None, None])[1]
        verdict = (g(r"verdict: ([A-Z ]+)") or "?").strip()
        method = g(r"method: (.*)")
        off, rate = g(r"offset: ([+-][\d.]+)"), g(r"rate: ([\d.]+)")
        worst = median = None
        if os.path.exists(fixed) and case["truth"]:
            got = [s for s, _ in parse_srt(fixed)]
            n = min(len(got), len(case["truth"]))
            errs = sorted(abs(got[i] - case["truth"][i]) for i in range(n))
            worst, median = errs[-1], errs[len(errs) // 2]
        rows.append((name, verdict, method, off, rate, worst, median, secs))
    print(f"{'case':22} {'verdict':16} {'method':38} {'offset':>8} {'rate':>9} {'worst err':>10} {'median':>8} {'time':>7}")
    for name, verdict, method, off, rate, worst, median, secs in rows:
        f = lambda v: "-" if v is None else f"{v:.3f}"
        print(f"{name:22} {verdict:16} {(method or '-'):38} {off or '-':>8} {rate or '-':>9} {f(worst):>10} {f(median):>8} {secs:6.1f}s")


if __name__ == "__main__":
    args = sys.argv[1:]
    if len(args) >= 2 and args[0] == "make":
        make(args[1], float(args[args.index("--minutes") + 1]) if "--minutes" in args else 6)
    elif len(args) >= 2 and args[0] == "run":
        binary = args[args.index("--bin") + 1] if "--bin" in args else ".build/debug/Reel"
        run(args[1], binary, "--sandbox" in args)
    else:
        print(__doc__)
        sys.exit(2)
