#!/usr/bin/env python3
"""Generates Reel's app icon, the Icon Composer document Resources/AppIcon.icon.

A white glass film reel with four holes, a raised plum glass play arrow in front, a translucent
lilac plane behind (it forms the single rim and shows through the holes), on a berry-magenta to
plum background. Designed for the macOS 27 Liquid Glass renderer.

The contrast hierarchy is the point: the arrow is the strongest shape in every appearance, the
holes are clearly weaker. At 16 px the icon reads as a disc with a play arrow; from Dock size
up the holes reveal the reel.

    tools/icon/make-icon.py            # rewrite Resources/AppIcon.icon and print the geometry
    tools/icon/make-icon.py OUT.icon   # write elsewhere (to try variations)

Then: tools/icon/review.sh check|one|zoom|board … and tools/make-icns.sh for the fallbacks.
Icon Composer facts this relies on (verified with ictool 27.0): groups listed first are in front;
at most four groups; "*-specializations" arrays hold the base value without an "appearance" key
plus "dark" / "tinted" overrides, and "tinted" also drives the Clear appearances; shadow kinds are
"neutral" and "layer-color"; linear gradients run top to bottom.
"""
import json
import math
import os
import sys

CENTER = 512.0

# Geometry, in points on the 1024 canvas.
RIM_RADIUS = 325        # back plane: its band outside the reel disc is the rim (650 px across)
REEL_RADIUS = 301       # white glass disc
HOLE_RADIUS = 46
HOLE_DISTANCE = 230     # hole centers from the disc center
HOLE_ANGLES = (45, 135, 225, 315)
ARROW_RADIUS = 205      # circumradius of the play triangle before rounding
ARROW_CORNER = 36       # corner rounding
ARROW_SHIFT_X = -6      # snaps the arrow's back edge to whole pixels at 16 px (centroid stays within 7 pt)

# Colors (extended sRGB). Values above 1.0 are allowed and brighten the glass in Tinted/Clear.
BACKGROUND = ((0.80, 0.11, 0.53), (0.38, 0.03, 0.36))        # berry-magenta → plum
BACKGROUND_DARK = ((0.48, 0.07, 0.46), (0.20, 0.02, 0.26))   # saturated deep plum, not black
ARROW = ((0.44, 0.06, 0.39), (0.25, 0.00, 0.22))
ARROW_DARK = ((0.38, 0.04, 0.34), (0.22, 0.00, 0.20))
ARROW_TINTED = (0.0, 0.0, 0.0)                               # Tinted/Clear: the arrow shows the background through
REEL = (1.0, 1.0, 1.0)
REEL_DARK = (1.0, 0.90, 0.98)                                # luminous lilac-white
REEL_TINTED = (1.3, 1.3, 1.3)
BACK = (0.86, 0.52, 0.86)
BACK_DARK = (0.79, 0.47, 0.83)
BACK_TINTED = (0.72, 0.72, 0.72)
BACK_OPACITY, BACK_OPACITY_TINTED = 0.75, 1.0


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


def specialized(base, dark=None, tinted=None):
    out = [{"value": base}]
    if dark is not None:
        out.append({"appearance": "dark", "value": dark})
    if tinted is not None:
        out.append({"appearance": "tinted", "value": tinted})
    return out


def document():
    at = lambda dx: {"scale": 1, "translation-in-points": [dx, 0]}
    gradient = lambda pair: {"linear-gradient": [color(pair[0]), color(pair[1])]}
    solid = lambda rgb: {"solid": color(rgb)}
    return {
        "fill-specializations": specialized(gradient(BACKGROUND), dark=gradient(BACKGROUND_DARK)),
        "groups": [
            {"name": "Play",
             "layers": [{"image-name": "play.svg", "name": "Play", "glass": True, "position": at(ARROW_SHIFT_X),
                         "fill-specializations": specialized(gradient(ARROW), dark=gradient(ARROW_DARK), tinted=solid(ARROW_TINTED))}],
             "shadow": {"kind": "layer-color", "opacity": 0.6},
             "translucency": {"enabled": False, "value": 0.0},
             "specular": True, "lighting": "individual"},
            {"name": "Reel",
             "layers": [{"image-name": "reel.svg", "name": "Reel", "glass": True, "position": at(0),
                         "fill-specializations": specialized(solid(REEL), dark=solid(REEL_DARK), tinted=solid(REEL_TINTED))}],
             "shadow": {"kind": "neutral", "opacity": 0.45},
             "translucency": {"enabled": True, "value": 0.2},
             "specular": True, "lighting": "individual"},
            {"name": "Back",
             "layers": [{"image-name": "back.svg", "name": "Back", "position": at(0),
                         "opacity-specializations": specialized(BACK_OPACITY, tinted=BACK_OPACITY_TINTED),
                         "fill-specializations": specialized(solid(BACK), dark=solid(BACK_DARK), tinted=solid(BACK_TINTED))}],
             "shadow": {"kind": "neutral", "opacity": 0.3},
             "translucency": {"enabled": True, "value": 0.5},
             "specular": False, "lighting": "individual"},
        ],
        "supported-platforms": {"squares": ["macOS"]},
    }


def arrow_metrics():
    """Centroid and bounding box of the rounded triangle, by sampling (before ARROW_SHIFT_X)."""
    inner = ARROW_RADIUS - 2 * ARROW_CORNER
    v = [(CENTER + inner, CENTER), (CENTER - inner / 2, CENTER - inner * math.sqrt(3) / 2),
         (CENTER - inner / 2, CENTER + inner * math.sqrt(3) / 2)]
    def seg_distance(px, py, a, b):
        dx, dy = b[0] - a[0], b[1] - a[1]
        t = max(0.0, min(1.0, ((px - a[0]) * dx + (py - a[1]) * dy) / (dx * dx + dy * dy)))
        return math.hypot(px - (a[0] + t * dx), py - (a[1] + t * dy))
    def edge_distance(x, y):
        return min(seg_distance(x, y, v[i], v[(i + 1) % 3]) for i in range(3)) - ARROW_CORNER
    def inside(x, y):
        s = [(v[(i + 1) % 3][0] - v[i][0]) * (y - v[i][1]) - (v[(i + 1) % 3][1] - v[i][1]) * (x - v[i][0]) for i in range(3)]
        return all(q >= 0 for q in s) or all(q <= 0 for q in s) or edge_distance(x, y) <= 0
    sx = sy = n = 0
    xs = []
    for xi in range(250, 780):
        for yi in range(250, 780):
            x, y = xi + 0.5, yi + 0.5
            if inside(x, y):
                sx += x; sy += y; n += 1; xs.append(x)
    return (sx / n, sy / n), (min(xs), max(xs)), edge_distance


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "Resources", "AppIcon.icon")
    out = os.path.abspath(out)
    assets = os.path.join(out, "Assets")
    os.makedirs(assets, exist_ok=True)
    reel = circle(CENTER, CENTER, REEL_RADIUS) + "".join(circle(x, y, HOLE_RADIUS) for x, y in holes())
    files = {"reel.svg": svg(reel), "play.svg": svg(rounded_triangle(ARROW_RADIUS, ARROW_CORNER)),
             "back.svg": svg(circle(CENTER, CENTER, RIM_RADIUS))}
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

    (cx, cy), (x0, x1), edge = arrow_metrics()
    print(f"wrote {out}")
    print(f"reel {2 * REEL_RADIUS} px, rim {2 * RIM_RADIUS} px; hole edge to rim {REEL_RADIUS - HOLE_DISTANCE - HOLE_RADIUS:.1f} px")
    print(f"arrow centroid ({cx + ARROW_SHIFT_X:.1f}, {cy:.1f}), bbox x {x0 + ARROW_SHIFT_X:.0f}…{x1 + ARROW_SHIFT_X:.0f}")
    for (x, y), a in zip(holes(), HOLE_ANGLES):
        clearance = edge(x - ARROW_SHIFT_X, y) - HOLE_RADIUS
        print(f"hole at {a}°: clearance to arrow {clearance:.1f} px")


if __name__ == "__main__":
    main()
