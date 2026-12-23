#!/usr/bin/env python3
"""Generates Reel's app icon, the Icon Composer document Resources/AppIcon.icon.

A strip of white glass film crossing a night-blue tile at an angle and running off both edges,
with three frames lit in cyan, blue and violet. It follows the macOS 27 Liquid Glass language:
one large frosted object in front of colored glass, on a dark tile.

    tools/icon/make-icon.py            # rewrite Resources/AppIcon.icon and print the geometry
    tools/icon/make-icon.py OUT.icon   # write elsewhere (to try variations)

Then: tools/icon/review.sh check|one|zoom|board … and tools/make-icns.sh for the fallbacks.
Earlier designs are in tools/icon/archive/.

Icon Composer facts this relies on (verified with ictool 27): groups listed first are in front;
"*-specializations" arrays hold the base value without an "appearance" key plus "tinted"
overrides, and "tinted" also drives the Clear appearances; linear gradients run top to bottom;
a zero-radius arc in an SVG path makes CoreSVG log an error, so square corners are plain lines.
"""
import json
import math
import os
import sys

CENTER = 512.0

# Geometry, in points on the 1024 canvas, laid out flat and then rotated around the center.
ANGLE = -24.0            # degrees; the strip climbs to the right
BAND = 440               # width of the film
STRIP_LENGTH = 1500      # longer than the tile, so the system's mask cuts both ends
FRAME_WIDTH = 310
FRAME_HEIGHT = BAND - 196
FRAME_GAP = 46
FRAME_CORNER = 44
PERFORATION = (54, 42, 13)   # width, height, corner radius
PERFORATION_PITCH = 89
PERFORATION_INSET = 50       # perforation centers from the film's edges

# Colors (extended sRGB), gradients top to bottom.
TILE = ((0.17, 0.18, 0.27), (0.05, 0.05, 0.10))     # night blue; the same in Light and Dark
WHITE = (1.0, 1.0, 1.0)
FRAMES = [                                            # left to right
    ((0.30, 0.95, 0.95), (0.08, 0.72, 0.96)),         # cyan
    ((0.40, 0.58, 1.00), (0.36, 0.36, 0.98)),         # blue
    ((0.78, 0.50, 1.00), (0.58, 0.30, 0.95)),         # violet
]
STRIP_OPACITY = 0.94
FRAME_OPACITY = 0.92
STRIP_TINTED = (1.3, 1.3, 1.3)    # Tinted/Clear: the film stays the brightest shape
FRAME_TINTED = (0.5, 0.5, 0.5)


def color(rgb, alpha=1.0):
    return "extended-srgb:%.4f,%.4f,%.4f,%.4f" % (rgb[0], rgb[1], rgb[2], alpha)


def rotated(point):
    a = math.radians(ANGLE)
    dx, dy = point[0] - CENTER, point[1] - CENTER
    return (CENTER + dx * math.cos(a) - dy * math.sin(a), CENTER + dx * math.sin(a) + dy * math.cos(a))


def rectangle(cx, cy, w, h):
    corners = [(cx - w / 2, cy - h / 2), (cx + w / 2, cy - h / 2), (cx + w / 2, cy + h / 2), (cx - w / 2, cy + h / 2)]
    return "M" + " L".join("%.2f %.2f" % rotated(p) for p in corners) + " Z "


def rounded_rectangle(cx, cy, w, h, r):
    x0, x1, y0, y1 = cx - w / 2, cx + w / 2, cy - h / 2, cy + h / 2
    P = lambda x, y: "%.2f %.2f" % rotated((x, y))
    return ("M%s L%s A%.2f %.2f 0 0 1 %s L%s A%.2f %.2f 0 0 1 %s L%s A%.2f %.2f 0 0 1 %s L%s A%.2f %.2f 0 0 1 %s Z " % (
        P(x0 + r, y0), P(x1 - r, y0), r, r, P(x1, y0 + r), P(x1, y1 - r), r, r, P(x1 - r, y1),
        P(x0 + r, y1), r, r, P(x0, y1 - r), P(x0, y0 + r), r, r, P(x0 + r, y0)))


def svg(d):
    return ('<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">\n'
            '<path fill-rule="evenodd" fill="#ffffff" d="%s"/>\n</svg>\n' % d)


def frame_center(k):
    return CENTER + k * (FRAME_WIDTH + FRAME_GAP)


def strip_path():
    """The film: a band with five frame windows and a row of perforations along each edge."""
    d = rectangle(CENTER, CENTER, STRIP_LENGTH, BAND)
    for k in range(-2, 3):
        d += rounded_rectangle(frame_center(k), CENTER, FRAME_WIDTH, FRAME_HEIGHT, FRAME_CORNER)
    w, h, r = PERFORATION
    for k in range(-12, 13):
        for offset in (-BAND / 2 + PERFORATION_INSET, BAND / 2 - PERFORATION_INSET):
            d += rounded_rectangle(CENTER + k * PERFORATION_PITCH, CENTER + offset, w, h, r)
    return d


def specialized(base, tinted=None):
    out = [{"value": base}]
    if tinted is not None:
        out.append({"appearance": "tinted", "value": tinted})
    return out


def document():
    gradient = lambda pair: {"linear-gradient": [color(pair[0]), color(pair[1])]}
    solid = lambda rgb: {"solid": color(rgb)}
    still = {"scale": 1, "translation-in-points": [0, 0]}
    frames = [{"image-name": "frame%d.svg" % i, "name": "frame%d" % i, "glass": True, "position": still,
               "fill-specializations": specialized(gradient(fill), tinted=solid(FRAME_TINTED)),
               "opacity-specializations": specialized(FRAME_OPACITY)}
              for i, fill in enumerate(FRAMES)]
    return {
        "fill-specializations": [{"value": gradient(TILE)}],
        "groups": [
            {"name": "Strip",
             "layers": [{"image-name": "strip.svg", "name": "strip", "glass": True, "position": still,
                         "fill-specializations": specialized(solid(WHITE), tinted=solid(STRIP_TINTED)),
                         "opacity-specializations": specialized(STRIP_OPACITY)}],
             "shadow": {"kind": "layer-color", "opacity": 0.5},
             "translucency": {"enabled": True, "value": 0.25},
             "specular": True, "lighting": "individual"},
            {"name": "Frames", "layers": frames,
             "shadow": {"kind": "neutral", "opacity": 0.2},
             "translucency": {"enabled": True, "value": 0.35},
             "specular": False, "lighting": "individual"},
        ],
        "supported-platforms": {"squares": ["macOS"]},
    }


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "Resources", "AppIcon.icon")
    out = os.path.abspath(out)
    assets = os.path.join(out, "Assets")
    os.makedirs(assets, exist_ok=True)
    files = {"strip.svg": svg(strip_path())}
    for i, k in enumerate((-1, 0, 1)):
        # Each colored frame is a touch larger than its window so no tile shows at the edges.
        files["frame%d.svg" % i] = svg(rounded_rectangle(frame_center(k), CENTER, FRAME_WIDTH + 6, FRAME_HEIGHT + 6, FRAME_CORNER + 2))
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
    print("wrote %s" % out)
    print("film %d px wide at %d°; frames %d × %d px, %d px apart; %d perforations per edge every %d px"
          % (BAND, ANGLE, FRAME_WIDTH, FRAME_HEIGHT, FRAME_GAP, 25, PERFORATION_PITCH))


if __name__ == "__main__":
    main()
