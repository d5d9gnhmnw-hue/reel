#include "shim.h"
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

enum AVPixelFormat reel_get_format_videotoolbox(AVCodecContext *s, const enum AVPixelFormat *fmt) {
    for (const enum AVPixelFormat *p = fmt; *p != AV_PIX_FMT_NONE; p++) {
        if (*p == AV_PIX_FMT_VIDEOTOOLBOX) return *p;
    }
    return avcodec_default_get_format(s, fmt);
}

void reel_configure_logging(int level) {
    av_log_set_level(level);
}

// MARK: - Log capture

static ReelLogSink reel_log_sink_fn = NULL;
static pthread_mutex_t reel_log_lock = PTHREAD_MUTEX_INITIALIZER;
// FFmpeg writes some lines in pieces; a piece without its newline waits here for the rest.
static char reel_log_partial[1024];
static size_t reel_log_partial_len = 0;

static void reel_log_callback(void *avcl, int level, const char *fmt, va_list vl) {
    if (level > av_log_get_level()) return;
    pthread_mutex_lock(&reel_log_lock);
    int has_sink = reel_log_sink_fn != NULL;
    pthread_mutex_unlock(&reel_log_lock);
    // The sink writes the line to stderr itself, with logins and tokens blanked; the default callback would write it as it is.
    if (!has_sink) { av_log_default_callback(avcl, level, fmt, vl); return; }

    char piece[1024];
    int n = vsnprintf(piece, sizeof piece, fmt, vl);
    if (n <= 0) return;
    // Cut, with its end of line: that must still end the line, or the next message is taken for the rest of this one and lost.
    if (n >= (int)sizeof piece) { n = (int)sizeof piece - 1; piece[n - 1] = '\n'; }

    const char *name = "ffmpeg";
    AVClass *avc = avcl ? *(AVClass **)avcl : NULL;
    if (avc && avc->item_name) {
        const char *item = avc->item_name(avcl);
        if (item && item[0]) name = item;
    }

    pthread_mutex_lock(&reel_log_lock);
    ReelLogSink sink = reel_log_sink_fn;
    for (int i = 0; i < n && sink; i++) {
        char c = piece[i];
        if (c == '\n' || c == '\r') {
            // A progress-style line overwrites itself with a carriage return; both end a line here.
            reel_log_partial[reel_log_partial_len] = 0;
            if (reel_log_partial_len > 0) sink(level, name, reel_log_partial);
            reel_log_partial_len = 0;
        } else if ((unsigned char)c >= 32 || c == '\t') {
            if (reel_log_partial_len < sizeof reel_log_partial - 1) reel_log_partial[reel_log_partial_len++] = c;
        }
    }
    pthread_mutex_unlock(&reel_log_lock);
}

void reel_log_emit(int level, const char *message) {
    av_log(NULL, level, "%s\n", message);
}

void reel_log_install(ReelLogSink sink) {
    pthread_mutex_lock(&reel_log_lock);
    reel_log_sink_fn = sink;
    pthread_mutex_unlock(&reel_log_lock);
    av_log_set_callback(reel_log_callback);
}

int reel_interrupt_callback(void *opaque) {
    return opaque ? __atomic_load_n((int *)opaque, __ATOMIC_RELAXED) : 0;
}

void reel_interrupt_store(int *flag, int value) {
    __atomic_store_n(flag, value, __ATOMIC_RELAXED);
}

int reel_interrupt_load(const int *flag) {
    return __atomic_load_n(flag, __ATOMIC_RELAXED);
}

void reel_interrupt_mark(int *flag, int bits) { __atomic_fetch_or(flag, bits, __ATOMIC_ACQ_REL); }

void reel_interrupt_unmark(int *flag, int bits) { __atomic_fetch_and(flag, ~bits, __ATOMIC_ACQ_REL); }

// MARK: - Deinterlacing

struct ReelDeinterlacer {
    AVFilterGraph *graph;
    AVFilterContext *source;
    AVFilterContext *sink;
    const char *filterName;
};

ReelDeinterlacer *reel_deint_create(const AVFrame *sample, AVRational timeBase, int doubleRate, int threads, int useYadif, int allFrames) {
    ReelDeinterlacer *d = av_mallocz(sizeof(*d));
    if (!d) return NULL;
    int hardware = sample->hw_frames_ctx != NULL;
    d->filterName = useYadif ? (hardware ? "yadif (copied from VideoToolbox)" : "yadif") : (hardware ? "bwdif (copied from VideoToolbox)" : "bwdif");
    d->graph = avfilter_graph_alloc();
    if (!d->graph) goto fail;
    d->graph->nb_threads = threads;

    // The decoder's frames enter through a buffer source described by parameters (a hardware frame context
    // cannot travel in the textual arguments).
    d->source = avfilter_graph_alloc_filter(d->graph, avfilter_get_by_name("buffer"), "in");
    if (!d->source) goto fail;
    AVBufferSrcParameters *params = av_buffersrc_parameters_alloc();
    if (!params) goto fail;
    params->format = sample->format;
    params->width = sample->width;
    params->height = sample->height;
    params->time_base = timeBase;
    params->sample_aspect_ratio = sample->sample_aspect_ratio.num > 0 ? sample->sample_aspect_ratio : (AVRational){1, 1};
    params->color_space = sample->colorspace;
    params->color_range = sample->color_range;
    params->hw_frames_ctx = sample->hw_frames_ctx;
    int r = av_buffersrc_parameters_set(d->source, params);
    av_free(params);
    if (r < 0 || avfilter_init_str(d->source, NULL) < 0) goto fail;

    char options[96];
    // deint=1 leaves frames flagged progressive alone; deint=0 (a viewer's "On") treats every frame as interlaced.
    snprintf(options, sizeof options, "mode=%d:parity=-1:deint=%d", doubleRate ? 1 : 0, allFrames ? 0 : 1);
    AVFilterContext *last = d->source;
    if (hardware) {
        // yadif_videotoolbox (Metal) was tried first: on macOS 27 with FFmpeg 9.0.1 it over-releases a pixel buffer
        // and crashes the process a moment later (objc_release in the main run loop's autorelease pool). So the
        // pictures are copied to memory (hwdownload, unified memory on Apple silicon) and bwdif runs on them.
        const AVHWFramesContext *frames = (const AVHWFramesContext *)sample->hw_frames_ctx->data;
        const char *swName = av_get_pix_fmt_name(frames->sw_format);
        if (!swName) goto fail;
        AVFilterContext *download = NULL, *format = NULL;
        if (avfilter_graph_create_filter(&download, avfilter_get_by_name("hwdownload"), "download", NULL, NULL, d->graph) < 0) goto fail;
        if (avfilter_graph_create_filter(&format, avfilter_get_by_name("format"), "swformat", swName, NULL, d->graph) < 0) goto fail;
        if (avfilter_link(last, 0, download, 0) < 0 || avfilter_link(download, 0, format, 0) < 0) goto fail;
        last = format;
    }
    AVFilterContext *filter = NULL;
    if (avfilter_graph_create_filter(&filter, avfilter_get_by_name(useYadif ? "yadif" : "bwdif"), "deint", options, NULL, d->graph) < 0) goto fail;
    if (avfilter_graph_create_filter(&d->sink, avfilter_get_by_name("buffersink"), "out", NULL, NULL, d->graph) < 0) goto fail;
    if (avfilter_link(last, 0, filter, 0) < 0 || avfilter_link(filter, 0, d->sink, 0) < 0) goto fail;
    if (avfilter_graph_config(d->graph, NULL) < 0) goto fail;
    return d;
fail:
    reel_deint_free(&d);
    return NULL;
}

int reel_deint_send(ReelDeinterlacer *d, AVFrame *frame) {
    return av_buffersrc_add_frame_flags(d->source, frame, 0);
}

int reel_deint_receive(ReelDeinterlacer *d, AVFrame *out) {
    return av_buffersink_get_frame(d->sink, out);
}

AVRational reel_deint_time_base(const ReelDeinterlacer *d) {
    return av_buffersink_get_time_base(d->sink);
}

const char *reel_deint_filter_name(const ReelDeinterlacer *d) { return d->filterName; }

void reel_deint_free(ReelDeinterlacer **d) {
    if (!d || !*d) return;
    avfilter_graph_free(&(*d)->graph);
    av_freep(d);
}

// MARK: - Limited file

struct ReelLimitedFile {
    int fd;
    int64_t limit;
    int64_t position;
};

static int reel_limited_read(void *opaque, uint8_t *buf, int size) {
    struct ReelLimitedFile *f = opaque;
    if (f->position >= f->limit) return AVERROR_EOF;
    int64_t want = f->limit - f->position;
    if (want > size) want = size;
    ssize_t n = pread(f->fd, buf, (size_t)want, f->position);
    if (n < 0) return AVERROR(EIO);
    if (n == 0) return AVERROR_EOF;
    f->position += n;
    return (int)n;
}

static int64_t reel_limited_seek(void *opaque, int64_t offset, int whence) {
    struct ReelLimitedFile *f = opaque;
    if (whence == AVSEEK_SIZE) return f->limit;
    whence &= ~AVSEEK_FORCE;
    int64_t target;
    if (whence == SEEK_SET) target = offset;
    else if (whence == SEEK_CUR) target = f->position + offset;
    else if (whence == SEEK_END) target = f->limit + offset;
    else return AVERROR(EINVAL);
    if (target < 0) return AVERROR(EINVAL);
    f->position = target > f->limit ? f->limit : target;
    return f->position;
}

AVIOContext *reel_limited_file_open(const char *path, int64_t limit, ReelLimitedFile **handle) {
    struct ReelLimitedFile *f = calloc(1, sizeof *f);
    if (!f) return NULL;
    f->fd = open(path, O_RDONLY);
    if (f->fd < 0) { free(f); return NULL; }
    struct stat st;
    if (fstat(f->fd, &st) == 0 && st.st_size < limit) limit = st.st_size;
    f->limit = limit;
    unsigned char *buffer = av_malloc(65536);
    AVIOContext *io = buffer ? avio_alloc_context(buffer, 65536, 0, f, reel_limited_read, NULL, reel_limited_seek) : NULL;
    if (!io) { av_free(buffer); close(f->fd); free(f); return NULL; }
    *handle = f;
    return io;
}

void reel_limited_file_close(AVIOContext **io, ReelLimitedFile *handle) {
    if (io && *io) {
        av_freep(&(*io)->buffer);
        avio_context_free(io);
    }
    if (handle) { close(handle->fd); free(handle); }
}

// A film from a server, with what came last kept in memory (see shim.h). The file is seen as blocks of 64 KB; block n lies in slot n % count, so
// that while a film is read on, the newest count blocks are there. The room is mapped once per size and takes memory only where it is written.
#define KEPT_BLOCK 65536
#define KEPT_FIRST 512   // 32 MB
typedef struct { int64_t number; int from, to; } ReelKeptSlot;   // the bytes from..to of block `number` are here
typedef struct {
    AVIOContext *inner;
    int64_t place, size;
    uint8_t *bytes;
    ReelKeptSlot *slot;
    int count;
} ReelKept;

static uint8_t *reel_kept_room(int count) {
    void *room = mmap(NULL, (size_t)count * KEPT_BLOCK, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    return room == MAP_FAILED ? NULL : room;
}

static void reel_kept_empty(ReelKept *k) { memset(k->slot, 0, (size_t)k->count * sizeof *k->slot); }

static int reel_kept_has(const ReelKept *k, int64_t place) {
    const ReelKeptSlot *s = &k->slot[(place / KEPT_BLOCK) % k->count];
    int at = (int)(place % KEPT_BLOCK);
    return s->number == place / KEPT_BLOCK && s->from <= at && at < s->to;
}

/// The server is asked: what stands in the way from the last time is taken away first, as the caller has done for its own context.
/// Never for a place at the end of the film or behind it: FFmpeg's web reader notes such a place without emptying the line, and the next jump
/// then waits 20 s for bytes that are not coming.
static int reel_kept_go(ReelKept *k, int64_t place) {
    k->inner->error = 0;
    k->inner->eof_reached = 0;
    if (avio_tell(k->inner) == place) return 0;
    int64_t there = avio_seek(k->inner, place, SEEK_SET);
    if (there >= 0) return 0;
    return k->inner->error ? k->inner->error : (int)there;
}

/// A film whose size the server says anew as another one was changed: nothing of the old one is used again.
static void reel_kept_look_at_size(ReelKept *k) {
    int64_t size = avio_size(k->inner);
    if (size > 0 && size != k->size) { reel_kept_empty(k); k->size = size; }
}

static int reel_kept_read(void *opaque, uint8_t *buffer, int size) {
    ReelKept *k = opaque;
    int64_t number = k->place / KEPT_BLOCK;
    int slot = (int)(number % k->count), at = (int)(k->place % KEPT_BLOCK);
    int n = size < KEPT_BLOCK - at ? size : KEPT_BLOCK - at;
    ReelKeptSlot *s = &k->slot[slot];
    if (reel_kept_has(k, k->place)) {
        if (n > s->to - at) n = s->to - at;
        memcpy(buffer, k->bytes + (size_t)slot * KEPT_BLOCK + at, n);
        k->place += n;
        return n;
    }
    if (k->place >= k->size) return AVERROR_EOF;
    int failed = reel_kept_go(k, k->place);
    if (failed < 0) return failed;
    n = avio_read_partial(k->inner, buffer, n);
    if (n <= 0) return n == 0 ? AVERROR_EOF : n;
    // (Only after bytes came: an answer that says no has a length of its own.)
    reel_kept_look_at_size(k);
    if (s->number != number || at > s->to || at + n < s->from) { s->number = number; s->from = at; s->to = at + n; }
    else { if (at < s->from) s->from = at; if (at + n > s->to) s->to = at + n; }
    memcpy(k->bytes + (size_t)slot * KEPT_BLOCK + at, buffer, n);
    k->place += n;
    return n;
}

static int64_t reel_kept_seek(void *opaque, int64_t offset, int whence) {
    ReelKept *k = opaque;
    if (whence & AVSEEK_SIZE) return avio_size(k->inner);
    whence &= ~AVSEEK_FORCE;
    if (whence == SEEK_CUR) offset += k->place;
    else if (whence == SEEK_END) { int64_t size = avio_size(k->inner); if (size < 0) return size; offset += size; }
    if (offset < 0) return AVERROR(EINVAL);
    // To a place that is not here the server is asked at once, so that one that fails says so at the jump, as it does without a keeper.
    if (offset < k->size && !reel_kept_has(k, offset)) {
        int failed = reel_kept_go(k, offset);
        if (failed < 0) return failed;
    }
    return k->place = offset;
}

static ReelKept *reel_kept_of(AVIOContext *io) { return io && io->read_packet == reel_kept_read ? io->opaque : NULL; }

static int reel_is_film(const uint8_t *b) {
    static const uint8_t matroska[4] = { 0x1A, 0x45, 0xDF, 0xA3 }, program[4] = { 0, 0, 1, 0xBA }, asf[4] = { 0x30, 0x26, 0xB2, 0x75 };
    if (!memcmp(b, matroska, 4) || !memcmp(b, program, 4) || !memcmp(b, asf, 4) || !memcmp(b, "OggS", 4) || !memcmp(b, "FLV\1", 4)) return 1;
    if (!memcmp(b, "RIFF", 4) && !memcmp(b + 8, "AVI ", 4)) return 1;
    static const char *boxes[] = { "ftyp", "moov", "mdat", "free", "wide", "skip" };
    for (int i = 0; i < 6; i++) if (!memcmp(b + 4, boxes[i], 4)) return 1;
    return (b[0] == 0x47 && b[188] == 0x47) || (b[4] == 0x47 && b[196] == 0x47);   // a transport stream, of 188 or 192 bytes a packet
}

static void reel_kept_free(ReelKept *k) {
    if (k->bytes) munmap(k->bytes, (size_t)k->count * KEPT_BLOCK);
    free(k->slot);
    free(k);
}

AVIOContext *reel_kept_open(AVIOContext *inner) {
    if (!inner || !(inner->seekable & AVIO_SEEKABLE_NORMAL) || avio_tell(inner) != 0) return NULL;
    int64_t size = avio_size(inner);
    if (size <= 4096) return NULL;
    ReelKept *k = calloc(1, sizeof *k);
    if (!k) return NULL;
    k->inner = inner;
    k->size = size;
    k->count = KEPT_FIRST;
    k->bytes = reel_kept_room(k->count);
    k->slot = calloc(k->count, sizeof *k->slot);
    unsigned char *buffer = av_malloc(32768);
    AVIOContext *io = k->bytes && k->slot && buffer ? avio_alloc_context(buffer, 32768, 0, k, reel_kept_read, NULL, reel_kept_seek) : NULL;
    if (!io) { av_free(buffer); reel_kept_free(k); return NULL; }
    // What the film begins with is read through the keeper, so that it is not asked for again.
    uint8_t first[200];
    int got = 0;
    while (got < (int)sizeof first) {
        int n = reel_kept_read(k, first + got, (int)sizeof first - got);
        if (n <= 0) break;
        got += n;
        // Text is no film (a list, a page), and that is seen at its first byte: read no further, so that the beginning stays in the buffer.
        if (first[0] && strchr("#<[ \t\r\n\xEF", first[0])) break;
    }
    if (got < (int)sizeof first || !reel_is_film(first)) {
        // Not a film (a list, a page): the connection goes on as if nobody had looked. The beginning is still in its buffer.
        avio_seek(inner, 0, SEEK_SET);
        av_freep(&io->buffer);
        avio_context_free(&io);
        reel_kept_free(k);
        return NULL;
    }
    k->place = 0;
    io->seekable = inner->seekable;
    return io;
}

int reel_kept_is(AVIOContext *io) { return reel_kept_of(io) != NULL; }

void reel_kept_limit(AVIOContext *io, int64_t bytes) {
    ReelKept *k = reel_kept_of(io);
    if (!k) return;
    int count = (int)(bytes / KEPT_BLOCK);
    if (count <= k->count) return;
    uint8_t *room = reel_kept_room(count);
    ReelKeptSlot *slot = calloc(count, sizeof *slot);
    if (!room || !slot) { if (room) munmap(room, (size_t)count * KEPT_BLOCK); free(slot); return; }
    for (int i = 0; i < k->count; i++) {
        ReelKeptSlot s = k->slot[i];
        if (s.to <= s.from) continue;
        int to = (int)(s.number % count);
        slot[to] = s;
        memcpy(room + (size_t)to * KEPT_BLOCK + s.from, k->bytes + (size_t)i * KEPT_BLOCK + s.from, s.to - s.from);
    }
    munmap(k->bytes, (size_t)k->count * KEPT_BLOCK);
    free(k->slot);
    k->bytes = room;
    k->slot = slot;
    k->count = count;
}

void reel_kept_forget(AVIOContext *io) { ReelKept *k = reel_kept_of(io); if (k) reel_kept_empty(k); }

int64_t reel_kept_received(AVIOContext *io) {
    ReelKept *k = reel_kept_of(io);
    return k ? k->inner->bytes_read : io ? io->bytes_read : 0;
}

int reel_kept_answers(AVIOContext *io) {
    ReelKept *k = reel_kept_of(io);
    if (!k) return 0;
    if (reel_kept_go(k, avio_tell(k->inner) > k->size / 2 ? 0 : k->size - 1) < 0) return 0;
    avio_r8(k->inner);
    return !k->inner->error && !k->inner->eof_reached;
}

AVIOContext *reel_kept_close(AVIOContext *io) {
    ReelKept *k = reel_kept_of(io);
    if (!k) return NULL;
    AVIOContext *inner = k->inner;
    av_freep(&io->buffer);
    avio_context_free(&io);
    reel_kept_free(k);
    return inner;
}

#include <arm_neon.h>

void reel_interleave_u16(const uint16_t *u, const uint16_t *v, uint16_t *uv, int count, int shift) {
    int i = 0;
    int16x8_t by = vdupq_n_s16((int16_t)shift);
    for (; i + 8 <= count; i += 8) {
        uint16x8x2_t pair = { { vshlq_u16(vld1q_u16(u + i), by), vshlq_u16(vld1q_u16(v + i), by) } };
        vst2q_u16(uv + 2 * i, pair);
    }
    for (; i < count; i++) { uv[2 * i] = (uint16_t)(u[i] << shift); uv[2 * i + 1] = (uint16_t)(v[i] << shift); }
}

void reel_shift_u16(const uint16_t *source, uint16_t *destination, int count, int shift) {
    int i = 0;
    int16x8_t by = vdupq_n_s16((int16_t)shift);
    for (; i + 8 <= count; i += 8) vst1q_u16(destination + i, vshlq_u16(vld1q_u16(source + i), by));
    for (; i < count; i++) destination[i] = (uint16_t)(source[i] << shift);
}

void reel_rgb_to_yuv444_u16(const uint16_t *g, const uint16_t *b, const uint16_t *r, uint16_t *y, uint16_t *uv, int count, const float matrix[12], int maximum, int shift) {
    int i = 0;
    uint16x8_t top = vdupq_n_u16((uint16_t)maximum);
    int16x8_t by = vdupq_n_s16((int16_t)shift);
    for (; i + 8 <= count; i += 8) {
        uint16x8_t rv = vld1q_u16(r + i), gv = vld1q_u16(g + i), bv = vld1q_u16(b + i);
        float32x4_t rf[2] = { vcvtq_f32_u32(vmovl_u16(vget_low_u16(rv))), vcvtq_f32_u32(vmovl_high_u16(rv)) };
        float32x4_t gf[2] = { vcvtq_f32_u32(vmovl_u16(vget_low_u16(gv))), vcvtq_f32_u32(vmovl_high_u16(gv)) };
        float32x4_t bf[2] = { vcvtq_f32_u32(vmovl_u16(vget_low_u16(bv))), vcvtq_f32_u32(vmovl_high_u16(bv)) };
        uint16x8_t out[3];
        for (int c = 0; c < 3; c++) {
            const float *m = matrix + 4 * c;
            uint32x4_t half[2];
            for (int h = 0; h < 2; h++) {
                float32x4_t v = vdupq_n_f32(m[0]);
                v = vfmaq_n_f32(v, rf[h], m[1]);
                v = vfmaq_n_f32(v, gf[h], m[2]);
                v = vfmaq_n_f32(v, bf[h], m[3]);
                half[h] = vcvtaq_u32_f32(v);
            }
            out[c] = vshlq_u16(vminq_u16(vcombine_u16(vqmovn_u32(half[0]), vqmovn_u32(half[1])), top), by);
        }
        vst1q_u16(y + i, out[0]);
        uint16x8x2_t pair = { { out[1], out[2] } };
        vst2q_u16(uv + 2 * i, pair);
    }
    for (; i < count; i++) {
        float values[3];
        for (int c = 0; c < 3; c++) {
            const float *m = matrix + 4 * c;
            float v = m[0] + m[1] * r[i] + m[2] * g[i] + m[3] * b[i] + 0.5f;
            values[c] = v < 0 ? 0 : (v > maximum ? maximum : v);
        }
        y[i] = (uint16_t)((int)values[0] << shift);
        uv[2 * i] = (uint16_t)((int)values[1] << shift);
        uv[2 * i + 1] = (uint16_t)((int)values[2] << shift);
    }
}

// MARK: - The bundled TLS library stays inside the app

// The TLS library that FFmpeg uses for https was built to read a configuration file from a folder of the Mac it was built on. That folder is outside the
// app, and on some Macs other programs or other accounts can write to it; what such a file asks for would then happen inside Reel. Reel needs no
// configuration file, so reading one is switched off here, when this module is loaded: before FFmpeg, and so before anything that could ask for it. The
// library is looked up among the loaded ones because Reel links it only through FFmpeg; a build of FFmpeg without it has nothing to switch off.
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <string.h>
static int reel_tls_library_state = 0;

// The system has TLS libraries of its own with functions of the same names, so a lookup by name alone can answer with one of those. The one meant is
// the library FFmpeg brought along: loaded from somewhere other than the system's folders, named libcrypto or libssl.
void *reel_tls_library_symbol(const char *name) {
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *path = _dyld_get_image_name(i);
        if (!path || !strncmp(path, "/usr/lib/", 9) || !strncmp(path, "/System/", 8)) continue;
        const char *file = strrchr(path, '/');
        file = file ? file + 1 : path;
        if (strncmp(file, "libcrypto.", 10) && strncmp(file, "libssl.", 7)) continue;
        void *library = dlopen(path, RTLD_LAZY | RTLD_NOLOAD);
        if (!library) continue;
        void *symbol = dlsym(library, name);
        dlclose(library);
        if (symbol) return symbol;
    }
    return NULL;
}

__attribute__((constructor)) static void reel_tls_library_lockdown(void) {
    int (*initialize)(uint64_t, const void *) = (int (*)(uint64_t, const void *))reel_tls_library_symbol("OPENSSL_init_crypto");
    if (!initialize) return;
    // 0x80: OPENSSL_INIT_NO_LOAD_CONFIG. The library decides once; later requests to load a configuration find the decision made.
    reel_tls_library_state = initialize(0x80, NULL) == 1 ? 1 : -1;
}

int reel_tls_library_locked(void) { return reel_tls_library_state; }
