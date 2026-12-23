// Writes a file holding one bitmap subtitle stream, encoded by libavcodec's own encoder, for the fixtures that tools/make-dvb-fixtures.sh builds
// (ffmpeg itself cannot turn text into bitmaps). Usage: make-bitmap-subtitle-streams CODEC OUTPUT
//   CODEC  dvb_subtitle | xsub | dvd_subtitle     OUTPUT  a file name whose extension picks the container (.ts, .avi, .mkv)
// Two events: a bar pattern shown at 1.0 s for 1.5 s, and a second one at 3.0 s for 1.5 s. Each is a paletted picture of simple blocks
// (so a screenshot shows something recognizable): white and red blocks with a transparent edge.
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/mathematics.h>
#include <libavutil/mem.h>
#include <stdio.h>
#include <string.h>

static AVSubtitle make_event(int w, int h, int variant, int colors, int64_t pts_us, int dur_ms) {
    AVSubtitle sub; memset(&sub, 0, sizeof sub);
    sub.format = 0; sub.start_display_time = 0; sub.end_display_time = dur_ms; sub.pts = pts_us;
    sub.num_rects = 1;
    sub.rects = av_calloc(1, sizeof(AVSubtitleRect *));
    AVSubtitleRect *r = av_mallocz(sizeof(AVSubtitleRect));
    sub.rects[0] = r;
    r->type = SUBTITLE_BITMAP; r->x = 40; r->y = 200; r->w = w; r->h = h; r->nb_colors = colors;
    r->linesize[0] = w;
    r->data[0] = av_mallocz((size_t)w * h);
    r->data[1] = av_mallocz(256 * 4);
    uint32_t *pal = (uint32_t *)r->data[1];
    pal[0] = 0x00000000;            // transparent
    pal[1] = 0xFFFFFFFF;            // white
    pal[2] = 0xFFFF2020;            // red
    pal[3] = 0xFF2020FF;            // blue
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            int edge = x < 3 || y < 3 || x >= w - 3 || y >= h - 3;
            int block = ((x / 20) + (y / 20) + variant) % 2;
            r->data[0][y * w + x] = edge ? 0 : (block ? 1 : 2);
        }
    return sub;
}

// A DVB decoder ignores a page whose version number it has already seen, and the encoder always writes version 0: number the pages.
static void set_page_version(uint8_t *data, int size, int version) {
    for (int i = 0; i + 8 < size; i++)
        if (data[i] == 0x0f && data[i + 1] == 0x10 && data[i + 2] == 0x00 && data[i + 3] == 0x01) { data[i + 6] = 1; /* page time out: one second, how a DVB page ends (libavcodec reports no event for an empty page) */ data[i + 7] = (uint8_t)(((version & 15) << 4) | (data[i + 7] & 0x0f)); return; }
}

int main(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "usage: %s CODEC OUTPUT\n", argv[0]); return 2; }
    enum AVCodecID id = avcodec_descriptor_get_by_name(argv[1]) ? avcodec_descriptor_get_by_name(argv[1])->id : AV_CODEC_ID_NONE;
    const AVCodec *codec = avcodec_find_encoder(id);
    if (!codec) { fprintf(stderr, "no encoder for %s\n", argv[1]); return 1; }
    AVCodecContext *ctx = avcodec_alloc_context3(codec);
    int dvb = id == AV_CODEC_ID_DVB_SUBTITLE;
    ctx->width = dvb ? 720 : 320; ctx->height = dvb ? 576 : 180;
    ctx->time_base = (AVRational){1, 1000};
    if (id == AV_CODEC_ID_DVD_SUBTITLE) {
        // The encoder writes the palette into extradata ("palette: …" in the idx style).
        const char *extra = "size: 320x180\npalette: 000000, ffffff, ff2020, 2020ff, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000\n";
        ctx->extradata = av_mallocz(strlen(extra) + AV_INPUT_BUFFER_PADDING_SIZE);
        memcpy(ctx->extradata, extra, strlen(extra)); ctx->extradata_size = (int)strlen(extra);
    }
    if (avcodec_open2(ctx, codec, NULL) < 0) { fprintf(stderr, "cannot open the encoder\n"); return 1; }
    AVFormatContext *oc = NULL;
    if (avformat_alloc_output_context2(&oc, NULL, NULL, argv[2]) < 0) { fprintf(stderr, "no muxer for %s\n", argv[2]); return 1; }
    AVStream *st = avformat_new_stream(oc, NULL);
    st->time_base = (AVRational){1, 1000};
    avcodec_parameters_from_context(st->codecpar, ctx);
    if (!(oc->oformat->flags & AVFMT_NOFILE) && avio_open(&oc->pb, argv[2], AVIO_FLAG_WRITE) < 0) { fprintf(stderr, "cannot write %s\n", argv[2]); return 1; }
    if (avformat_write_header(oc, NULL) < 0) { fprintf(stderr, "cannot write the header\n"); return 1; }
    int colors = id == AV_CODEC_ID_XSUB ? 4 : 16;
    for (int n = 0; n < 2; n++) {
        int w = 200, h = 60;
        int64_t start_ms = 1000 + n * 2000;
        AVSubtitle sub = make_event(w, h, n, colors, start_ms * 1000, 1500);
        uint8_t *buf = av_malloc(1 << 20);
        int size = avcodec_encode_subtitle(ctx, buf, 1 << 20, &sub);
        if (size < 0) { fprintf(stderr, "encode failed (%d)\n", size); return 1; }
        AVPacket *pkt = av_packet_alloc();
        av_new_packet(pkt, size); memcpy(pkt->data, buf, size); if (dvb) set_page_version(pkt->data, size, n + 1);
        pkt->pts = pkt->dts = av_rescale_q(start_ms, (AVRational){1, 1000}, st->time_base); pkt->duration = av_rescale_q(1500, (AVRational){1, 1000}, st->time_base); pkt->stream_index = 0;
        av_interleaved_write_frame(oc, pkt);
        av_packet_free(&pkt); av_free(buf);
    }
    av_write_trailer(oc);
    if (!(oc->oformat->flags & AVFMT_NOFILE)) avio_closep(&oc->pb);
    avformat_free_context(oc);
    return 0;
}
