#!/usr/bin/env python3
"""Generates Reel's app icon, the Icon Composer document Resources/AppIcon.icon.

A translucent glass film reel with three large windows, and a frosted white play arrow floating
in front of it, on a vivid berry-pink tile. It follows the macOS 27 Liquid Glass language of
Apple's own icons: one large glyph built from frosted, translucent planes, and a tile whose
gradient and Dark appearance the system derives itself (dark tile, glyph in the tile's color).

At 16 px it reads as a disc with a white play arrow; from 32 px up the windows show the reel.

    tools/icon/make-icon.py            # rewrite Resources/AppIcon.icon and print the geometry
    tools/icon/make-icon.py OUT.icon   # write elsewhere (to try variations)

Then: tools/icon/review.sh check|one|zoom|board … and tools/make-icns.sh for the fallbacks.
The previous design (white reel, plum arrow, October 2026) is in tools/icon/archive/.

Icon Composer facts this relies on (verified with ictool 27): groups listed first are in front;
"*-specializations" arrays hold the base value without an "appearance" key plus "dark" /
"tinted" overrides, and "tinted" also drives the Clear appearances; with an "automatic-gradient"
tile and white layers, the system builds the Dark appearance itself.
"""
import json
import math
import os
import sys

CENTER = 512.0

# Geometry, in points on the 1024 canvas.
REEL_RADIUS = 364       # 71 % of the tile, the scale of Apple's own glyphs
HOLE_RADIUS = 78
HOLE_DISTANCE = 246     # window centers from the reel center
HOLE_ANGLES = (60, 180, 300)   # between the arrow's corners, mirrored top to bottom
ARROW_RADIUS = 224      # circumradius of the play triangle before rounding
ARROW_CORNER = 46
ARROW_SHIFT_X = 4       # the centroid sits a touch right of center to balance the left window

# Color. The system derives the tile gradient and the Dark appearance from this one value.
TILE = (0.90, 0.12, 0.52)
WHITE = (1.0, 1.0, 1.0)
REEL_OPACITY = 0.42             # translucent white glass over the tile
ARROW_TINTED = (1.4, 1.4, 1.4)  # Tinted/Clear: brighter than white keeps the arrow the strongest shape
REEL_TINTED = (0.55, 0.55, 0.55)


def color(rgb, alpha=1.0):
    r, g, b = rgb
    return f"extended-srgb:{r:.4f},{g:.4f},{b:.4f},{alpha:.4f}"


def circle(cx, cy, r):
    return f"M{cx - r:.2f} {cy:.2f} a{r:.2f} {r:.2f} 0 1 0 {2 * r:.2f} 0 a{r:.2f} {r:.2f} 0 1 0 {-2 * r:.2f} 0 Z "


def rounded_triangle(radius, corner):
    """Right-pointing equilateral triangle centered on the canvas, corners rounded by `corner`."""
    pts = [(CENTER + radius, CENTER),
           (CENTER - radius / 2, CENTER - radius * math.sqrt(3) / 2),
           (CENTER - radius / 2, CENTER + radius * math.sqrt(3) / 2)]
    tangents = []
    for i, p in enumerate(pts):
        prev, nxt = pts[i - 1], pts[(i + 1) % 3]

        def unit(a, b):
            dx, dy = b[0] - a[0], b[1] - a[1]
            length = math.hypot(dx, dy)
            return dx / length, dy / length
        u1, u2 = unit(p, prev), unit(p, nxt)
        angle = math.acos(max(-1.0, min(1.0, u1[0] * u2[0] + u1[1] * u2[1])))
        t = corner / math.tan(angle / 2)
        tangents.append(((p[0] + u1[0] * t, p[1] + u1[1] * t), (p[0] + u2[0] * t, p[1] + u2[1] * t)))
    d = f"M{tangents[0][1][0]:.2f} {tangents[0][1][1]:.2f} "
    for i in range(1, 4):
        a, b = tangents[i % 3]
        d += f"L{a[0]:.2f} {a[1]:.2f} A{corner:.2f} {corner:.2f} 0 0 0 {b[0]:.2f} {b[1]:.2f} "
    return d + "Z "


def svg(d):
    return ('<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">\n'
            f'<path fill-rule="evenodd" fill="#ffffff" d="{d}"/>\n</svg>\n')


def holes():
    return [(CENTER + HOLE_DISTANCE * math.cos(math.radians(a)), CENTER + HOLE_DISTANCE * math.sin(math.radians(a)))
            for a in HOLE_ANGLES]


def specialized(base, tinted=None):
    out = [{"value": base}]
    if tinted is not None:
        out.append({"appearance": "tinted", "value": tinted})
    return out


def document():
    at = lambda dx: {"scale": 1, "translation-in-points": [dx, 0]}
    solid = lambda rgb: {"solid": color(rgb)}
    return {
        "fill-specializations": [{"value": {"automatic-gradient": color(TILE)}}],
        "groups": [
            {"name": "Play",
             "layers": [{"image-name": "play.svg", "name": "Play", "glass": True, "position": at(ARROW_SHIFT_X),
                         "fill-specializations": specialized(solid(WHITE), tinted=solid(ARROW_TINTED))}],
             "shadow": {"kind": "layer-color", "opacity": 0.5},
             "translucency": {"enabled": True, "value": 0.15},
             "specular": True, "lighting": "individual"},
            {"name": "Reel",
             "layers": [{"image-name": "reel.svg", "name": "Reel", "glass": True, "position": at(0),
                         "opacity-specializations": specialized(REEL_OPACITY),
                         "fill-specializations": specialized(solid(WHITE), tinted=solid(REEL_TINTED))}],
             "shadow": {"kind": "neutral", "opacity": 0.35},
             "translucency": {"enabled": True, "value": 0.55},
             "specular": True, "lighting": "individual"},
        ],
        "supported-platforms": {"squares": ["macOS"]},
    }


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "Resources", "AppIcon.icon")
    out = os.path.abspath(out)
    assets = os.path.join(out, "Assets")
    os.makedirs(assets, exist_ok=True)
    reel = circle(CENTER, CENTER, REEL_RADIUS) + "".join(circle(x, y, HOLE_RADIUS) for x, y in holes())
    files = {"reel.svg": svg(reel), "play.svg": svg(rounded_triangle(ARROW_RADIUS, ARROW_CORNER))}
    # Clear old layers first. The disk is case-insensitive: writing "play.svg" over an existing
    # "Play.svg" keeps the old spelling, so a cleanup after writing would delete the new file.
    for existing in os.listdir(assets):
        if existing.lower().endswith(".svg"):
            os.remove(os.path.join(assets, existing))
    for name, text in files.items():
        with open(os.path.join(assets, name), "w") as f:
            f.write(text)
    with open(os.path.join(out, "icon.json"), "w") as f:
        json.dump(document(), f, indent=2)

    inradius = ARROW_RADIUS / 2
    print(f"wrote {out}")
    print(f"reel {2 * REEL_RADIUS} px ({2 * REEL_RADIUS / 10.24:.0f} % of the tile); window edge to rim {REEL_RADIUS - HOLE_DISTANCE - HOLE_RADIUS} px")
    print(f"arrow {ARROW_RADIUS * 1.5:.0f} px wide, {ARROW_RADIUS * math.sqrt(3):.0f} px tall, centroid x {CENTER + ARROW_SHIFT_X:.0f}")
    for a in HOLE_ANGLES:
        # Each window faces one side of the arrow; the gap is measured along the line through both centers.
        shift = ARROW_SHIFT_X * math.cos(math.radians(a))
        print(f"window at {a}°: gap to arrow {HOLE_DISTANCE - HOLE_RADIUS - inradius - shift:.0f} px")


if __name__ == "__main__":
    main()
