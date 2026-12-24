#include "shim.h"
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>
#include <stdlib.h>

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
