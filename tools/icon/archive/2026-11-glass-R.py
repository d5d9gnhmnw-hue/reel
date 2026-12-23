#!/usr/bin/env python3
"""Generates Reel's app icon, the Icon Composer document Resources/AppIcon.icon.

An "R" built from four crossing bars of colored glass on a night-blue tile. The bowl of the R is
a play shape, so the mark says Reel and video without using a play button. It follows the macOS 27
Liquid Glass language: a few large translucent pieces that overlap and blend where they cross (the
way the App Store icon builds its A), in jewel tones on a dark tile.

    tools/icon/make-icon.py            # rewrite Resources/AppIcon.icon and print the geometry
    tools/icon/make-icon.py OUT.icon   # write elsewhere (to try variations)

Then: tools/icon/review.sh check|one|zoom|board … and tools/make-icns.sh for the fallbacks.
Earlier designs are in tools/icon/archive/.

Icon Composer facts this relies on (verified with ictool 27): groups listed first are in front, and
there may be at most four; "*-specializations" arrays hold the base value without an "appearance"
key plus "tinted" overrides, and "tinted" also drives the Clear appearances; linear gradients run
top to bottom; SVG strokes with round caps render as drawn.
"""
import json
import math
import os
import sys

CENTER = 512.0

# Geometry, in points on the 1024 canvas. Every bar is a round-capped line of the same width,
# and bars that meet share an end point, so the joints stay clean under translucency.
BAR_WIDTH = 104
STEM_X = CENTER - 196
TOP = CENTER - 262
BOTTOM = CENTER + 262
BOWL_HEIGHT = 330                       # where the bowl returns to the stem, measured from TOP
TIP = (CENTER + 206, TOP + BOWL_HEIGHT / 2)
JOINT = (STEM_X, TOP + BOWL_HEIGHT)     # bowl, leg and stem meet here
LEG_END = (CENTER + 172, BOTTOM)

# Colors (extended sRGB), each bar a top-to-bottom gradient.
TILE = ((0.17, 0.18, 0.27), (0.05, 0.05, 0.10))        # night blue; the same in Light and Dark
VIOLET = ((0.78, 0.50, 1.00), (0.58, 0.30, 0.95))
CYAN = ((0.30, 0.95, 0.95), (0.08, 0.72, 0.96))
INDIGO = ((0.46, 0.50, 1.00), (0.34, 0.30, 0.96))
BLUE = ((0.40, 0.58, 1.00), (0.36, 0.36, 0.98))

# Front to back: name, from, to, gradient, opacity, gray level in the Tinted and Clear appearances.
BARS = [
    ("bowl-upper", (STEM_X, TOP), TIP, VIOLET, 0.96, 1.30),
    ("bowl-lower", TIP, JOINT, CYAN, 0.96, 1.05),
    ("leg", JOINT, LEG_END, INDIGO, 0.94, 0.90),
    ("stem", (STEM_X, TOP), (STEM_X, BOTTOM), BLUE, 0.92, 0.70),
]


def color(rgb, alpha=1.0):
    r, g, b = rgb
    return f"extended-srgb:{r:.4f},{g:.4f},{b:.4f},{alpha:.4f}"


def bar_svg(p, q):
    return ('<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">\n'
            f'<path fill="none" stroke="#ffffff" stroke-width="{BAR_WIDTH}" stroke-linecap="round" '
            f'd="M{p[0]:.2f} {p[1]:.2f} L{q[0]:.2f} {q[1]:.2f}"/>\n</svg>\n')


def specialized(base, tinted=None):
    out = [{"value": base}]
    if tinted is not None:
        out.append({"appearance": "tinted", "value": tinted})
    return out


def document():
    gradient = lambda pair: {"linear-gradient": [color(pair[0]), color(pair[1])]}
    groups = []
    for name, _, _, fill, opacity, gray in BARS:
        groups.append({
            "name": name,
            "layers": [{"image-name": name + ".svg", "name": name, "glass": True,
                        "position": {"scale": 1, "translation-in-points": [0, 0]},
                        "opacity-specializations": specialized(opacity),
                        "fill-specializations": specialized(gradient(fill), tinted={"solid": color((gray, gray, gray))})}],
            "shadow": {"kind": "layer-color", "opacity": 0.45},
            "translucency": {"enabled": True, "value": 0.3},
            "specular": True, "lighting": "individual",
        })
    return {"fill-specializations": [{"value": gradient(TILE)}], "groups": groups,
            "supported-platforms": {"squares": ["macOS"]}}


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "Resources", "AppIcon.icon")
    out = os.path.abspath(out)
    assets = os.path.join(out, "Assets")
    os.makedirs(assets, exist_ok=True)
    # Clear old layers first. The disk is case-insensitive: writing "play.svg" over an existing
    # "Play.svg" keeps the old spelling, so a cleanup after writing would delete the new file.
    for existing in os.listdir(assets):
        if existing.lower().endswith(".svg"):
            os.remove(os.path.join(assets, existing))
    for name, p, q, _, _, _ in BARS:
        with open(os.path.join(assets, name + ".svg"), "w") as f:
            f.write(bar_svg(p, q))
    with open(os.path.join(out, "icon.json"), "w") as f:
        json.dump(document(), f, indent=2)

    xs = [x for _, p, q, _, _, _ in BARS for x in (p[0], q[0])]
    ys = [y for _, p, q, _, _, _ in BARS for y in (p[1], q[1])]
    half = BAR_WIDTH / 2
    left, right, top, bottom = min(xs) - half, max(xs) + half, min(ys) - half, max(ys) + half
    print(f"wrote {out}")
    print(f"glyph {right - left:.0f} × {bottom - top:.0f} px ({(bottom - top) / 10.24:.0f} % of the tile tall), "
          f"box center ({(left + right) / 2:.0f}, {(top + bottom) / 2:.0f})")
    for name, p, q, _, _, _ in BARS:
        print(f"{name}: {math.hypot(q[0] - p[0], q[1] - p[1]):.0f} px long, {math.degrees(math.atan2(q[1] - p[1], q[0] - p[0])):.0f}°")


if __name__ == "__main__":
    main()
