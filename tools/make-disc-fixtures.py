#!/usr/bin/env python3
"""Builds small unencrypted disc fixtures into Fixtures/disc/ (generated here, no real disc involved):

  dvd-basic/VIDEO_TS/        one DVD-Video title set: IFO/BUP files written byte by byte, a VOB made by ffmpeg with its
                             navigation packs filled in (ffmpeg writes them empty), 3 chapters, 2 AC-3 tracks
                             (English, German), one subpicture track (palette from the IFO), a 16:9 picture
  dvd-basic.iso              the same disc as a UDF image (hdiutil makehybrid writes the image; nothing is mounted)
  bluray-basic/BDMV/         a Blu-ray folder: index.bdmv, MovieObject.bdmv, PLAYLIST/00000.mpls (the feature, 2 clips,
                             3 chapters), 00001.mpls (a short extra), CLIPINF/*.clpi with entry point maps, STREAM/*.m2ts
  bluray-basic.iso           the same as an image
  dvd-protected/VIDEO_TS/    a DVD whose VOB sectors carry the scrambling bits (no real encryption, only the flag)

    tools/make-disc-fixtures.py [--force] [--only dvd|bluray|protected]

Only ffmpeg, python3 and hdiutil are used. Nothing is downloaded and no authoring tool is needed.
"""
import os, shutil, struct, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "Fixtures", "disc")
FFMPEG = os.environ.get("FFMPEG", "/opt/homebrew/bin/ffmpeg")
SECTOR = 2048
SUB_FIXTURE = os.path.join(ROOT, "Fixtures", "bitmap-dvdsub.mkv")


def run(*args):
    r = subprocess.run(args, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    if r.returncode != 0:
        sys.exit("command failed: %s\n%s" % (" ".join(args[:6]), r.stderr[-1500:]))


def bcd(n):
    return ((n // 10) << 4) | (n % 10)


def dvd_time(seconds, fps_flag=0xC0, fps=29.97):
    """4-byte dvd_time_t: BCD hour, minute, second, frames with the frame rate in the top two bits."""
    total = max(0.0, seconds)
    h = int(total // 3600); m = int(total // 60) % 60; s = int(total) % 60
    f = min(int((total - int(total)) * fps), 29)
    return bytes([bcd(h), bcd(m), bcd(s), fps_flag | bcd(f)])


def sector_pad(data, sectors=None):
    n = (len(data) + SECTOR - 1) // SECTOR
    if sectors:
        n = max(n, sectors)
    return data + b"\0" * (n * SECTOR - len(data))


# MARK: - VOB handling -------------------------------------------------------------------------------------------------

def parse_scr(sector):
    b = sector[4:10]
    return ((b[0] >> 3) & 7) << 30 | (b[0] & 3) << 28 | b[1] << 20 | (b[2] >> 3) << 15 | (b[2] & 3) << 13 | b[3] << 5 | b[4] >> 3


def parse_pts(b):
    return ((b[0] >> 1) & 7) << 30 | b[1] << 22 | (b[2] >> 1) << 15 | b[3] << 7 | b[4] >> 1


def video_pts_in(sector):
    """PTS of the first video PES packet of a sector that carries one, else None."""
    stuffing = sector[13] & 7
    pos = 14 + stuffing
    while pos + 9 < SECTOR:
        if sector[pos:pos + 3] == b"\0\0\1":
            sid = sector[pos + 3]
            length = struct.unpack(">H", sector[pos + 4:pos + 6])[0]
            if sid == 0xE0 and sector[pos + 7] & 0x80:
                return parse_pts(sector[pos + 9:pos + 14])
            if sid in (0xBB, 0xBF, 0xBD, 0xC0, 0xBE):
                pos += 6 + length
                continue
        pos += 1
        if pos > 80:
            break
    return None


def first_ref_end(vobu_sectors):
    """Index (within the VOBU) of the sector where the picture after the first one begins: the end of the first reference frame."""
    seen_first = False
    for i, s in enumerate(vobu_sectors):
        if i == 0:
            continue
        payload = s[14:]
        idx = payload.find(b"\0\0\1\0")
        while idx >= 0:
            if seen_first:
                return max(1, i - 1) if idx < 40 else i
            seen_first = True
            idx = payload.find(b"\0\0\1\0", idx + 4)
    return len(vobu_sectors) - 1


def fill_navigation(vob, chapter_vobus):
    """Writes valid PCI and DSI into every navigation pack. Returns (vobus, new_bytes) where each vobu is a dict."""
    sectors = [bytearray(vob[i:i + SECTOR]) for i in range(0, len(vob), SECTOR)]
    starts = [i for i, s in enumerate(sectors) if s[38:42] == b"\0\0\1\xbf" and s[1024:1028] == b"\0\0\1\xbf"]
    assert starts, "no navigation packs found"
    # VOBU boundaries and first video PTS of each
    vobus = []
    for n, st in enumerate(starts):
        end = starts[n + 1] if n + 1 < len(starts) else len(sectors)
        pts = None
        for s in sectors[st:end]:
            pts = video_pts_in(bytes(s))
            if pts is not None:
                break
        vobus.append({"start": st, "end": end - 1, "pts": pts})
    for n, v in enumerate(vobus):
        if v["pts"] is None:
            v["pts"] = vobus[n - 1]["pts"] + 15 * 3003 if n else 0
    base = vobus[0]["pts"]
    for n, v in enumerate(vobus):
        v["e_pts"] = vobus[n + 1]["pts"] if n + 1 < len(vobus) else v["pts"] + 15 * 3003
    # cells: chapter_vobus is the list of first-VOBU indices of each cell
    cell_of = []
    bounds = list(chapter_vobus) + [len(vobus)]
    for c in range(len(chapter_vobus)):
        cell_of += [c] * (bounds[c + 1] - bounds[c])
    for n, v in enumerate(vobus):
        c = cell_of[n]
        first = bounds[c]
        v["cell"] = c
        v["elapsed"] = (v["pts"] - vobus[first]["pts"]) / 90000.0
        v["elapsed_end"] = (v["e_pts"] - vobus[first]["pts"]) / 90000.0
        v["last_in_cell"] = (n + 1 == bounds[c + 1])
        v["first_in_cell"] = (n == first)
    for n, v in enumerate(vobus):
        s = sectors[v["start"]]
        scr = parse_scr(bytes(s)) & 0xFFFFFFFF
        lbn = v["start"]
        ea = v["end"] - v["start"]
        ref1 = first_ref_end(sectors[v["start"]:v["end"] + 1])
        # PCI body starts at byte 45
        pci = bytearray(979)
        struct.pack_into(">I", pci, 0, lbn)                     # nv_pck_lbn
        struct.pack_into(">H", pci, 4, 0)                       # vobu_cat
        struct.pack_into(">I", pci, 8, 0)                       # uop control
        struct.pack_into(">III", pci, 12, v["pts"] & 0xFFFFFFFF, v["e_pts"] & 0xFFFFFFFF, 0)
        pci[24:28] = dvd_time(v["elapsed_end"])
        s[45:45 + 979] = pci
        # DSI body starts at byte 1031
        dsi = bytearray(1017)
        struct.pack_into(">IIIIII", dsi, 0, scr, lbn, ea, ref1, min(ea, ref1 + 2), min(ea, ref1 + 4))
        struct.pack_into(">H", dsi, 24, 1)                      # vob id
        dsi[27] = v["cell"] + 1                                 # cell id
        dsi[28:32] = dvd_time(v["elapsed"])
        # vobu_sri at 32 + 148 + 54 = 234
        sri = 234
        NONE = 0x3FFFFFFF
        nxt = vobus[n + 1]["start"] - v["start"] if n + 1 < len(vobus) and not v["last_in_cell"] else None
        prv = v["start"] - vobus[n - 1]["start"] if n > 0 and not v["first_in_cell"] else None
        struct.pack_into(">I", dsi, sri, (0x80000000 | nxt) if nxt else NONE)       # next_video
        for k in range(19):
            struct.pack_into(">I", dsi, sri + 4 + 4 * k, NONE)                      # forward by time: none
        struct.pack_into(">I", dsi, sri + 80, (0x80000000 | nxt) if nxt else NONE)  # next_vobu
        struct.pack_into(">I", dsi, sri + 84, (0x80000000 | prv) if prv else NONE)  # prev_vobu
        for k in range(19):
            struct.pack_into(">I", dsi, sri + 88 + 4 * k, NONE)
        struct.pack_into(">I", dsi, sri + 164, (0x80000000 | prv) if prv else NONE)  # prev_video
        s[1031:1031 + 1017] = dsi
    return vobus, b"".join(bytes(s) for s in sectors), bounds


# MARK: - IFO writers ---------------------------------------------------------------------------------------------------

def audio_attr(lang, channels=2):
    # AC-3 (format 0), no multichannel extension, language present (type 1), 48 kHz, 16 bit; channels - 1 in the low bits.
    b = bytearray(8)
    b[0] = (0 << 5) | (0 << 4) | (1 << 2)   # MSB-first fields: audio_format(3) multichannel(1) lang_type(2) application(2)
    b[0] = 0x04
    b[1] = (channels - 1) & 7
    b[2:4] = lang.encode()
    b[5] = 1   # code extension: normal
    return bytes(b)


def subp_attr(lang):
    b = bytearray(6)
    b[0] = 0x01      # code_mode 0 (RLE), type 1 (language present)
    b[2:4] = lang.encode()
    b[5] = 1
    return bytes(b)


def video_attr(wide=True):
    # MPEG-2, NTSC, 16:9 (3) or 4:3 (0), permitted display format 0; 720x480
    return bytes([(1 << 6) | (0 << 4) | ((3 if wide else 0) << 2), 0x00])


def make_pgc(palette, cells, programs, total_time, audio_streams, subp_streams, pre=None, post=None):
    """cells: list of dict(first, last_vobu, last, time) ; programs: list of entry cell numbers (1-based)."""
    pre = pre or []
    post = post or []
    cmd = b""
    if pre or post:
        cmd = struct.pack(">HHHH", len(pre), len(post), 0, 7 + 8 * (len(pre) + len(post))) + b"".join(pre + post)
    n_cells = len(cells)
    head = bytearray(236)
    head[2] = len(programs)
    head[3] = n_cells
    head[4:8] = dvd_time(total_time)
    for i in range(8):
        struct.pack_into(">H", head, 12 + 2 * i, (0x8000 | (i << 8)) if i < audio_streams else 0)
    for i in range(32):
        struct.pack_into(">I", head, 28 + 4 * i, (0x80000000 | i) if i < subp_streams else 0)
    for i, yuv in enumerate(palette):
        struct.pack_into(">I", head, 164 + 4 * i, yuv)
    offset = 236
    if cmd:
        struct.pack_into(">H", head, 228, offset); offset += len(cmd)
    pmap = bytes(programs)
    pmap += b"\0" * ((-len(pmap)) % 2)
    if n_cells:
        struct.pack_into(">H", head, 230, offset); offset += len(pmap)
        struct.pack_into(">H", head, 232, offset); offset += 24 * n_cells
        struct.pack_into(">H", head, 234, offset); offset += 4 * n_cells
    body = bytes(head) + cmd
    if n_cells:
        body += pmap
        for c in cells:
            body += bytes([0, 0, c.get("still", 0), 0]) + c["time"] + struct.pack(">IIII", c["first"], 0, c["last_vobu"], c["last"])
        for i in range(n_cells):
            body += struct.pack(">HBB", 1, 0, i + 1)
    return body


def rgb_to_yuv_word(r, g, b):
    y = int(0.299 * r + 0.587 * g + 0.114 * b)
    cb = int(128 + (-0.168736 * r - 0.331264 * g + 0.5 * b))
    cr = int(128 + (0.5 * r - 0.418688 * g - 0.081312 * b))
    clamp = lambda v: max(16, min(240, v))
    return (clamp(y) << 16) | (clamp(cr) << 8) | clamp(cb)


def build_vts_ifo(vobus, bounds, vob_sectors, vtsi_title, seconds_total, palette, audio_langs, subp_langs, chapters, two_titles=False, menu=None,
                  title_end=None):
    n = len(vobus)
    cells = []
    for c in range(len(bounds) - 1):
        a, b = bounds[c], bounds[c + 1] - 1
        t = (vobus[b]["e_pts"] - vobus[a]["pts"]) / 90000.0
        cells.append({"first": vobus[a]["start"], "last_vobu": vobus[b]["start"], "last": vobus[b]["end"], "time": dvd_time(t)})
    programs = list(range(1, len(cells) + 1))
    if two_titles:
        # title 1 = cells 1-2 (programs 1, 2), title 2 = cell 3 (program 1)
        t1 = sum(float(0) for _ in [0]) + (vobus[bounds[2] - 1]["e_pts"] - vobus[bounds[0]]["pts"]) / 90000.0
        t2 = (vobus[bounds[3] - 1]["e_pts"] - vobus[bounds[2]]["pts"]) / 90000.0
        cells[2]['still'] = 2          # title 2 holds its last picture for two seconds
        pgc1 = make_pgc(palette, cells[:2], [1, 2], t1, len(audio_langs), len(subp_langs), post=title_end)
        pgc2 = bytearray(make_pgc(palette, cells[2:], [1], t2, len(audio_langs), len(subp_langs)))
        # the cell position table of the second chain names cell id 3
        pgc2[-1] = 3
        pgc2 = bytes(pgc2)
        ptt = struct.pack(">HHI", 2, 0, 0) + struct.pack(">II", 16, 24)
        ptt += struct.pack(">HH", 1, 1) + struct.pack(">HH", 1, 2) + struct.pack(">HH", 2, 1)
        ptt = ptt[:4] + struct.pack(">I", len(ptt) - 1) + ptt[8:]
        pgcit = struct.pack(">HHI", 2, 0, 0) + bytes([0x81, 0, 0, 0]) + struct.pack(">I", 24) + bytes([0x82, 0, 0, 0]) + struct.pack(">I", 24 + len(pgc1)) + pgc1 + pgc2
        pgcit = pgcit[:4] + struct.pack(">I", len(pgcit) - 1) + pgcit[8:]
    else:
        pgc = make_pgc(palette, cells, programs, seconds_total, len(audio_langs), len(subp_langs))
        # PTT_SRPT: one title, `chapters` entries (pgc 1, program k)
        ptt = struct.pack(">HHI", 1, 0, 0) + struct.pack(">I", 12)
        ptt += b"".join(struct.pack(">HH", 1, k + 1) for k in range(len(programs)))
        ptt = ptt[:4] + struct.pack(">I", len(ptt) - 1) + ptt[8:]
        # PGCIT: one PGC; entry PGC of title 1
        pgcit = struct.pack(">HHI", 1, 0, 0) + bytes([0x81, 0, 0, 0]) + struct.pack(">I", 16) + pgc
        pgcit = pgcit[:4] + struct.pack(">I", len(pgcit) - 1) + pgcit[8:]
    # TMAPT: one time map (1 second units), one 32-bit entry per second (sector of the VOBU starting at or before it)
    entries = []
    t0 = vobus[0]["pts"]
    sec = 0
    while sec <= int(seconds_total):
        target = t0 + sec * 90000
        idx = 0
        for i, v in enumerate(vobus):
            if v["pts"] <= target:
                idx = i
        entries.append(vobus[idx]["start"])
        sec += 1
    tmap = struct.pack(">BBH", 1, 0, len(entries)) + b"".join(struct.pack(">I", 0x80000000 | e) for e in entries)
    tmapt = struct.pack(">HHI", 1, 0, 0) + struct.pack(">I", 12) + tmap
    tmapt = tmapt[:4] + struct.pack(">I", len(tmapt) - 1) + tmapt[8:]
    # C_ADT: one entry per cell (vob 1)
    cadt = struct.pack(">HHI", 1, 0, 0) + b"".join(
        struct.pack(">HBBII", 1, i + 1, 0, cells[i]["first"], cells[i]["last"]) for i in range(len(cells)))
    cadt = cadt[:4] + struct.pack(">I", len(cadt) - 1) + cadt[8:]
    # VOBU_ADMAP
    admap = struct.pack(">I", 4 * n + 3) + b"".join(struct.pack(">I", v["start"]) for v in vobus)

    tables = [("ptt", ptt), ("pgcit", pgcit), ("tmapt", tmapt), ("cadt", cadt), ("admap", admap)]
    if menu:
        tables += [("m_ut", menu[0]), ("m_cadt", menu[1]), ("m_admap", menu[2])]
    pos = 1
    where = {}
    blobs = b""
    for name, data in tables:
        where[name] = pos
        padded = sector_pad(data)
        blobs += padded
        pos += len(padded) // SECTOR
    ifo_sectors = pos
    mat = bytearray(SECTOR)
    mat[0:12] = b"DVDVIDEO-VTS"
    menu_sectors = menu[3] if menu else 0
    struct.pack_into(">I", mat, 12, ifo_sectors * 2 + menu_sectors + vob_sectors - 1)     # vts_last_sector
    struct.pack_into(">I", mat, 28, ifo_sectors - 1)                       # vtsi_last_sector
    mat[33] = 0x11                                                         # DVD-Video 1.1
    struct.pack_into(">I", mat, 34, 0)                                     # category
    struct.pack_into(">I", mat, 128, ifo_sectors * SECTOR - 1)             # vtsi_last_byte
    struct.pack_into(">I", mat, 196, ifo_sectors + menu_sectors)           # vtstt_vobs
    if menu:
        struct.pack_into(">I", mat, 192, ifo_sectors)                      # vtsm_vobs
        struct.pack_into(">I", mat, 208, where["m_ut"])
        struct.pack_into(">I", mat, 216, where["m_cadt"])
        struct.pack_into(">I", mat, 220, where["m_admap"])
    struct.pack_into(">I", mat, 200, where["ptt"])
    struct.pack_into(">I", mat, 204, where["pgcit"])
    struct.pack_into(">I", mat, 212, where["tmapt"])
    struct.pack_into(">I", mat, 224, where["cadt"])
    struct.pack_into(">I", mat, 228, where["admap"])
    mat[256:258] = video_attr()
    mat[512:514] = video_attr()
    mat[515] = len(audio_langs)
    for i, lang in enumerate(audio_langs):
        mat[516 + 8 * i:524 + 8 * i] = audio_attr(lang)
    mat[597] = len(subp_langs)
    for i, lang in enumerate(subp_langs):
        mat[598 + 6 * i:604 + 6 * i] = subp_attr(lang)
    ifo = bytes(mat) + blobs
    return ifo, ifo_sectors, bytes(mat[256:790])


def build_vmg_ifo(vts_sectors_total, vts_ifo_sectors, chapters, seconds_total, palette, vts_attr_block, region_mask=0):
    # first-play PGC: one pre-command, "JumpTT 1"
    fp = make_pgc(palette, [], [], 0, 0, 0, pre=[bytes([0x30, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00])])
    tt = struct.pack(">HHI", 1, 0, 0) + struct.pack(">BBHHBBI", 0x03, 1, chapters, 0, 1, 1, 0)
    tt = tt[:4] + struct.pack(">I", len(tt) - 1) + tt[8:]
    atrt_attr = struct.pack(">II", 4 + 4 + 534 - 4, 0) + vts_attr_block   # last_byte, vts_cat, then the attribute block
    atrt_attr = struct.pack(">I", len(atrt_attr) - 1) + atrt_attr[4:]
    atrt = struct.pack(">HHI", 1, 0, 0) + struct.pack(">I", 12) + atrt_attr
    atrt = atrt[:4] + struct.pack(">I", len(atrt) - 1) + atrt[8:]
    where = {"tt": 1, "atrt": 2}
    ifo_sectors = 3 + (len(atrt) - 1) // SECTOR
    mat = bytearray(SECTOR)
    mat[0:12] = b"DVDVIDEO-VMG"
    struct.pack_into(">I", mat, 12, ifo_sectors * 2 - 1)
    struct.pack_into(">I", mat, 28, ifo_sectors - 1)
    mat[33] = 0x11
    struct.pack_into(">I", mat, 34, region_mask << 16)
    struct.pack_into(">HHB", mat, 38, 1, 1, 1)
    struct.pack_into(">H", mat, 62, 1)
    mat[64:64 + 32] = b"REEL TEST".ljust(32, b" ")
    struct.pack_into(">I", mat, 128, ifo_sectors * SECTOR - 1)
    fp_offset = 0x400
    struct.pack_into(">I", mat, 132, fp_offset)
    struct.pack_into(">I", mat, 196, where["tt"])
    struct.pack_into(">I", mat, 208, where["atrt"])
    mat[256:258] = video_attr()
    mat[fp_offset:fp_offset + len(fp)] = fp
    ifo = bytes(mat) + sector_pad(tt) + sector_pad(atrt)
    return ifo


def title_vob_start_sector():
    return 0


def write_dvd(dest_root, work, protected=False, seconds=12, subtitle_offset=0):
    video_ts = os.path.join(dest_root, "VIDEO_TS")
    os.makedirs(video_ts, exist_ok=True)
    vob_src = os.path.join(work, "core.vob")
    # video 720x480 29.97, closed GOPs of 15 frames; two stereo AC-3 tracks; the bitmap subtitle fixture muxed as the subpicture track
    run(FFMPEG, "-hide_banner", "-loglevel", "error", "-y",
        "-f", "lavfi", "-i", "testsrc2=size=720x480:rate=30000/1001,format=yuv420p",
        "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
        "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000",
        "-itsoffset", str(subtitle_offset), "-i", SUB_FIXTURE,
        "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:s",
        "-t", str(seconds), "-target", "ntsc-dvd", "-aspect", "16:9", "-b:v", "1500k", "-maxrate", "2500k", "-bufsize", "1835008",
        "-g", "15", "-sc_threshold", "1000000000", "-flags", "+cgop", "-bf", "2", "-ac", "2", "-c:a", "ac3", "-b:a", "192k", "-c:s", "copy",
        "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=deu", vob_src)
    vob = open(vob_src, "rb").read()
    vob += b"\0" * ((-len(vob)) % SECTOR)
    n_vobu_guess = sum(1 for i in range(0, len(vob), SECTOR) if vob[i + 38:i + 42] == b"\0\0\1\xbf")
    chapters = 3
    per = max(1, n_vobu_guess // chapters)
    chapter_vobus = [i * per for i in range(chapters)]
    vobus, vob, bounds = fill_navigation(vob, chapter_vobus)
    if protected:
        # Set the scrambling-control bits of every data sector's PES header (the navigation packs stay clear, as on real discs).
        b = bytearray(vob)
        for i in range(0, len(b), SECTOR):
            if b[i + 38:i + 42] == b"\0\0\1\xbf":
                continue
            b[i + 0x14] |= 0x30
        vob = bytes(b)
    vob_sectors = len(vob) // SECTOR
    total = (vobus[-1]["e_pts"] - vobus[0]["pts"]) / 90000.0
    blue = rgb_to_yuv_word
    palette = [blue(0, 0, 0), blue(255, 255, 255), blue(255, 220, 0), blue(40, 40, 40)] + [blue(0, 0, 0)] * 12
    vts, vts_sectors, attr_block = build_vts_ifo(vobus, bounds, vob_sectors, "", total, palette, ["en", "de"], ["en"], chapters)
    vmg = build_vmg_ifo(vts_sectors * 2 + vob_sectors, vts_sectors, chapters, total, palette, attr_block)
    for name, data in (("VIDEO_TS.IFO", vmg), ("VIDEO_TS.BUP", vmg), ("VTS_01_0.IFO", vts), ("VTS_01_0.BUP", vts), ("VTS_01_1.VOB", vob)):
        with open(os.path.join(video_ts, name), "wb") as f:
            f.write(data)
    return total



# MARK: - Menu disc ------------------------------------------------------------------------------------------------------

BUTTONS = [  # (x0, y0, x1, y1, command)  in the 720 x 480 picture; the title menu
    (100, 180, 340, 260, None),    # JumpTT 1 (filled below)
    (380, 180, 620, 260, None),    # JumpTT 2
    (240, 300, 480, 360, None),    # LinkPGCN 2: a sub menu
]
ROOT_BUTTONS = [(160, 200, 560, 280, None)]   # the root menu (title set menu): one button, JumpTT 2


def jump_tt(n):
    return bytes([0x30, 0x02, 0x00, 0x00, 0x00, n, 0x00, 0x00])


def link_pgcn(n):
    return bytes([0x20, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, n])


TITLE_MENU_BUTTONS = [(100, 180, 340, 260, jump_tt(1)), (380, 180, 620, 260, jump_tt(2)), (240, 300, 480, 360, link_pgcn(2))]
ROOT_MENU_BUTTONS = [(160, 200, 560, 280, jump_tt(2))]


def add_highlights(menu_vob, buttons):
    """Writes the button information (rectangles side by side, each with its command) into every navigation pack of a menu VOB."""
    sectors = [bytearray(menu_vob[i:i + SECTOR]) for i in range(0, len(menu_vob), SECTOR)]
    for sec in sectors:
        if not (sec[38:42] == b"\0\0\1\xbf" and sec[1024:1028] == b"\0\0\1\xbf"):
            continue
        hli = bytearray(694)
        struct.pack_into(">HIII", hli, 0, 1, 0, 0xFFFFFFFF, 0xFFFFFFFF)   # hli_ss=1 (all new), start, end (until the end), select end
        hli[14] = 0x10                         # one button group
        hli[16] = 0                            # btn_ofn
        hli[17] = len(buttons)                 # btn_ns
        hli[18] = len(buttons)                 # nsl_btn_ns
        hli[20] = 1                            # fosl_btnn: first button selected
        # button colors [group][select, action]: color indices 3,2,1,0 and alphas f,f,0,0
        struct.pack_into(">IIIIII", hli, 22, 0x3210FF00, 0x1230FF00, 0, 0, 0, 0)
        n = len(buttons)
        for i, (x0, y0, x1, y1, command) in enumerate(buttons):
            word1 = (1 << 22) | (x0 << 12) | x1            # btn_coln 1, x_start, zero, x_end
            word2 = (0 << 22) | (y0 << 12) | y1
            entry = bytearray(18)
            entry[0:3] = word1.to_bytes(3, "big")
            entry[3:6] = word2.to_bytes(3, "big")
            # neighbors by order: left/up = previous, right/down = next (1-based button numbers)
            entry[6] = max(1, i); entry[7] = min(n, i + 2); entry[8] = max(1, i); entry[9] = min(n, i + 2)
            entry[10:18] = command
            hli[46 + 18 * i:46 + 18 * (i + 1)] = entry
        sec[141:141 + 694] = hli
    return b"".join(bytes(x) for x in sectors)


def menu_cell(vobus):
    a, b = 0, len(vobus) - 1
    t = (vobus[b]["e_pts"] - vobus[a]["pts"]) / 90000.0
    return {"first": vobus[a]["start"], "last_vobu": vobus[b]["start"], "last": vobus[b]["end"], "time": dvd_time(t)}, t


def menu_tables(vobus, pgcs, entry_ids):
    """PGCI unit table (one language 'en'), cell address table and VOBU map for a menu VOB. pgcs: list of PGC byte strings."""
    srp = b"".join(bytes([e, 0, 0, 0]) + struct.pack(">I", 8 * len(pgcs) + 8 + sum(len(p) for p in pgcs[:i])) for i, (e, ) in enumerate((x,) for x in entry_ids))
    pgcit = struct.pack(">HHI", len(pgcs), 0, 0) + srp + b"".join(pgcs)
    pgcit = pgcit[:4] + struct.pack(">I", len(pgcit) - 1) + pgcit[8:]
    ut = struct.pack(">HHI", 1, 0, 0) + struct.pack(">HBBI", 0x656E, 0, 0x80, 16) + pgcit
    ut = ut[:4] + struct.pack(">I", len(ut) - 1) + ut[8:]
    cell, _ = menu_cell(vobus)
    cadt = struct.pack(">HHI", 1, 0, 0) + struct.pack(">HBBII", 1, 1, 0, cell["first"], cell["last"])
    cadt = cadt[:4] + struct.pack(">I", len(cadt) - 1) + cadt[8:]
    admap = struct.pack(">I", 4 * len(vobus) + 3) + b"".join(struct.pack(">I", v["start"]) for v in vobus)
    return ut, cadt, admap


def build_menu_vmg(menu_vobus, menu_vob_sectors, titles, palette, vts_attr_block):
    """VIDEO_TS.IFO of a disc that starts at the title menu: first-play JumpSS to the VMGM title menu, two menu PGCs (the title menu
    with three buttons and a sub menu whose "go up" is the title menu), two titles in one title set."""
    cell, t = menu_cell(menu_vobus)
    pgc1 = bytearray(make_pgc(palette, [cell], [1], t, 1, 0)); pgc1[163] = 0xFF           # still until a button is pressed
    pgc2 = bytearray(make_pgc(palette, [cell], [1], t + 5, 1, 0)); pgc2[163] = 0xFF       # a different length, so the two can be told apart
    struct.pack_into(">H", pgc2, 160, 1)                                                  # goup_pgc_nr = 1 (the title menu)
    ut, cadt, admap = menu_tables(menu_vobus, [bytes(pgc1), bytes(pgc2)], [0x82, 0x00])
    fp = make_pgc(palette, [], [], 0, 0, 0, pre=[bytes([0x30, 0x06, 0x00, 0x00, 0x00, 0x42, 0x00, 0x00])])
    tt = struct.pack(">HHI", len(titles), 0, 0)
    for k, (chapters, _) in enumerate(titles):
        tt += struct.pack(">BBHHBBI", 0x03, 1, chapters, 0, 1, k + 1, 0)
    tt = tt[:4] + struct.pack(">I", len(tt) - 1) + tt[8:]
    atrt_attr = struct.pack(">II", 4 + 4 + 534 - 4, 0) + vts_attr_block
    atrt_attr = struct.pack(">I", len(atrt_attr) - 1) + atrt_attr[4:]
    atrt = struct.pack(">HHI", 1, 0, 0) + struct.pack(">I", 12) + atrt_attr
    atrt = atrt[:4] + struct.pack(">I", len(atrt) - 1) + atrt[8:]
    blobs = [("tt", tt), ("atrt", atrt), ("ut", ut), ("cadt", cadt), ("admap", admap)]
    where, pos, data = {}, 1, b""
    for name, blob in blobs:
        where[name] = pos
        padded = sector_pad(blob)
        data += padded
        pos += len(padded) // SECTOR
    ifo_sectors = pos
    mat = bytearray(SECTOR)
    mat[0:12] = b"DVDVIDEO-VMG"
    struct.pack_into(">I", mat, 12, ifo_sectors * 2 + menu_vob_sectors - 1)
    struct.pack_into(">I", mat, 28, ifo_sectors - 1)
    mat[33] = 0x11
    struct.pack_into(">HHB", mat, 38, 1, 1, 1)
    struct.pack_into(">H", mat, 62, 1)
    mat[64:64 + 32] = b"REEL TEST MENU".ljust(32, b" ")
    struct.pack_into(">I", mat, 128, ifo_sectors * SECTOR - 1)
    struct.pack_into(">I", mat, 132, 0x400)
    struct.pack_into(">I", mat, 192, ifo_sectors)           # vmgm_vobs
    struct.pack_into(">I", mat, 196, where["tt"])
    struct.pack_into(">I", mat, 200, where["ut"])
    struct.pack_into(">I", mat, 208, where["atrt"])
    struct.pack_into(">I", mat, 216, where["cadt"])
    struct.pack_into(">I", mat, 220, where["admap"])
    mat[256:258] = video_attr()
    mat[258:260] = struct.pack(">H", 1)                    # one menu audio stream
    mat[260:268] = audio_attr("en")
    mat[0x400:0x400 + len(fp)] = fp
    return bytes(mat) + data


def call_title_menu():
    return bytes([0x30, 0x08, 0x00, 0x00, 0x00, 0x42, 0x00, 0x00])     # CallSS: the VMGM title menu


def write_dvd_menu(dest_root, work, title_end=None):
    """A DVD that starts at a title menu: three buttons ("Title 1", "Title 2", "Sub menu"); a root menu in the title set (one button);
    title 1 is cells 1-2 of the movie, title 2 is cell 3 (which holds its last picture for two seconds)."""
    video_ts = os.path.join(dest_root, "VIDEO_TS")
    os.makedirs(video_ts, exist_ok=True)
    movie_src = os.path.join(work, "menu-movie.vob")
    menu_src = os.path.join(work, "menu-menu.vob")
    common = ["-target", "ntsc-dvd", "-aspect", "16:9", "-b:v", "1500k", "-maxrate", "2500k", "-bufsize", "1835008", "-g", "15",
              "-sc_threshold", "1000000000", "-flags", "+cgop", "-bf", "2", "-ac", "2", "-c:a", "ac3", "-b:a", "192k"]
    run(FFMPEG, "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=720x480:rate=30000/1001,format=yuv420p",
        "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-map", "0:v", "-map", "1:a", "-t", "9", *common, movie_src)
    run(FFMPEG, "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "smptebars=size=720x480:rate=30000/1001,format=yuv420p",
        "-f", "lavfi", "-i", "sine=frequency=1000:sample_rate=48000", "-map", "0:v", "-map", "1:a", "-t", "2", *common, menu_src)
    movie = open(movie_src, "rb").read(); movie += b"\0" * ((-len(movie)) % SECTOR)
    menu = open(menu_src, "rb").read(); menu += b"\0" * ((-len(menu)) % SECTOR)
    n_movie = sum(1 for i in range(0, len(movie), SECTOR) if movie[i + 38:i + 42] == b"\0\0\1\xbf")
    per = n_movie // 3
    vobus, movie, bounds = fill_navigation(movie, [0, per, 2 * per])
    menu_vobus, menu, _ = fill_navigation(menu, [0])
    vmg_menu = add_highlights(menu, TITLE_MENU_BUTTONS)
    vts_menu = add_highlights(menu, ROOT_MENU_BUTTONS)
    palette = [rgb_to_yuv_word(0, 0, 0), rgb_to_yuv_word(255, 255, 255), rgb_to_yuv_word(255, 220, 0), rgb_to_yuv_word(40, 40, 40)] + [rgb_to_yuv_word(0, 0, 0)] * 12
    total = (vobus[-1]["e_pts"] - vobus[0]["pts"]) / 90000.0
    cell, t = menu_cell(menu_vobus)
    root_pgc = bytearray(make_pgc(palette, [cell], [1], t, 1, 0)); root_pgc[163] = 0xFF
    ut, cadt, admap = menu_tables(menu_vobus, [bytes(root_pgc)], [0x83])
    vts, vts_sectors, attr_block = build_vts_ifo(vobus, bounds, len(movie) // SECTOR, "", total, palette, ["en"], [], 3, two_titles=True,
                                                 menu=(ut, cadt, admap, len(vts_menu) // SECTOR), title_end=title_end)
    vmg = build_menu_vmg(menu_vobus, len(vmg_menu) // SECTOR, [(2, 0), (1, 0)], palette, attr_block)
    for name, data in (("VIDEO_TS.IFO", vmg), ("VIDEO_TS.BUP", vmg), ("VIDEO_TS.VOB", vmg_menu), ("VTS_01_0.IFO", vts), ("VTS_01_0.BUP", vts),
                       ("VTS_01_0.VOB", vts_menu), ("VTS_01_1.VOB", movie)):
        with open(os.path.join(video_ts, name), "wb") as f:
            f.write(data)
    return total


def make_iso(src_folder, dest_iso, label):
    tmp = dest_iso + ".tmp"
    for p in (tmp, tmp + ".iso", dest_iso):
        if os.path.exists(p):
            os.remove(p)
    # UDF 1.02 with the ISO 9660 bridge; hdiutil writes the image without mounting it.
    subprocess.run(["hdiutil", "makehybrid", "-quiet", "-udf", "-udf-version", "1.02", "-iso", "-joliet", "-default-volume-name", label,
                    "-o", tmp, src_folder], check=True, stdout=subprocess.DEVNULL)
    os.replace(tmp + ".iso" if os.path.exists(tmp + ".iso") else tmp, dest_iso)


# MARK: - Blu-ray ---------------------------------------------------------------------------------------------------------

def be(fmt, *a):
    return struct.pack(">" + fmt, *a)


def ffprobe_packets(path, stream_spec):
    import json
    out = subprocess.run(["/opt/homebrew/bin/ffprobe", "-v", "error", "-select_streams", stream_spec, "-show_entries",
                          "packet=pts,dts,duration,pos,flags", "-of", "json", path], check=True, capture_output=True, text=True).stdout
    return json.loads(out)["packets"]


def stn_entry(pid, coding, attr):
    # stream entry: length(1)=9, type(1)=1 (play item stream), pid(2), 6 reserved; stream attributes: length, coding type, attributes
    return bytes([9, 1]) + be("H", pid) + bytes(6) + bytes([len(attr) + 1, coding]) + attr


def playitem(clip, in45, out45, video_pid=0x1011, audios=((0x1100, "eng"), (0x1101, "deu")), subs=(), connection=1):
    video = [stn_entry(video_pid, 0x1B, bytes([0x61, 0x30]))]              # 1080p (6) / 23.976 (1); aspect 16:9 (3)
    audio = [stn_entry(p, 0x81, bytes([0x31]) + lang.encode()) for (p, lang) in audios]   # stereo (3) / 48 kHz (1)
    pgs = [stn_entry(p, 0x90, lang.encode()) for (p, lang) in subs]
    stn = be("H", 0) + bytes([len(video), len(audio), len(pgs), 0, 0, 0, 0]) + bytes(5)
    stn += b"".join(video + audio + pgs)
    stn = be("H", len(stn)) + stn
    body = clip.encode() + b"M2TS" + be("H", connection) + bytes([0]) + be("II", in45, out45) + bytes(8) + bytes([0x00]) + bytes([0]) + be("H", 0) + stn
    return be("H", len(body)) + body


def write_mpls(path, items, marks):
    """items: list of dict(clip, in, out); marks: list of (play item index, 45 kHz time)."""
    play_items = b"".join(playitem(i["clip"], i["in"], i["out"]) for i in items)
    playlist = be("HH", 0, len(items)) + be("H", 0) + play_items
    playlist = be("I", len(playlist)) + playlist
    mark_body = be("H", len(marks)) + b"".join(bytes([0, 1]) + be("H", item) + be("I", t) + be("HI", 0xFFFF, 0) for item, t in marks)
    mark_body = be("I", len(mark_body)) + mark_body
    app_info = bytes([0, 1]) + be("H", 0) + bytes(8) + be("H", 0)         # playback type 1 (sequential), count, UO mask, flags
    app_info = be("I", len(app_info)) + app_info
    playlist_start = 40 + len(app_info)
    mark_start = playlist_start + len(playlist)
    header = b"MPLS0200" + be("III", playlist_start, mark_start, 0) + bytes(20)
    open(path, "wb").write(header + app_info + playlist + mark_body)


def build_clpi(path, ts_path, video_pid, audio_pids):
    """Clip information: sequence info, program info and an entry point map built from the key frames of the m2ts file."""
    size = os.path.getsize(ts_path)
    packets_total = size // 192
    vpk = ffprobe_packets(ts_path, "v:0")
    keys = [(int(p["pos"]) // 192, int(p["pts"])) for p in vpk if "K" in p.get("flags", "") and "pts" in p and "pos" in p]
    first_pts = min(int(p["pts"]) for p in vpk)
    last_pts = max(int(p["pts"]) + int(p.get("duration", 0)) for p in vpk)
    clip_info = bytes(2) + bytes([1, 1]) + be("I", 0) + be("I", 2_000_000 // 8) + be("I", packets_total) + bytes(128)
    clip_info += be("H", 0x001E) + bytes([0x80]) + b"HDMV" + bytes(25)
    clip_info = be("I", len(clip_info)) + clip_info
    sequence = bytes([0, 1]) + be("I", 0) + bytes([1, 0]) + be("HI", video_pid, 0) + be("II", first_pts // 2, last_pts // 2)
    sequence = be("I", len(sequence)) + sequence

    def stream_attr(pid, coding, attr):
        return be("H", pid) + bytes([len(attr) + 1, coding]) + attr
    streams = stream_attr(video_pid, 0x1B, bytes([0x61, 0x30, 0x00, 0x00]))
    for pid, lang in audio_pids:
        streams += stream_attr(pid, 0x81, bytes([0x31]) + lang.encode())
    program = bytes([0, 1]) + be("I", 0) + be("H", 0x0100) + bytes([1 + len(audio_pids), 0]) + streams
    program = be("I", len(program)) + program

    # EP map for the video PID
    groups = []
    for i, (spn, pts) in enumerate(keys):
        key = ((pts >> 19) & 0x3FFF, spn >> 17)
        if not groups or groups[-1][0] != key:
            groups.append((key, i))
    coarse = b"".join(be("I", (i << 14) | key[0]) + be("I", keys[i][0] & ~0x1FFFF) for key, i in groups)
    fine = b"".join(be("I", (1 << 28) | (((pts >> 9) & 0x7FF) << 17) | (spn & 0x1FFFF)) for spn, pts in keys)
    stream_block = be("I", 4 + len(coarse)) + coarse + fine
    ep_head = bytes([0, 1]) + be("H", video_pid) + be("Q", (1 << 34) | (len(groups) << 18) | len(keys))[2:] + be("I", 12)
    # reserved(10) ep_stream_type(4)=1 num_coarse(16) num_fine(18) occupy 6 bytes after the PID (48 bits)
    packed = (1 << 34) | (len(groups) << 18) | len(keys)
    ep_head = bytes([0, 1]) + be("H", video_pid) + packed.to_bytes(6, "big") + be("I", 4 + 2 + 6 + 4 - 2)
    ep_map = ep_head + stream_block
    cpi_body = be("H", 1) + ep_map            # reserved(12) + cpi_type(4) = 1
    cpi = be("I", len(cpi_body)) + cpi_body
    seq_start = 40 + len(clip_info)
    prog_start = seq_start + len(sequence)
    cpi_start = prog_start + len(program)
    header = b"HDMV0200" + be("IIIII", seq_start, prog_start, cpi_start, 0, 0) + bytes(12)
    open(path, "wb").write(header + clip_info + sequence + program + cpi)
    return first_pts // 2, last_pts // 2, packets_total


def write_bluray(dest_root, work, seconds=6):
    bdmv = os.path.join(dest_root, "BDMV")
    for sub in ("PLAYLIST", "CLIPINF", "STREAM", "META", "BACKUP"):
        os.makedirs(os.path.join(bdmv, sub), exist_ok=True)
    clips = {}
    for name, freq, secs in (("00000", 440, seconds), ("00001", 660, seconds), ("00002", 880, 4)):
        ts = os.path.join(bdmv, "STREAM", name + ".m2ts")
        run(FFMPEG, "-hide_banner", "-loglevel", "error", "-y",
            "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=24000/1001,format=yuv420p",
            "-f", "lavfi", "-i", "sine=frequency=%d:sample_rate=48000" % freq,
            "-f", "lavfi", "-i", "sine=frequency=%d:sample_rate=48000" % (freq * 2),
            "-map", "0:v", "-map", "1:a", "-map", "2:a", "-t", str(secs),
            "-c:v", "libx264", "-preset", "veryfast", "-b:v", "1200k", "-g", "24", "-keyint_min", "24", "-sc_threshold", "0", "-bf", "2",
            "-x264-params", "bluray-compat=1:open-gop=0:nal-hrd=none", "-level", "4.1",
            "-c:a", "ac3", "-b:a", "192k", "-ac", "2",
            "-streamid", "0:%d" % 0x1011, "-streamid", "1:%d" % 0x1100, "-streamid", "2:%d" % 0x1101,
            "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=deu",
            "-f", "mpegts", "-mpegts_m2ts_mode", "1", "-muxrate", "4000000", "-mpegts_start_pid", "256", ts)
        first, last, packets = build_clpi(os.path.join(bdmv, "CLIPINF", name + ".clpi"), ts, 0x1011, [(0x1100, "eng"), (0x1101, "deu")])
        clips[name] = (first, last)
    a, b, c = clips["00000"], clips["00001"], clips["00002"]
    half = (a[1] - a[0]) // 2
    # 00000: the feature: two clips, chapters at the start, at the clip join, and inside the second clip
    write_mpls(os.path.join(bdmv, "PLAYLIST", "00000.mpls"),
               [{"clip": "00000", "in": a[0], "out": a[1]}, {"clip": "00001", "in": b[0], "out": b[1]}],
               [(0, a[0]), (1, b[0]), (1, b[0] + (b[1] - b[0]) // 2)])
    # 00001: a short extra
    write_mpls(os.path.join(bdmv, "PLAYLIST", "00001.mpls"), [{"clip": "00002", "in": c[0], "out": c[1]}], [(0, c[0])])
    # 00002: the fake-playlist trick: the same two clips over and over, so it looks longer than the feature
    write_mpls(os.path.join(bdmv, "PLAYLIST", "00002.mpls"),
               [{"clip": "00000", "in": a[0], "out": a[1]}, {"clip": "00001", "in": b[0], "out": b[1]}] * 3,
               [(0, a[0])])
    # index.bdmv: first playback and top menu point at object 0, one title (object 0)
    def index_entry(obj):
        return be("I", 0x40000000) + be("H", obj) + bytes(6)           # HDMV object reference
    titles = be("H", 1) + bytes([0x40, 0, 0, 0]) + be("H", 0) + bytes(4) + bytes(0)
    indexes = index_entry(0) + index_entry(0) + be("H", 1) + (bytes([0x40, 0, 0, 0]) + be("H", 0) + bytes(6))
    indexes = be("I", len(indexes)) + indexes
    app_info = bytes([0, 0x00, 0x41]) + bytes(32)
    app_info = be("I", len(app_info)) + app_info
    open(os.path.join(bdmv, "index.bdmv"), "wb").write(b"INDX0200" + be("II", 40 + len(app_info), 0) + bytes(24) + app_info + indexes)
    mobj_body = be("H", 1) + be("H", 0) + be("H", 1) + bytes(12)
    mobj_body = be("I", len(mobj_body) + 4) + bytes(4) + mobj_body
    open(os.path.join(bdmv, "MovieObject.bdmv"), "wb").write(b"MOBJ0200" + be("I", 0) + bytes(32) + be("I", 4 + 2) + be("H", 0)[:0] + be("H", 0) + be("H", 0))
    for sub in ("PLAYLIST", "CLIPINF"):
        for f in os.listdir(os.path.join(bdmv, sub)):
            shutil.copy(os.path.join(bdmv, sub, f), os.path.join(bdmv, "BACKUP", f))
    for f in ("index.bdmv", "MovieObject.bdmv"):
        shutil.copy(os.path.join(bdmv, f), os.path.join(bdmv, "BACKUP", f))


def main():
    force = "--force" in sys.argv
    only = None
    if "--only" in sys.argv:
        only = sys.argv[sys.argv.index("--only") + 1]
    os.makedirs(OUT, exist_ok=True)
    work = tempfile.mkdtemp(prefix="reel-disc-")
    try:
        if only in (None, "dvd") and (force or not os.path.isdir(os.path.join(OUT, "dvd-basic"))):
            shutil.rmtree(os.path.join(OUT, "dvd-basic"), ignore_errors=True)
            total = write_dvd(os.path.join(OUT, "dvd-basic"), work)
            make_iso(os.path.join(OUT, "dvd-basic"), os.path.join(OUT, "dvd-basic.iso"), "REEL_TEST_DVD")
            print("dvd-basic: %.2f s" % total)
        if only in (None, "bluray") and (force or not os.path.isdir(os.path.join(OUT, "bluray-basic"))):
            shutil.rmtree(os.path.join(OUT, "bluray-basic"), ignore_errors=True)
            write_bluray(os.path.join(OUT, "bluray-basic"), work)
            make_iso(os.path.join(OUT, "bluray-basic"), os.path.join(OUT, "bluray-basic.iso"), "REEL_TEST_BD")
            print("bluray-basic")
        if only in (None, "menu") and (force or not os.path.isdir(os.path.join(OUT, "dvd-menu"))):
            shutil.rmtree(os.path.join(OUT, "dvd-menu"), ignore_errors=True)
            write_dvd_menu(os.path.join(OUT, "dvd-menu"), work)
            make_iso(os.path.join(OUT, "dvd-menu"), os.path.join(OUT, "dvd-menu.iso"), "REEL_TEST_MENU")
            print("dvd-menu")
        if only in (None, "menuend") and (force or not os.path.isdir(os.path.join(OUT, "dvd-menu-end"))):
            # as most film discs are: title 1 ends by calling the title menu
            shutil.rmtree(os.path.join(OUT, "dvd-menu-end"), ignore_errors=True)
            write_dvd_menu(os.path.join(OUT, "dvd-menu-end"), work, title_end=[call_title_menu()])
            print("dvd-menu-end")
        if only in (None, "latesub") and (force or not os.path.isdir(os.path.join(OUT, "dvd-late-sub"))):
            # a longer title whose one subtitle shows 22 seconds in
            shutil.rmtree(os.path.join(OUT, "dvd-late-sub"), ignore_errors=True)
            write_dvd(os.path.join(OUT, "dvd-late-sub"), work, seconds=40, subtitle_offset=20)
            print("dvd-late-sub")
        if only in (None, "protected") and (force or not os.path.isdir(os.path.join(OUT, "dvd-protected"))):
            shutil.rmtree(os.path.join(OUT, "dvd-protected"), ignore_errors=True)
            write_dvd(os.path.join(OUT, "dvd-protected"), work, protected=True, seconds=4)
            print("dvd-protected")
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
