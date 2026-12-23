"""Prototype Icon Composer documents for Reel in the macOS 27 glass language. Usage: proto.py OUTDIR"""
import json, math, os, sys
OUT = sys.argv[1]
C = 512.0

def col(rgb, a=1.0): return "extended-srgb:%.4f,%.4f,%.4f,%.4f" % (rgb[0], rgb[1], rgb[2], a)
def spec(base, dark=None, tinted=None):
    out = [{"value": base}]
    if dark is not None: out.append({"appearance": "dark", "value": dark})
    if tinted is not None: out.append({"appearance": "tinted", "value": tinted})
    return out
def solid(rgb): return {"solid": col(rgb)}
def grad(a, b): return {"linear-gradient": [col(a), col(b)]}

def svg(body):
    return '<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">\n%s\n</svg>\n' % body
def path(d, stroke=0):
    extra = ' stroke="#ffffff" stroke-width="%.1f" stroke-linejoin="round" stroke-linecap="round"' % stroke if stroke else ""
    return '<path fill-rule="evenodd" fill="#ffffff"%s d="%s"/>' % (extra, d)
def circle(cx, cy, r):
    return "M%.2f %.2f a%.2f %.2f 0 1 0 %.2f 0 a%.2f %.2f 0 1 0 %.2f 0 Z " % (cx - r, cy, r, r, 2 * r, r, r, -2 * r)
def poly(pts):
    return "M" + " L".join("%.2f %.2f" % p for p in pts) + " Z "
def tri_pts(cx, cy, R, rot=0.0):
    return [(cx + R * math.cos(math.radians(rot + a)), cy + R * math.sin(math.radians(rot + a))) for a in (0, 120, 240)]
def tri(cx, cy, R, corner):
    """Right-pointing triangle with rounded corners: inner triangle stroked with round joins."""
    inner = R - 2 * corner
    return path(poly(tri_pts(cx, cy, inner)), stroke=2 * corner)
def capsule(p, q, w):
    return '<path fill="none" stroke="#ffffff" stroke-width="%.1f" stroke-linecap="round" d="M%.2f %.2f L%.2f %.2f"/>' % (w, p[0], p[1], q[0], q[1])
def segment(cx, cy, Rd, normal_deg, dist, corner):
    """Disc of radius Rd cut by a chord at `dist` from the center; the part on the normal's side. Rounded by `corner`."""
    Rd2 = Rd - corner; d2 = dist + corner
    half = math.degrees(math.acos(d2 / Rd2))
    pts = []
    n = 48
    for i in range(n + 1):
        a = math.radians(normal_deg - half + 2 * half * i / n)
        pts.append((cx + Rd2 * math.cos(a), cy + Rd2 * math.sin(a)))
    return path(poly(pts), stroke=2 * corner)

def layer(name, body, fill, dark=None, tinted=None, opacity=1.0, opacity_tinted=None, glass=True, dx=0, dy=0, blend=None):
    l = {"image-name": name + ".svg", "name": name, "glass": glass,
         "position": {"scale": 1, "translation-in-points": [dx, dy]},
         "fill-specializations": spec(fill, dark, tinted), "_svg": svg(body)}
    if opacity != 1.0 or opacity_tinted is not None:
        l["opacity-specializations"] = spec(opacity, tinted=opacity_tinted)
    if blend: l["blend-mode"] = blend
    return l
def group(name, layers, shadow=("neutral", 0.5), translucency=None, specular=True, lighting="individual", blur=None):
    g = {"name": name, "layers": layers, "shadow": {"kind": shadow[0], "opacity": shadow[1]},
         "translucency": {"enabled": translucency is not None, "value": translucency or 0.0},
         "specular": specular, "lighting": lighting}
    if blur is not None: g["blur-material"] = blur
    return g
def write(name, background, groups):
    d = os.path.join(OUT, name, "AppIcon.icon"); a = os.path.join(d, "Assets"); os.makedirs(a, exist_ok=True)
    for f in os.listdir(a): os.remove(os.path.join(a, f))
    for g in groups:
        for l in g["layers"]:
            open(os.path.join(a, l["image-name"]), "w").write(l.pop("_svg"))
    doc = {"fill-specializations": background, "groups": groups, "supported-platforms": {"squares": ["macOS"]}}
    json.dump(doc, open(os.path.join(d, "icon.json"), "w"), indent=2)

WHITE = (1, 1, 1)
BERRY = spec(grad((0.93, 0.20, 0.58), (0.52, 0.05, 0.42)), dark=grad((0.50, 0.08, 0.42), (0.20, 0.02, 0.22)))
PAPER = spec(grad((1.0, 1.0, 1.0), (0.93, 0.93, 0.95)), dark=grad((0.17, 0.16, 0.19), (0.07, 0.06, 0.09)))

# A. Stack: three overlapping glass play triangles, like frames fanned out of a reel.
def stack(name, bg, front, mid, back):
    R = 268
    gs = [
        group("Front", [layer("front", tri(C + 96, C, R, 40), *front)], shadow=("layer-color", 0.5), translucency=0.25),
        group("Middle", [layer("middle", tri(C + 6, C, R * 0.93, 38), *mid)], shadow=("layer-color", 0.45), translucency=0.5),
        group("Back", [layer("back", tri(C - 78, C, R * 0.86, 36), *back)], shadow=("layer-color", 0.4), translucency=0.6, specular=False),
    ]
    write(name, bg, gs)
stack("A-stack-berry", BERRY,
      (solid(WHITE), None, solid((1.4, 1.4, 1.4))),
      (solid(WHITE), None, solid((0.75, 0.75, 0.75)), 0.58),
      (solid(WHITE), None, solid((0.45, 0.45, 0.45)), 0.30))
stack("A-stack-paper", PAPER,
      (grad((1.00, 0.30, 0.62), (0.80, 0.08, 0.50)), None, solid((0.05, 0.05, 0.05))),
      (grad((0.80, 0.22, 0.78), (0.56, 0.10, 0.66)), None, solid((0.35, 0.35, 0.35)), 0.85),
      (grad((0.52, 0.26, 0.92), (0.36, 0.14, 0.74)), None, solid((0.6, 0.6, 0.6)), 0.75))

# B. Rings: Podcasts-style translucent reel discs with one big frosted play.
def rings(name, bg):
    gs = [
        group("Play", [layer("play", tri(C, C, 236, 44), solid(WHITE), None, solid((1.4, 1.4, 1.4)))], shadow=("layer-color", 0.5), translucency=0.2),
        group("Hub", [layer("hub", path(circle(C, C, 250)), solid(WHITE), None, solid((0.6, 0.6, 0.6)), opacity=0.30)], shadow=("neutral", 0.3), translucency=0.6),
        group("Reel", [layer("reel", path(circle(C, C, 356)), solid(WHITE), None, solid((0.4, 0.4, 0.4)), opacity=0.22)], shadow=("neutral", 0.3), translucency=0.6, specular=True),
    ]
    write(name, bg, gs)
rings("B-rings-berry", BERRY)

# C. Sticks: a play triangle built from three crossing frosted glass bars (App Store style).
def sticks(name, bg):
    R = 300; w = 96; ext = 34
    v = tri_pts(C + 30, C, R)
    layers = []
    for i in range(3):
        p, q = v[i], v[(i + 1) % 3]
        ux, uy = q[0] - p[0], q[1] - p[1]; L = math.hypot(ux, uy); ux, uy = ux / L, uy / L
        layers.append(layer("bar%d" % i, capsule((p[0] - ux * ext, p[1] - uy * ext), (q[0] + ux * ext, q[1] + uy * ext), w),
                            solid(WHITE), None, solid((1.3, 1.3, 1.3)), opacity=(1.0, 0.8, 0.62)[i]))
    gs = [group("Bar%d" % i, [layers[i]], shadow=("layer-color", 0.45), translucency=0.3) for i in range(3)]
    write(name, bg, gs)
sticks("C-sticks-berry", BERRY)

# D. Iris: three overlapping translucent glass blades around a play-shaped opening; overlaps read as reel spokes.
def iris(name, bg, fills, Rd=352, hole=176, corner=30, rot=0.0):
    gs = []
    for i in range(3):
        normal = rot + 60 + 120 * i   # outward normal of the triangle side between vertices i and i+1
        body = segment(C, C, Rd, normal, hole / 2.0, corner)
        f = fills[i]
        gs.append(group("Blade%d" % i, [layer("blade%d" % i, body, *f)], shadow=("layer-color", 0.35), translucency=0.45))
    write(name, bg, gs)
iris("D-iris-berry", BERRY, [
    (solid(WHITE), None, solid((1.2, 1.2, 1.2)), 0.72, 0.8),
    (solid(WHITE), None, solid((1.2, 1.2, 1.2)), 0.72, 0.8),
    (solid(WHITE), None, solid((1.2, 1.2, 1.2)), 0.72, 0.8)])
iris("D-iris-paper", PAPER, [
    (grad((1.00, 0.36, 0.60), (0.88, 0.10, 0.48)), None, solid((0.1, 0.1, 0.1)), 0.80, 0.8),
    (grad((0.74, 0.30, 0.92), (0.50, 0.14, 0.78)), None, solid((0.1, 0.1, 0.1)), 0.80, 0.8),
    (grad((1.00, 0.58, 0.30), (0.96, 0.36, 0.22)), None, solid((0.1, 0.1, 0.1)), 0.80, 0.8)])
print("written:", sorted(os.listdir(OUT)))

# ---- round 2 ----
AUTO = [{"value": {"automatic-gradient": col((0.93, 0.16, 0.56))}}]
BRIGHT = spec(grad((1.00, 0.30, 0.64), (0.78, 0.08, 0.50)), dark=grad((0.50, 0.08, 0.42), (0.20, 0.02, 0.22)))

def tri_rot(cx, cy, R, corner, rot):
    inner = R - 2 * corner
    return path(poly(tri_pts(cx, cy, inner, rot)), stroke=2 * corner)

# A2: stack with wider steps, so the layers read as frames and not as motion lines.
def stack2(name, bg, dx=(120, 0, -112), scale=(1.0, 0.90, 0.80), op=(1.0, 0.55, 0.30), R=262):
    names = ("front", "middle", "back")
    gs = []
    for i in range(3):
        l = layer(names[i], tri(C + dx[i], C, R * scale[i], 42 - 3 * i), solid(WHITE), None,
                  solid(((1.4, 0.8, 0.5)[i],) * 3), opacity=op[i])
        gs.append(group(names[i].capitalize(), [l], shadow=("layer-color", 0.5 - 0.05 * i), translucency=(0.2, 0.5, 0.6)[i], specular=i < 2))
    write(name, bg, gs)
stack2("A2-stack-auto", AUTO)
stack2("A2-stack-bright", BRIGHT)

# B2: rings on the system's automatic gradient.
def rings2(name, bg, R1=250, R2=356, o1=0.30, o2=0.22, play=236):
    gs = [
        group("Play", [layer("play", tri(C + 6, C, play, 44), solid(WHITE), None, solid((1.4, 1.4, 1.4)))], shadow=("layer-color", 0.5), translucency=0.2),
        group("Hub", [layer("hub", path(circle(C, C, R1)), solid(WHITE), None, solid((0.6, 0.6, 0.6)), opacity=o1)], shadow=("neutral", 0.3), translucency=0.6),
        group("Reel", [layer("reel", path(circle(C, C, R2)), solid(WHITE), None, solid((0.4, 0.4, 0.4)), opacity=o2)], shadow=("neutral", 0.3), translucency=0.6),
    ]
    write(name, bg, gs)
rings2("B2-rings-auto", AUTO)

# E: spin. One frosted play arrow with two fainter copies rotated behind it, like a reel caught turning.
def spin(name, bg, rots=(0, -34, -68), op=(1.0, 0.50, 0.26), R=300, scale=(1.0, 1.0, 1.0), disc=None):
    names = ("front", "middle", "back")
    gs = []
    for i in range(3):
        l = layer(names[i], tri_rot(C, C, R * scale[i], 46, rots[i]), solid(WHITE), None,
                  solid(((1.4, 0.8, 0.5)[i],) * 3), opacity=op[i], dx=(14 if i == 0 else 0))
        gs.append(group(names[i].capitalize(), [l], shadow=("layer-color", 0.5 - 0.08 * i), translucency=(0.2, 0.5, 0.6)[i], specular=i < 2))
    if disc:
        gs.append(group("Disc", [layer("disc", path(circle(C, C, disc)), solid(WHITE), None, solid((0.35, 0.35, 0.35)), opacity=0.16)],
                        shadow=("neutral", 0.25), translucency=0.6))
    write(name, bg, gs)
spin("E-spin-auto", AUTO)
spin("E-spin-bright", BRIGHT)
spin("E-spin-disc", BRIGHT, R=268, disc=360)

# ---- round 3 ----
def reel_path(Rd, holes, hole_r, hole_at, first_angle):
    d = circle(C, C, Rd)
    for k in range(holes):
        a = math.radians(first_angle + 360.0 * k / holes)
        d += circle(C + hole_at * math.cos(a), C + hole_at * math.sin(a), hole_r)
    return path(d)

# F: glass reel. A translucent reel with large windows; the frosted play arrow floats in front of it.
def glass_reel(name, bg, Rd=364, holes=3, hole_r=84, hole_at=236, first=60, play=232, corner=46, reel_op=0.34, rim=None, play_dx=8):
    gs = [group("Play", [layer("play", tri(C + play_dx, C, play, corner), solid(WHITE), None, solid((1.4, 1.4, 1.4)))],
                shadow=("layer-color", 0.5), translucency=0.15),
          group("Reel", [layer("reel", reel_path(Rd, holes, hole_r, hole_at, first), solid(WHITE), None, solid((0.55, 0.55, 0.55)), opacity=reel_op)],
                shadow=("neutral", 0.35), translucency=0.55)]
    if rim:
        gs.append(group("Rim", [layer("rim", path(circle(C, C, rim)), solid(WHITE), None, solid((0.35, 0.35, 0.35)), opacity=0.16)],
                        shadow=("neutral", 0.2), translucency=0.6, specular=False))
    write(name, bg, gs)
glass_reel("F-reel3", AUTO)
glass_reel("F-reel3-rim", AUTO, Rd=330, hole_r=76, hole_at=216, play=214, rim=384)
glass_reel("F-reel5", AUTO, holes=5, hole_r=60, hole_at=262, first=36, play=214)

# G: fan. Frames fanned around the arrow's tip, like film leaving a reel.
def fan(name, bg, R=258, rots=(0, 17, 34), op=(1.0, 0.52, 0.28)):
    tip = (C + 30 + R, C)
    names = ("front", "middle", "back"); gs = []
    for i in range(3):
        a = math.radians(rots[i])
        pts = []
        for (x, y) in tri_pts(C + 30, C, R - 2 * 44):
            # rotate around the arrow's tip
            dx, dy = x - tip[0], y - tip[1]
            pts.append((tip[0] + dx * math.cos(a) - dy * math.sin(a), tip[1] + dx * math.sin(a) + dy * math.cos(a)))
        l = layer(names[i], path(poly(pts), stroke=88), solid(WHITE), None, solid(((1.4, 0.8, 0.5)[i],) * 3), opacity=op[i], dy=-40)
        gs.append(group(names[i].capitalize(), [l], shadow=("layer-color", 0.5 - 0.08 * i), translucency=(0.2, 0.5, 0.6)[i], specular=i < 2))
    write(name, bg, gs)
fan("G-fan", AUTO)

# ---- round 4: refine the glass reel ----
def glass_reel2(name, bg=AUTO, Rd=364, hole_r=78, hole_at=246, play=224, corner=46, reel_op=0.36, play_dx=4, play_fill=None, reel_tr=0.55, play_tr=0.15):
    pf = play_fill or solid(WHITE)
    gs = [group("Play", [layer("play", tri(C + play_dx, C, play, corner), pf, None, solid((1.4, 1.4, 1.4)))],
                shadow=("layer-color", 0.5), translucency=play_tr),
          group("Reel", [layer("reel", reel_path(Rd, 3, hole_r, hole_at, 60), solid(WHITE), None, solid((0.55, 0.55, 0.55)), opacity=reel_op)],
                shadow=("neutral", 0.35), translucency=reel_tr)]
    write(name, bg, gs)
glass_reel2("F2-a")
glass_reel2("F2-b-gradplay", play_fill=grad((1.0, 1.0, 1.0), (1.0, 0.90, 0.96)))
glass_reel2("F2-c-denser", reel_op=0.46)
glass_reel2("F2-d-bigplay", play=240, hole_at=252, hole_r=74)
glass_reel2("F2-e-deeper", bg=[{"value": {"automatic-gradient": col((0.88, 0.10, 0.50))}}], reel_op=0.40)

# ---- round 5: no pink, no reel, nothing YouTube-like ----
def auto(rgb): return [{"value": {"automatic-gradient": col(rgb)}}]
TEAL = auto((0.04, 0.68, 0.74))
INDIGO = auto((0.36, 0.32, 0.96))
AMBER = auto((1.00, 0.66, 0.08))
NIGHT = [{"value": grad((0.16, 0.17, 0.24), (0.05, 0.05, 0.09))}]

def rot(p, a, c=(C, C)):
    a = math.radians(a); dx, dy = p[0] - c[0], p[1] - c[1]
    return (c[0] + dx * math.cos(a) - dy * math.sin(a), c[1] + dx * math.sin(a) + dy * math.cos(a))
def rrect(cx, cy, w, h, r, angle=0.0, pivot=None):
    """Rounded rectangle as a path, optionally rotated by `angle` degrees around `pivot` (default: its own center)."""
    pv = pivot or (cx, cy)
    x0, x1, y0, y1 = cx - w / 2, cx + w / 2, cy - h / 2, cy + h / 2
    P = lambda x, y: "%.2f %.2f" % rot((x, y), angle, pv)
    return ("M%s L%s A%.2f %.2f 0 0 1 %s L%s A%.2f %.2f 0 0 1 %s L%s A%.2f %.2f 0 0 1 %s L%s A%.2f %.2f 0 0 1 %s Z " % (
        P(x0 + r, y0), P(x1 - r, y0), r, r, P(x1, y0 + r), P(x1, y1 - r), r, r, P(x1 - r, y1),
        P(x0 + r, y1), r, r, P(x0, y1 - r), P(x0, y0 + r), r, r, P(x0 + r, y0)))

# H: film frame. One 35 mm frame as a frosted glass object: perforations above and below a picture window.
def film_frame(name, bg, W=660, H=520, picture=None, holes=5, frame_fill=None, pic_op=0.32):
    d = rrect(C, C, W, H, 84)
    pw, ph = W - 120, H - 232
    d += rrect(C, C, pw, ph, 44)
    step = (W - 110) / holes
    for k in range(holes):
        x = C - (W - 110) / 2 + step * (k + 0.5)
        for y in (C - H / 2 + 60, C + H / 2 - 60):
            d += rrect(x, y, 62, 50, 16)
    gs = [group("Frame", [layer("frame", path(d), frame_fill or solid(WHITE), None, solid((1.3, 1.3, 1.3)))], shadow=("layer-color", 0.5), translucency=0.2)]
    gs.append(group("Picture", [layer("picture", path(rrect(C, C, pw + 8, ph + 8, 46)), picture or solid(WHITE), None, solid((0.5, 0.5, 0.5)), opacity=pic_op)],
                    shadow=("neutral", 0.2), translucency=0.6, specular=False))
    write(name, bg, gs)
film_frame("H1-frame-teal", TEAL)
film_frame("H2-frame-night", NIGHT, picture=grad((0.20, 0.85, 0.95), (0.55, 0.35, 1.0)), pic_op=0.95)
film_frame("H3-frame-amber", AMBER)

# I: film strip. A glass strip of film crossing the tile at an angle and running off both edges.
def film_strip(name, bg, angle=-24, band=430, frames=3, frame_fills=None):
    d = rrect(C, C, 1500, band, 0, angle)
    fw, fh, gap = 300, band - 190, 44
    for k in range(-2, 3):
        d += rrect(C + k * (fw + gap), C, fw, fh, 40, angle, (C, C))
    n = 13
    for k in range(-n, n + 1):
        x = C + k * 86
        for off in (-band / 2 + 48, band / 2 - 48):
            d += rrect(x, C + off, 50, 40, 12, angle, (C, C))
    gs = [group("Strip", [layer("strip", path(d), solid(WHITE), None, solid((1.3, 1.3, 1.3)), opacity=0.92)], shadow=("layer-color", 0.5), translucency=0.25)]
    if frame_fills:
        ls = []
        for i, k in enumerate((-1, 0, 1)):
            ls.append(layer("frame%d" % i, path(rrect(C + k * (fw + gap), C, fw + 6, fh + 6, 42, angle, (C, C))), frame_fills[i], None, solid((0.5, 0.5, 0.5)), opacity=0.9))
        gs.append(group("Frames", ls, shadow=("neutral", 0.2), translucency=0.4, specular=False))
    write(name, bg, gs)
film_strip("I1-strip-indigo", INDIGO)
film_strip("I2-strip-night", NIGHT, frame_fills=[grad((0.15, 0.85, 0.80), (0.10, 0.60, 0.90)), grad((0.30, 0.55, 1.0), (0.50, 0.35, 1.0)), grad((0.75, 0.40, 1.0), (0.95, 0.35, 0.75))])

# J: screens. Three translucent glass screens stacked in depth, the way Shortcuts stacks its tiles.
def screens(name, bg, fills):
    specs = [(C + 46, C + 70, 1.0), (C, C, 0.92), (C - 46, C - 70, 0.84)]
    names = ("front", "middle", "back"); gs = []
    for i, (x, y, sc) in enumerate(specs):
        gs.append(group(names[i].capitalize(), [layer(names[i], path(rrect(x, y, 600 * sc, 372 * sc, 70 * sc)), fills[i][0], None, solid(((1.3, 0.8, 0.5)[i],) * 3), opacity=fills[i][1])],
                        shadow=("layer-color", 0.45), translucency=(0.25, 0.45, 0.55)[i], specular=True))
    write(name, bg, gs)
screens("J1-screens-indigo", INDIGO, [(solid(WHITE), 1.0), (solid(WHITE), 0.55), (solid(WHITE), 0.30)])
screens("J2-screens-night", NIGHT, [(grad((0.25, 0.90, 0.95), (0.10, 0.62, 0.95)), 0.95), (grad((0.42, 0.50, 1.0), (0.45, 0.32, 0.98)), 0.9), (grad((0.80, 0.42, 1.0), (0.62, 0.25, 0.90)), 0.85)])

# K: sticks. A play shape built from three crossing glass bars, as the App Store builds its A.
def sticks2(name, bg, fills, R=292, w=100, ext=30):
    v = tri_pts(C + 34, C, R); gs = []
    for i in range(3):
        p, q = v[i], v[(i + 1) % 3]
        ux, uy = q[0] - p[0], q[1] - p[1]; L = math.hypot(ux, uy); ux, uy = ux / L, uy / L
        body = capsule((p[0] - ux * ext, p[1] - uy * ext), (q[0] + ux * ext, q[1] + uy * ext), w)
        gs.append(group("Bar%d" % i, [layer("bar%d" % i, body, fills[i][0], None, solid((1.3, 1.3, 1.3)), opacity=fills[i][1])], shadow=("layer-color", 0.45), translucency=0.3))
    write(name, bg, gs)
sticks2("K1-sticks-teal", TEAL, [(solid(WHITE), 1.0), (solid(WHITE), 0.8), (solid(WHITE), 0.62)])
sticks2("K2-sticks-night", NIGHT, [(grad((0.25, 0.92, 0.92), (0.10, 0.70, 0.95)), 0.95), (grad((0.45, 0.52, 1.0), (0.45, 0.34, 0.98)), 0.92), (grad((0.85, 0.45, 1.0), (0.66, 0.28, 0.92)), 0.92)])

# L: monogram. A glass R whose bowl is a play shape.
def monogram(name, bg, w=104):
    x0 = C - 170; top = C - 250; bot = C + 250
    tipx = C + 215; midy = C - 62
    stem = '<path fill="none" stroke="#ffffff" stroke-width="%d" stroke-linecap="round" stroke-linejoin="round" d="M%.1f %.1f L%.1f %.1f"/>' % (w, x0, bot, x0, top)
    bowl = '<path fill="none" stroke="#ffffff" stroke-width="%d" stroke-linecap="round" stroke-linejoin="round" d="M%.1f %.1f L%.1f %.1f L%.1f %.1f"/>' % (w, x0, top, tipx, midy, x0, 2 * midy - top)
    leg = '<path fill="none" stroke="#ffffff" stroke-width="%d" stroke-linecap="round" d="M%.1f %.1f L%.1f %.1f"/>' % (w, C - 20, C + 70, C + 190, bot)
    gs = [group("Bowl", [layer("bowl", bowl, solid(WHITE), None, solid((1.3, 1.3, 1.3)))], shadow=("layer-color", 0.45), translucency=0.2),
          group("Leg", [layer("leg", leg, solid(WHITE), None, solid((1.0, 1.0, 1.0)), opacity=0.78)], shadow=("layer-color", 0.4), translucency=0.35),
          group("Stem", [layer("stem", stem, solid(WHITE), None, solid((0.8, 0.8, 0.8)), opacity=0.62)], shadow=("layer-color", 0.4), translucency=0.45)]
    write(name, bg, gs)
monogram("L1-monogram-indigo", INDIGO)
monogram("L2-monogram-teal", TEAL)

# ---- round 6: refine the finalists ----
CYAN = grad((0.30, 0.95, 0.95), (0.08, 0.72, 0.96))
BLUE = grad((0.40, 0.58, 1.00), (0.36, 0.36, 0.98))
VIOLET = grad((0.78, 0.50, 1.00), (0.58, 0.30, 0.95))
NIGHT2 = [{"value": grad((0.17, 0.18, 0.27), (0.05, 0.05, 0.10))}]

def bars(name, bg, segs, w, translucency=0.3):
    """segs: front to back list of (p, q, fill, opacity, tinted gray)."""
    gs = []
    for i, (p, q, f, op, tg) in enumerate(segs):
        gs.append(group("Bar%d" % i, [layer("bar%d" % i, capsule(p, q, w), f, None, solid((tg, tg, tg)), opacity=op)],
                        shadow=("layer-color", 0.45), translucency=translucency))
    write(name, bg, gs)

def ext_seg(p, q, e):
    ux, uy = q[0] - p[0], q[1] - p[1]; L = math.hypot(ux, uy); ux, uy = ux / L, uy / L
    return (p[0] - ux * e, p[1] - uy * e), (q[0] + ux * e, q[1] + uy * e)

def play_bars(name, bg=NIGHT2, R=286, w=108, ext=30, dx=18, order=(0, 2, 1), fills=(VIOLET, BLUE, CYAN)):
    v = tri_pts(C + dx, C, R)   # v0 tip (right), v1 lower-left, v2 upper-left  (y grows downward)
    sides = [ext_seg(v[2], v[0], ext) + (fills[0], 0.96, 1.3),   # upper bar
             ext_seg(v[1], v[2], ext) + (fills[1], 0.94, 0.75),  # vertical bar
             ext_seg(v[0], v[1], ext) + (fills[2], 0.96, 1.05)]  # lower bar
    bars(name, bg, [sides[i] for i in order], w)
play_bars("K3-play-night")
play_bars("K3-play-night-b", order=(2, 0, 1), fills=(BLUE, VIOLET, CYAN))
play_bars("K3-play-paper", bg=PAPER)
play_bars("K3-play-indigo", bg=auto((0.30, 0.26, 0.90)), fills=(solid(WHITE), solid(WHITE), solid(WHITE)))

def r_bars(name, bg=NIGHT2, w=100):
    x0 = C - 168; top = C - 236; bot = C + 246; tip = (C + 210, C - 60); back = (x0, 2 * tip[1] - top)
    segs = [((x0, top), tip, VIOLET, 0.96, 1.3),                 # bowl, upper
            (tip, back, CYAN, 0.96, 1.05),                       # bowl, lower
            ((C - 14, C + 76), (C + 196, bot), BLUE, 0.94, 0.9), # leg
            ((x0, top), (x0, bot), BLUE, 0.90, 0.7)]             # stem
    bars(name, bg, segs, w)
r_bars("L3-R-night")

def film_strip2(name, bg, angle=-24, band=440, frame_fills=None):
    def quad(cx, cy, w, h):
        pts = [rot((cx - w / 2, cy - h / 2), angle), rot((cx + w / 2, cy - h / 2), angle), rot((cx + w / 2, cy + h / 2), angle), rot((cx - w / 2, cy + h / 2), angle)]
        return poly(pts)
    d = quad(C, C, 1500, band)
    fw, fh, gap = 310, band - 196, 46
    for k in range(-2, 3):
        d += rrect(C + k * (fw + gap), C, fw, fh, 44, angle, (C, C))
    for k in range(-12, 13):
        for off in (-band / 2 + 50, band / 2 - 50):
            d += rrect(C + k * 89, C + off, 54, 42, 13, angle, (C, C))
    gs = [group("Strip", [layer("strip", path(d), solid(WHITE), None, solid((1.3, 1.3, 1.3)), opacity=0.94)], shadow=("layer-color", 0.5), translucency=0.25)]
    ls = []
    for i, k in enumerate((-1, 0, 1)):
        ls.append(layer("frame%d" % i, path(rrect(C + k * (fw + gap), C, fw + 6, fh + 6, 46, angle, (C, C))), frame_fills[i], None, solid((0.5, 0.5, 0.5)), opacity=0.92))
    gs.append(group("Frames", ls, shadow=("neutral", 0.2), translucency=0.35, specular=False))
    write(name, bg, gs)
film_strip2("I3-strip-night", NIGHT2, frame_fills=[CYAN, BLUE, VIOLET])

# ---- round 7: polish the R ----
INDIGO_BAR = grad((0.46, 0.50, 1.00), (0.34, 0.30, 0.96))
def r_bars2(name, bg=NIGHT2, w=104, x0=C - 196, top=C - 262, bot=C + 262, tipx=C + 206, bowl=330, legx=C + 172, fills=(VIOLET, CYAN, INDIGO_BAR, BLUE), ops=(0.96, 0.96, 0.94, 0.92)):
    tip = (tipx, top + bowl / 2.0); back = (x0, top + bowl)
    segs = [((x0, top), tip, fills[0], ops[0], 1.3),      # bowl, upper
            (tip, back, fills[1], ops[1], 1.05),          # bowl, lower
            (back, (legx, bot), fills[2], ops[2], 0.9),   # leg, from the same joint
            ((x0, top), (x0, bot), fills[3], ops[3], 0.7)]  # stem
    bars(name, bg, segs, w)
r_bars2("L4-R")
r_bars2("L4-R-wide", w=112, bowl=350)
r_bars2("L4-R-warm", fills=(grad((1.0, 0.62, 0.36), (1.0, 0.40, 0.42)), CYAN, INDIGO_BAR, BLUE))
