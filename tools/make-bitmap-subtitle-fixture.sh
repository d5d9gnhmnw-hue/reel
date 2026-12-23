#!/bin/bash
# Builds Fixtures/bitmap-dvdsub.mkv: 20 s of video with a keyframe every 5 s and a bitmap (DVD/VobSub) subtitle track
# with two cues: 2.0–14.0 s (spans the keyframes at 5 and 10) and 16.0–18.0 s. ffmpeg cannot encode PGS or turn text
# into bitmaps, so the VobSub index/subpicture pair is written here byte by byte and then muxed with -c:s copy.
#   tools/make-bitmap-subtitle-fixture.sh
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d "${TMPDIR:-/tmp}/reel-vobsub.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
python3 - "$WORK" <<'PY'
import struct, sys
W,H=720,480
def spu(x1,x2,y1,y2,stop_date,color=1):
    w=x2-x1+1; h=y2-y1+1
    line_val=(w<<2)|color
    assert 64<=w<=255
    line=struct.pack(">H",line_val)       # 4 nibbles 0,x,x,x
    top=line*((h+1)//2); bot=line*(h//2)
    rle=top+bot
    hdr=4
    dcsq_off=hdr+len(rle)
    cmds1=bytes([0x01])+bytes([0x03])+bytes([0x01,0x23])  # palette: color3..0 -> idx 0,1,2,3? set later
    cmds1=bytes([0x01, 0x03,0x32,0x10, 0x04,0xFF,0xF0, 0x05])+bytes([(x1>>4)&0xFF,((x1&0xF)<<4)|((x2>>8)&0xF),x2&0xFF,(y1>>4)&0xFF,((y1&0xF)<<4)|((y2>>8)&0xF),y2&0xFF])+bytes([0x06])+struct.pack(">HH",hdr,hdr+len(top))+bytes([0xFF])
    # alpha nibbles for colors 3,2,1,0 : 0,0,F,0 -> 0x00,0xF0
    cmds1=cmds1.replace(bytes([0x04,0xFF,0xF0]),bytes([0x04,0x00,0xF0]))
    seq1_len=2+2+len(cmds1)
    seq2_off=dcsq_off+seq1_len
    seq1=struct.pack(">HH",0,seq2_off)+cmds1
    seq2=struct.pack(">HH",stop_date,seq2_off)+bytes([0x02,0xFF])
    body=bytes()+struct.pack(">HH",0,dcsq_off)+rle+seq1+seq2
    return struct.pack(">H",len(body))+body[2:] if False else struct.pack(">H",len(body)+0)+body[2:]
def spu_fixed(*a):
    b=spu(*a)
    # total size covers everything including its own 2 bytes
    total=len(b)
    b=struct.pack(">H",total)+b[2:]
    return b
def pes(pts90,payload):
    ptsb=bytes([0x21|((pts90>>29)&0x0E),(pts90>>22)&0xFF,0x01|((pts90>>14)&0xFE),(pts90>>7)&0xFF,0x01|((pts90<<1)&0xFE)])
    body=bytes([0x81,0x80,0x05])+ptsb+bytes([0x20])+payload
    return b"\x00\x00\x01\xBD"+struct.pack(">H",len(body))+body
def pack(): return bytes.fromhex("000001BA440004000401018 9C3F8".replace(" ",""))
cues=[(2.0,12.0),(16.0,2.0)]   # start, duration
sub=bytearray(); idx=[]
for start,dur in cues:
    pos=len(sub)
    stop=int(dur*100)   # ffmpeg reads the stop date in 1/100 s
    data=spu_fixed(260,459,400,439,stop)
    sub+=pack()+pes(int(start*90000),data)
    h=int(start//3600); m=int(start%3600//60); s=start%60
    idx.append(f"timestamp: {h:02d}:{m:02d}:{int(s):02d}:{int(round((s%1)*1000)):03d}, filepos: {pos:09x}")
open(sys.argv[1]+"/bmp.sub","wb").write(sub)
open(sys.argv[1]+"/bmp.idx","w").write("# VobSub index file, v7 (do not modify this line!)\nsize: 720x480\npalette: 000000, ffffff, 808080, 404040, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000\nlangidx: 0\n\nid: en, index: 0\n"+"\n".join(idx)+"\n")
PY
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "testsrc2=size=320x180:rate=30" -f lavfi -i "sine=frequency=440:sample_rate=48000" \
  -i "$WORK/bmp.idx" -t 20 -map 0 -map 1 -map 2 -c:v libx264 -preset ultrafast -pix_fmt yuv420p -g 150 -keyint_min 150 -sc_threshold 0 \
  -c:a aac -c:s copy Fixtures/bitmap-dvdsub.mkv
echo "wrote Fixtures/bitmap-dvdsub.mkv"
