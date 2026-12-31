// Swift-facing view of FFmpeg: the headers plus the handful of macros and
// union/tuple accessors the Clang importer cannot express.
#ifndef REEL_CFFMPEG_SHIM_H
#define REEL_CFFMPEG_SHIM_H

#include <libavformat/avformat.h>
#include <libavfilter/avfilter.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavcodec/avcodec.h>
#include <libavcodec/bsf.h>
#include <libavcodec/codec_desc.h>
#include <libavutil/avutil.h>
#include <libavutil/audio_fifo.h>
#include <libavutil/channel_layout.h>
#include <libavutil/dict.h>
#include <libavutil/display.h>
#include <math.h>
#include <libavutil/dovi_meta.h>
#include <libavutil/hdr_dynamic_metadata.h>
#include <libavutil/ambient_viewing_environment.h>
#include <libavutil/mastering_display_metadata.h>
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_videotoolbox.h>
#include <libavutil/imgutils.h>
#include <libavutil/log.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>
#include <libavutil/pixfmt.h>
#include <libavutil/rational.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>

static const int REEL_AVERROR_EOF = AVERROR_EOF;
static const int REEL_AVERROR_EAGAIN = AVERROR(EAGAIN);
static const int REEL_AVERROR_INVALIDDATA = AVERROR_INVALIDDATA;
static const int64_t REEL_AV_NOPTS_VALUE = AV_NOPTS_VALUE;

/// The stream's display matrix, or NULL when it has none.
static inline const int32_t *reel_par_matrix(const AVCodecParameters *par) {
    const AVPacketSideData *sd = av_packet_side_data_get(par->coded_side_data, par->nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX);
    if (!sd || sd->size < 9 * sizeof(int32_t)) return NULL;
    return (const int32_t *)sd->data;
}

/// Nonzero when the display matrix mirrors the picture (negative determinant), as some phones and editors write.
static inline int reel_par_flipped(const AVCodecParameters *par) {
    const int32_t *m = reel_par_matrix(par);
    if (!m) return 0;
    return (int64_t)m[0] * m[4] - (int64_t)m[1] * m[3] < 0;
}

/// Rotation in degrees (counterclockwise, as FFmpeg reports it) a stream's display matrix asks for; 0 when none.
/// A mirrored matrix is read as "flip horizontally, then rotate by this angle".
static inline double reel_par_rotation(const AVCodecParameters *par) {
    const int32_t *m = reel_par_matrix(par);
    if (!m) return 0;
    int32_t unflipped[9];
    for (int i = 0; i < 9; i++) unflipped[i] = m[i];
    if (reel_par_flipped(par)) { unflipped[0] = -m[0]; unflipped[1] = -m[1]; unflipped[2] = -m[2]; }
    double r = av_display_rotation_get(unflipped);
    return isnan(r) ? 0 : r;
}

static inline double reel_stream_rotation(const AVStream *st) { return reel_par_rotation(st->codecpar); }
static inline int reel_stream_flipped(const AVStream *st) { return reel_par_flipped(st->codecpar); }

static inline AVRational reel_time_base_q(void) { return AV_TIME_BASE_Q; }

/// best_effort_timestamp when known, else pts (either may be AV_NOPTS_VALUE).
static inline int64_t reel_frame_timestamp(const AVFrame *f) {
    return f->best_effort_timestamp != AV_NOPTS_VALUE ? f->best_effort_timestamp : f->pts;
}

/// The view this frame belongs to (MV-HEVC decoded with view_ids), or -1 when the frame carries none.
static inline int reel_frame_view_id(const AVFrame *f) {
    const AVFrameSideData *sd = av_frame_get_side_data(f, AV_FRAME_DATA_VIEW_ID);
    return (sd && sd->size >= (int)sizeof(int)) ? *(const int *)sd->data : -1;
}

/// The decoder says this frame is two interleaved fields (AV_FRAME_FLAG_INTERLACED); a frame without it is progressive.
static inline int reel_frame_interlaced(const AVFrame *f) { return (f->flags & AV_FRAME_FLAG_INTERLACED) != 0; }
/// The top field comes first in time (meaningful for interlaced frames).
static inline int reel_frame_top_field_first(const AVFrame *f) { return (f->flags & AV_FRAME_FLAG_TOP_FIELD_FIRST) != 0; }
static inline void reel_frame_set_top_field_first(AVFrame *f, int tff) {
    if (tff) f->flags |= AV_FRAME_FLAG_TOP_FIELD_FIRST; else f->flags &= ~AV_FRAME_FLAG_TOP_FIELD_FIRST;
}

/// One libavfilter graph (buffer → bwdif | yadif_videotoolbox → buffersink) for deinterlacing a stream.
typedef struct ReelDeinterlacer ReelDeinterlacer;

/// Builds the graph for frames shaped like `sample` (its size, pixel format, color tags and, for VideoToolbox
/// frames, hardware frame context). `timeBase` is the base of the timestamps that will be sent in. Returns NULL
/// on failure. `doubleRate` emits one frame per field. `threads` 0 lets libavfilter size its slice pool.
ReelDeinterlacer *reel_deint_create(const AVFrame *sample, AVRational timeBase, int doubleRate, int threads, int useYadif, int allFrames);
/// Sends a frame (ownership of its buffers moves into the graph) or NULL to drain. Returns 0 or a negative AVERROR.
int reel_deint_send(ReelDeinterlacer *d, AVFrame *frame);
/// Pulls the next filtered frame: 0, AVERROR(EAGAIN) when more input is needed, or AVERROR_EOF once drained.
int reel_deint_receive(ReelDeinterlacer *d, AVFrame *out);
/// Time base of the frames reel_deint_receive returns (half the input's when emitting a frame per field).
AVRational reel_deint_time_base(const ReelDeinterlacer *d);
/// Name of the filter in use ("bwdif", or "bwdif (copied from VideoToolbox)" for hardware-decoded frames).
const char *reel_deint_filter_name(const ReelDeinterlacer *d);
void reel_deint_free(ReelDeinterlacer **d);

/// For AV_PIX_FMT_VIDEOTOOLBOX frames data[3] is the CVPixelBufferRef.
static inline void *reel_frame_pixel_buffer(const AVFrame *f) { return f->data[3]; }

/// WAVEFORMATEXTENSIBLE-style channel mask (0 when the layout has no native order).
static inline uint64_t reel_channel_mask(const AVChannelLayout *l) {
    return l->order == AV_CHANNEL_ORDER_NATIVE ? l->u.mask : 0;
}

/// AVCodecContext.get_format callback that picks VideoToolbox when the decoder
/// offers it and otherwise FFmpeg's default software choice.
enum AVPixelFormat reel_get_format_videotoolbox(AVCodecContext *s, const enum AVPixelFormat *fmt);

/// AVIOInterruptCB callback: FFmpeg abandons blocking reads and connects while *opaque (an int) is non-zero.
int reel_interrupt_callback(void *opaque);
void reel_interrupt_store(int *flag, int value);
int reel_interrupt_load(const int *flag);
/// Sets or clears single bits, without touching the others.
void reel_interrupt_mark(int *flag, int bits);
void reel_interrupt_unmark(int *flag, int bits);

/// A local file that libavformat sees as ending at `limit` bytes: an AVI whose index is damaged is opened with the index cut off,
/// which libavformat then treats like any AVI without an index (it reads the chunks in order and finds keyframes itself).
typedef struct ReelLimitedFile ReelLimitedFile;
AVIOContext *reel_limited_file_open(const char *path, int64_t limit, ReelLimitedFile **handle);
void reel_limited_file_close(AVIOContext **io, ReelLimitedFile *handle);

/// What came last of a film on a server stays in memory: going back in it, or beginning it again for another sound track or other subtitles, asks
/// nobody. A film is told by its first bytes and needs a server that says its size and can begin anywhere; lists, pages, stations and broadcasts are
/// not touched. All calls come from the thread that reads.
///
/// NULL: `inner` is used as it is. Else the context to read in its place, to which `inner` belongs until `reel_kept_close` gives it back.
AVIOContext *reel_kept_open(AVIOContext *inner);
/// Nonzero for a context of `reel_kept_open`; the calls below do nothing for any other.
int reel_kept_is(AVIOContext *io);
/// The most that is kept (never less than the 32 MB it starts with).
void reel_kept_limit(AVIOContext *io, int64_t bytes);
/// What is kept is let go: the server was connected to anew, and may have another file.
void reel_kept_forget(AVIOContext *io);
/// The bytes that came from the server (for any other context: the bytes it has read).
int64_t reel_kept_received(AVIOContext *io);
/// Asks the server for one byte, far from where it was read last. 1: it answered.
int reel_kept_answers(AVIOContext *io);
/// Frees the keeper with all it holds and returns the context to close. NULL: `io` is no keeper.
AVIOContext *reel_kept_close(AVIOContext *io);

/// Installs a quiet log level (warnings only) once.
void reel_configure_logging(int level);

/// 1 when the bundled TLS library was told never to read a configuration file (done when this module loads), 0 when this FFmpeg has no such library, -1 when it refused.
int reel_tls_library_locked(void);
/// A function of the TLS library FFmpeg brought along (never one of the system's libraries of the same name); NULL when there is none.
void *reel_tls_library_symbol(const char *name);

// MARK: - Projection and 3D tags (Reel/Engine/Projection)

#include <libavutil/spherical.h>
#include <libavutil/stereo3d.h>

/// The stream's spherical mapping; returns 0 when it has none. projection is an AVSphericalProjection; yaw/pitch are degrees.
static inline int reel_stream_spherical(const AVStream *st, int *projection, double *yaw, double *pitch) {
    const AVPacketSideData *sd = av_packet_side_data_get(st->codecpar->coded_side_data, st->codecpar->nb_coded_side_data, AV_PKT_DATA_SPHERICAL);
    if (!sd || sd->size < sizeof(AVSphericalMapping)) return 0;
    const AVSphericalMapping *m = (const AVSphericalMapping *)sd->data;
    *projection = (int)m->projection;
    *yaw = m->yaw / 65536.0;
    *pitch = m->pitch / 65536.0;
    return 1;
}

/// The stream's stereo 3D tag; returns 0 when it has none. type is an AVStereo3DType; invert is nonzero when the right eye comes first.
static inline int reel_stream_stereo3d(const AVStream *st, int *type, int *invert) {
    const AVPacketSideData *sd = av_packet_side_data_get(st->codecpar->coded_side_data, st->codecpar->nb_coded_side_data, AV_PKT_DATA_STEREO3D);
    if (!sd || sd->size < sizeof(AVStereo3D)) return 0;
    const AVStereo3D *s = (const AVStereo3D *)sd->data;
    *type = (int)s->type;
    *invert = (s->flags & AV_STEREO3D_FLAG_INVERT) != 0;
    return 1;
}

static const int REEL_SPHERICAL_EQUIRECTANGULAR = AV_SPHERICAL_EQUIRECTANGULAR;
static const int REEL_SPHERICAL_CUBEMAP = AV_SPHERICAL_CUBEMAP;
static const int REEL_SPHERICAL_HALF_EQUIRECTANGULAR = AV_SPHERICAL_HALF_EQUIRECTANGULAR;
static const int REEL_SPHERICAL_FISHEYE = AV_SPHERICAL_FISHEYE;
static const int REEL_STEREO3D_SIDEBYSIDE = AV_STEREO3D_SIDEBYSIDE;
static const int REEL_STEREO3D_TOPBOTTOM = AV_STEREO3D_TOPBOTTOM;

/// Receives every FFmpeg message that passes the current level, one complete line at a time. `subsystem` is the
/// name of the FFmpeg component that wrote it ("h264", "matroska,webm" ...), `message` has no trailing newline.
typedef void (*ReelLogSink)(int level, const char *subsystem, const char *message);

/// Routes FFmpeg's log through `sink` (the lines still go to stderr as before). Safe to call more than once.
void reel_log_install(ReelLogSink sink);

/// Writes one line to FFmpeg's log at `level` (for the log tests and the cost measurement; av_log itself is variadic).
void reel_log_emit(int level, const char *message);

/// Copies `in_path` to `out_path` packet for packet (nothing is decoded) with the container tags `keys[i]` = `values[i]` set (an empty
/// value removes the tag) and the cover picture kept (`cover_mode` 0), removed (1) or replaced by `cover` (2, JPEG or PNG given by
/// `cover_codec_id`). `packet_counts[o]` and `source_index[o]` (the input stream written as output stream `o`, -1 for a new cover) have
/// room for `max_streams` entries; `*stream_count` receives the output's stream count. Returns 0 or a negative AVERROR with `error`
/// filled in. Sets `*cancel` from another thread to stop it.
int reel_remux_edit(const char *in_path, const char *out_path,
                    const char **keys, const char **values, int edit_count,
                    int cover_mode, const uint8_t *cover, size_t cover_size, int cover_codec_id, int cover_width, int cover_height,
                    volatile int *cancel, void (*progress)(double, void *), void *progress_context,
                    int64_t *packet_counts, int *source_index, int max_streams, int *stream_count,
                    char *error, size_t error_size,
                    int chapter_count, const int64_t *chapter_starts_ms, const int64_t *chapter_ends_ms, const char **chapter_titles);

/// Planar pictures into the two-plane layouts the display takes, keeping every code. `count` is the number of samples of one plane.
void reel_interleave_u16(const uint16_t *u, const uint16_t *v, uint16_t *uv, int count, int shift);
void reel_shift_u16(const uint16_t *source, uint16_t *destination, int count, int shift);
/// Deep planar RGB into luma and interleaved Cb, Cr (4:4:4), rounded once. `matrix` is three rows of offset, red, green, blue; results are clamped to
/// `maximum` and then moved up by `shift`.
void reel_rgb_to_yuv444_u16(const uint16_t *g, const uint16_t *b, const uint16_t *r, uint16_t *y, uint16_t *uv, int count, const float matrix[12], int maximum, int shift);

#endif
