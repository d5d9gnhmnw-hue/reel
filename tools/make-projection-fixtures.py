#!/usr/bin/env python3
"""Generates the 360 and 3D test videos into Fixtures/ (and, with --bench DIR, large equirectangular benchmark clips into DIR).

Everything is synthesized: a sphere with six marker discs (the same colors and size as Tests/ReelTests/ProjectionFixtures.swift),
encoded with the Homebrew ffmpeg CLI, then given projection / stereo metadata by writing the container boxes directly (ffmpeg's command line
cannot set Spherical Video or Matroska projection tags). Nothing is downloaded.
"""
import math, os, struct, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
OUT = os.path.join(ROOT, "Fixtures")
FF = os.environ.get("FFMPEG", "/opt/homebrew/bin/ffmpeg")

MARKERS = [  # direction, color (0-1)
    ((0, 0, 1), (0.1, 0.8, 0.1)),    # front
    ((1, 0, 0), (0.9, 0.1, 0.1)),    # right
    ((0, 0, -1), (0.9, 0.1, 0.9)),   # back
    ((-1, 0, 0), (0.1, 0.9, 0.9)),   # left
    ((0, 1, 0), (0.95, 0.95, 0.95)),  # up
    ((0, -1, 0), (0.95, 0.9, 0.1)),  # down
]
BACKGROUND = (0.3, 0.3, 0.45)
COS25 = math.cos(math.radians(25))


def sphere_color(d):
    for m, c in MARKERS:
        if d[0] * m[0] + d[1] * m[1] + d[2] * m[2] > COS25:
            return c
    return BACKGROUND


def write_ppm(path, width, height, half=False):
    """An equirectangular picture of the marker sphere (a half sphere for 180 degree pictures)."""
    row_cache = []
    with open(path, "wb") as f:
        f.write(b"P6\n%d %d\n255\n" % (width, height))
        for y in range(height):
            lat = (0.5 - (y + 0.5) / height) * math.pi
            row = bytearray()
            for x in range(width):
                u = (x + 0.5) / width
                lon = (u - 0.5) * (math.pi if half else 2 * math.pi)
                d = (math.cos(lat) * math.sin(lon), math.sin(lat), math.cos(lat) * math.cos(lon))
                c = sphere_color(d)
                row += bytes(int(round(v * 255)) for v in c)
            f.write(row)


def run(args):
    subprocess.run([FF, "-hide_banner", "-loglevel", "error", "-y"] + args, check=True)


def encode(src_args, dst, vf=None, extra=None, fps=10, seconds=1):
    """H.264, BT.709 limited range, and tagged as such (the picture's RGB is converted with the BT.709 matrix the tags promise)."""
    chain = (vf + "," if vf else "") + "scale=out_color_matrix=bt709:out_range=tv,format=yuv420p"
    args = ["-loop", "1", "-framerate", str(fps)] + src_args + ["-t", str(seconds), "-vf", chain]
    args += ["-c:v", "libx264", "-preset", "veryfast", "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-an"] + (extra or []) + [dst]
    run(args)


# ---- MP4 box editing -------------------------------------------------------------------------------------------------

def box(kind, payload):
    return struct.pack(">I", 8 + len(payload)) + kind + payload


def full(kind, payload, version=0, flags=0):
    return box(kind, struct.pack(">I", (version << 24) | flags) + payload)


def parse_boxes(data, start, end):
    pos = start
    while pos + 8 <= end:
        size, kind = struct.unpack(">I4s", data[pos:pos + 8])
        header = 8
        if size == 1:
            size = struct.unpack(">Q", data[pos + 8:pos + 16])[0]
            header = 16
        elif size == 0:
            size = end - pos
        yield kind, pos, size, header
        pos += size


def inject_into_sample_entry(src, dst, extra_entry_boxes=b"", extra_trak_boxes=b""):
    """Appends boxes to the first video sample entry (and, for the V1 uuid box, to the trak)."""
    data = bytearray(open(src, "rb").read())
    path = []

    def find(start, end, wanted):
        for kind, pos, size, header in parse_boxes(data, start, end):
            if kind == wanted:
                return pos, size, header
        raise SystemExit("box %r not found" % wanted)

    moov = find(0, len(data), b"moov")
    trak = find(moov[0] + moov[2], moov[0] + moov[1], b"trak")
    chain = [moov, trak]
    mdia = find(trak[0] + trak[2], trak[0] + trak[1], b"mdia"); chain.append(mdia)
    minf = find(mdia[0] + mdia[2], mdia[0] + mdia[1], b"minf"); chain.append(minf)
    stbl = find(minf[0] + minf[2], minf[0] + minf[1], b"stbl"); chain.append(stbl)
    stsd = find(stbl[0] + stbl[2], stbl[0] + stbl[1], b"stsd"); chain.append(stsd)
    # stsd: full box header (4) + entry count (4), then the entries
    entry = find(stsd[0] + stsd[2] + 8, stsd[0] + stsd[1], data[stsd[0] + stsd[2] + 12:stsd[0] + stsd[2] + 16])
    chain.append(entry)
    # Insert at the end of the entry and/or the trak. Only the boxes that CONTAIN the insertion point grow (a trak's last child ends where the
    # trak does, but a box inserted after it belongs to the trak, not to that child). Later positions first so earlier ones stay valid.
    inserts = []
    if extra_trak_boxes:
        inserts.append((trak[0] + trak[1], extra_trak_boxes, [moov, trak]))
    if extra_entry_boxes:
        inserts.append((entry[0] + entry[1], extra_entry_boxes, chain))
    inserts.sort(key=lambda i: -i[0])
    grown = {}
    for at, blob, owners in inserts:
        data[at:at] = blob
        for pos, size, header in owners:
            current = grown.get(pos, size)
            new = current + len(blob)
            grown[pos] = new
            if header == 16:
                data[pos + 8:pos + 16] = struct.pack(">Q", new)
            else:
                data[pos:pos + 4] = struct.pack(">I", new)
    open(dst, "wb").write(data)


def sv3d(kind="equi", bounds=(0, 0, 0, 0), yaw=0.0):
    svhd = full(b"svhd", b"Reel test fixture\x00")
    prhd = full(b"prhd", struct.pack(">iii", int(yaw * 65536), 0, 0))
    if kind == "equi":
        proj = full(b"equi", struct.pack(">IIII", *bounds))
    else:
        proj = full(b"cbmp", struct.pack(">II", 0, 0))
    return box(b"sv3d", svhd + box(b"proj", prhd + proj))


def st3d(mode):
    return full(b"st3d", struct.pack(">B", mode))


def v1_uuid(projection="equirectangular", stereo=None, cropped=None, pano=None):
    xml = '<?xml version="1.0"?><rdf:SphericalVideo xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns:GSpherical="http://ns.google.com/videos/1.0/spherical/">'
    xml += "<GSpherical:Spherical>true</GSpherical:Spherical><GSpherical:Stitched>true</GSpherical:Stitched>"
    xml += "<GSpherical:StitchingSoftware>Reel fixture</GSpherical:StitchingSoftware>"
    xml += "<GSpherical:ProjectionType>%s</GSpherical:ProjectionType>" % projection
    if stereo:
        xml += "<GSpherical:StereoMode>%s</GSpherical:StereoMode>" % stereo
    if cropped and pano:
        xml += "<GSpherical:FullPanoWidthPixels>%d</GSpherical:FullPanoWidthPixels><GSpherical:CroppedAreaImageWidthPixels>%d</GSpherical:CroppedAreaImageWidthPixels>" % (pano, cropped)
    xml += "</rdf:SphericalVideo>"
    uuid = bytes.fromhex("ffcc8263f8554a938814587a02521fdd")
    return box(b"uuid", uuid + xml.encode())


def apple_vexu(projection=None, packing=None, stereo_flags=None):
    parts = b""
    if stereo_flags is not None:
        parts += box(b"eyes", full(b"stri", struct.pack(">B", stereo_flags)))
    if projection:
        parts += box(b"proj", full(b"prji", projection.encode()))
    if packing:
        parts += box(b"pack", full(b"pkin", packing.encode()))
    return box(b"vexu", parts)


# ---- Matroska editing ------------------------------------------------------------------------------------------------

def ebml_id_len(b):
    for i in range(1, 5):
        if b >> (8 - i) & 1:
            return i
    raise ValueError


def read_vint(data, pos):
    first = data[pos]
    length = 1
    while not (first >> (8 - length)) & 1:
        length += 1
    value = first & ((1 << (8 - length)) - 1)
    for i in range(1, length):
        value = (value << 8) | data[pos + i]
    return value, length


def mkv_add_projection(src, dst, projection_type, yaw=0.0):
    """Adds Video > Projection (ProjectionType, ProjectionPoseYaw) to the first track. Container sizes are 8-byte vints in ffmpeg's output."""
    data = bytearray(open(src, "rb").read())

    def element(pos):
        idlen = ebml_id_len(data[pos])
        eid = bytes(data[pos:pos + idlen])
        size, slen = read_vint(data, pos + idlen)
        return eid, pos, idlen, slen, size

    def children(start, end):
        pos = start
        while pos < end:
            eid, p, idlen, slen, size = element(pos)
            yield eid, p, idlen, slen, size
            pos = p + idlen + slen + size

    def find(start, end, wanted):
        for e in children(start, end):
            if e[0] == wanted:
                return e
        raise SystemExit("element %r not found" % wanted.hex())

    ebml = element(0)
    seg_pos = ebml[1] + ebml[2] + ebml[3] + ebml[4]
    seg = element(seg_pos)
    seg_start = seg[1] + seg[2] + seg[3]
    seg_end = len(data) if seg[4] >= (1 << 56) - 1 else seg_start + seg[4]
    tracks = find(seg_start, seg_end, b"\x16\x54\xae\x6b")
    tstart = tracks[1] + tracks[2] + tracks[3]
    entry = find(tstart, tstart + tracks[4], b"\xae")
    estart = entry[1] + entry[2] + entry[3]
    video = find(estart, estart + entry[4], b"\xe0")
    vend = video[1] + video[2] + video[3] + video[4]

    def uint(eid, value):
        raw = value.to_bytes(max(1, (value.bit_length() + 7) // 8), "big")
        return eid + bytes([0x80 | len(raw)]) + raw

    def flt(eid, value):
        return eid + bytes([0x84]) + struct.pack(">f", value)

    proj = uint(b"\x76\x71", projection_type)
    if yaw:
        proj += flt(b"\x76\x73", yaw)
    blob = b"\x76\x70" + bytes([0x80 | len(proj)]) + proj
    data[vend:vend] = blob
    for e in (video, entry, tracks, seg):
        if e is seg and seg[4] >= (1 << 56) - 1:
            continue
        pos, idlen, slen = e[1], e[2], e[3]
        old = e[4]
        new = old + len(blob)
        if new >= (1 << (7 * slen)) - 1:
            raise SystemExit("size field of %d bytes cannot hold %d" % (slen, new))
        data[pos + idlen:pos + idlen + slen] = ((1 << (7 * slen)) | new).to_bytes(slen, "big")
    open(dst, "wb").write(data)


# ---- main ------------------------------------------------------------------------------------------------------------

def make_all():
    os.makedirs(OUT, exist_ok=True)
    tmp = tempfile.mkdtemp(prefix="reel-projection-")
    eq = os.path.join(tmp, "eq.ppm")
    half = os.path.join(tmp, "half.ppm")
    write_ppm(eq, 1024, 512)
    write_ppm(half, 512, 512, half=True)

    base = os.path.join(tmp, "equirect-base.mp4")
    encode(["-i", eq], base)
    # Plain (no metadata) equirectangular file: the file name and aspect ratio must NOT make it 360.
    out = lambda name: os.path.join(OUT, name)

    inject_into_sample_entry(base, out("proj-equirect360-sv3d.mp4"), extra_entry_boxes=sv3d("equi") + st3d(0))
    inject_into_sample_entry(base, out("proj-equirect360-v1.mp4"), extra_trak_boxes=v1_uuid("equirectangular"))
    inject_into_sample_entry(base, out("proj-equirect360-plain.mp4"))

    he = os.path.join(tmp, "he.mp4")
    encode(["-i", half], he)
    inject_into_sample_entry(he, out("proj-equirect180-sv3d.mp4"), extra_entry_boxes=sv3d("equi", bounds=(0, 0, 0x40000000, 0x40000000)))
    inject_into_sample_entry(he, out("proj-equirect180-apple.mov"), extra_entry_boxes=apple_vexu(projection="hequ"))

    # Cubemap (FFmpeg's c3x2 order rludfb) made from the same sphere, then tagged.
    cube = os.path.join(tmp, "cube.mp4")
    encode(["-i", eq], cube, vf="v360=input=e:output=c3x2:w=768:h=512:interp=cubic")
    inject_into_sample_entry(cube, out("proj-cubemap-sv3d.mp4"), extra_entry_boxes=sv3d("cbmp"))
    shutil_copy(cube, out("proj-cubemap-plain.mp4"))

    # Stereo: left eye red, right eye blue, each with a white bar so eye selection is visible.
    sbs_full = os.path.join(tmp, "sbs.mp4")
    eyes = ("color=c=red:s=640x360:r=10:d=1,drawbox=x=40:y=40:w=80:h=80:color=white:t=fill[l];"
            "color=c=blue:s=640x360:r=10:d=1,drawbox=x=520:y=240:w=80:h=80:color=white:t=fill[r];")
    run(["-filter_complex", eyes + "[l][r]hstack[o]", "-map", "[o]", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-an", sbs_full])
    tb_full = os.path.join(tmp, "tb.mp4")
    run(["-filter_complex", eyes + "[l][r]vstack[o]", "-map", "[o]", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-an", tb_full])
    # Half-width side by side: each eye squeezed to half its width (1280x360 -> 640x360).
    sbs_half = os.path.join(tmp, "sbs-half.mp4")
    run(["-i", sbs_full, "-vf", "scale=640:360", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-an", sbs_half])
    inject_into_sample_entry(sbs_full, out("stereo-sbs-full-st3d.mp4"), extra_entry_boxes=st3d(2))
    inject_into_sample_entry(sbs_half, out("stereo-sbs-half-st3d.mp4"), extra_entry_boxes=st3d(2))
    inject_into_sample_entry(tb_full, out("stereo-tb-full-st3d.mp4"), extra_entry_boxes=st3d(1))
    shutil_copy(sbs_full, out("stereo-sbs-untagged.mp4"))
    run(["-i", sbs_full, "-c", "copy", "-metadata:s:v:0", "stereo_mode=left_right", out("stereo-sbs-full.mkv")])
    run(["-i", tb_full, "-c", "copy", "-metadata:s:v:0", "stereo_mode=bottom_top", out("stereo-tb-righteyefirst.mkv")])
    mkv360 = os.path.join(tmp, "eq.mkv")
    run(["-i", base, "-c", "copy", mkv360])
    mkv_add_projection(mkv360, out("proj-equirect360.mkv"), 1)
    # Matroska 360 + stereo top and bottom (a 1:1 frame).
    tb_eq = os.path.join(tmp, "tb-eq.mp4")
    encode(["-i", eq], tb_eq, vf="split[a][b];[a][b]vstack,scale=512:512")
    run(["-i", tb_eq, "-c", "copy", "-metadata:s:v:0", "stereo_mode=top_bottom", os.path.join(tmp, "tb-eq.mkv")])
    mkv_add_projection(os.path.join(tmp, "tb-eq.mkv"), out("proj-equirect360-tb.mkv"), 1)

    # HDR: the same sphere as 10-bit PQ and HLG (tagged BT.2020), tagged as 360 degrees.
    for name, trc in (("pq", "smpte2084"), ("hlg", "arib-std-b67")):
        hdr = os.path.join(tmp, "hdr-%s.mp4" % name)
        args = ["-loop", "1", "-framerate", "10", "-i", eq, "-t", "1", "-vf", "scale=out_color_matrix=bt2020nc:out_range=tv,format=yuv420p10le", "-c:v", "libx265", "-preset", "veryfast",
                "-x265-params", "colorprim=bt2020:transfer=%s:colormatrix=bt2020nc:range=limited:log-level=error" % trc, "-tag:v", "hvc1", "-an", hdr]
        run(args)
        inject_into_sample_entry(hdr, out("proj-equirect360-%s.mp4" % name), extra_entry_boxes=sv3d("equi"))
    print("fixtures written to", OUT)


def shutil_copy(a, b):
    with open(a, "rb") as f, open(b, "wb") as g:
        g.write(f.read())


def make_bench(directory):
    """Large equirectangular clips for Tools/--projection-bench: 4K, 5.7K and 8K at 30 and 60 fps (HEVC, hardware encoded)."""
    os.makedirs(directory, exist_ok=True)
    eq = os.path.join(directory, "eq.ppm")
    write_ppm(eq, 1024, 512)
    for name, w, h in (("4k", 3840, 1920), ("5k7", 5760, 2880), ("8k", 8192, 4096)):
        for fps in (30, 60):
            dst = os.path.join(directory, "bench-%s-%d.mp4" % (name, fps))
            run(["-loop", "1", "-framerate", str(fps), "-i", eq, "-t", "4", "-vf", "scale=%d:%d:flags=bicubic,noise=alls=6:allf=t,format=yuv420p" % (w, h),
                 "-c:v", "hevc_videotoolbox", "-b:v", "60M" if name != "8k" else "100M", "-tag:v", "hvc1", "-an", dst])
            print("wrote", dst)


if __name__ == "__main__":
    if "--bench" in sys.argv:
        make_bench(sys.argv[sys.argv.index("--bench") + 1])
    else:
        make_all()
