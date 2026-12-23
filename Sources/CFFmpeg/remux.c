#include "shim.h"
#include <string.h>
#include <strings.h>
#include <stdio.h>
#include <stdlib.h>

// Stream-copy remux with edited container tags and an optional new cover picture. Everything is copied packet for packet (no decoding,
// no re-encoding); the output is written to a path beside the original and only the caller decides whether it replaces anything.

static int is_cover_stream(const AVStream *st) {
    if (st->disposition & AV_DISPOSITION_ATTACHED_PIC) return 1;
    if (st->codecpar->codec_type == AVMEDIA_TYPE_ATTACHMENT) {
        AVDictionaryEntry *mime = av_dict_get(st->metadata, "mimetype", NULL, 0);
        AVDictionaryEntry *name = av_dict_get(st->metadata, "filename", NULL, 0);
        if (mime && mime->value && strncasecmp(mime->value, "image/", 6) == 0) {
            if (!name || !name->value) return 1;
            return strncasecmp(name->value, "cover", 5) == 0 || strncasecmp(name->value, "poster", 6) == 0 || strncasecmp(name->value, "folder", 6) == 0;
        }
    }
    return 0;
}

static void set_error(char *error, size_t size, const char *what, int code) {
    if (!error || size == 0) return;
    char text[128] = "";
    if (code < 0) av_strerror(code, text, sizeof text);
    snprintf(error, size, code < 0 ? "%s: %s" : "%s", what, text);
}

#define DAMAGED_TEXT "This file is damaged or cut short, so its details cannot be edited safely"

static int copy_chapters(AVFormatContext *ic, AVFormatContext *oc) {
    if (ic->nb_chapters == 0) return 0;
    AVChapter **list = av_calloc(ic->nb_chapters, sizeof(*list));
    if (!list) return AVERROR(ENOMEM);
    for (unsigned i = 0; i < ic->nb_chapters; i++) {
        AVChapter *chapter = av_mallocz(sizeof(*chapter));
        if (!chapter) { for (unsigned j = 0; j < i; j++) { av_dict_free(&list[j]->metadata); av_free(list[j]); } av_free(list); return AVERROR(ENOMEM); }
        chapter->id = ic->chapters[i]->id;
        chapter->time_base = ic->chapters[i]->time_base;
        chapter->start = ic->chapters[i]->start;
        chapter->end = ic->chapters[i]->end;
        av_dict_copy(&chapter->metadata, ic->chapters[i]->metadata, 0);
        list[i] = chapter;
    }
    oc->chapters = list;
    oc->nb_chapters = ic->nb_chapters;
    return 0;
}

static int make_chapters(AVFormatContext *oc, int count, const int64_t *starts, const int64_t *ends, const char **titles) {
    if (count <= 0) return 0;
    if (!starts || !ends) return AVERROR(EINVAL);
    AVChapter **list = av_calloc(count, sizeof(*list));
    if (!list) return AVERROR(ENOMEM);
    for (int i = 0; i < count; i++) {
        AVChapter *chapter = av_mallocz(sizeof(*chapter));
        if (!chapter) { for (int j = 0; j < i; j++) { av_dict_free(&list[j]->metadata); av_free(list[j]); } av_free(list); return AVERROR(ENOMEM); }
        chapter->id = i + 1;
        chapter->time_base = (AVRational){1, 1000};
        chapter->start = starts[i];
        chapter->end = ends[i] > starts[i] ? ends[i] : starts[i];
        if (titles && titles[i] && titles[i][0]) av_dict_set(&chapter->metadata, "title", titles[i], 0);
        list[i] = chapter;
    }
    oc->chapters = list;
    oc->nb_chapters = count;
    return 0;
}

int reel_remux_edit(const char *in_path, const char *out_path,
                    const char **keys, const char **values, int edit_count,
                    int cover_mode, const uint8_t *cover, size_t cover_size, int cover_codec_id, int cover_width, int cover_height,
                    volatile int *cancel, void (*progress)(double, void *), void *progress_context,
                    int64_t *packet_counts, int *source_index, int max_streams, int *stream_count,
                    char *error, size_t error_size,
                    int chapter_count, const int64_t *chapter_starts_ms, const int64_t *chapter_ends_ms, const char **chapter_titles) {
    AVFormatContext *ic = NULL, *oc = NULL;
    AVPacket *pkt = NULL;
    int *map = NULL;
    unsigned known = 0;
    AVDictionary *open_options = NULL;
    int ret = 0;
    int header_written = 0;
    int out_count = 0;

    ic = avformat_alloc_context();
    if (!ic) { set_error(error, error_size, "Out of memory", AVERROR(ENOMEM)); return AVERROR(ENOMEM); }
    ic->interrupt_callback.callback = reel_interrupt_callback;
    ic->interrupt_callback.opaque = (void *)cancel;
    av_dict_set(&open_options, "protocol_whitelist", "file", 0);
    ret = avformat_open_input(&ic, in_path, NULL, &open_options);
    av_dict_free(&open_options);
    if (ret < 0) { set_error(error, error_size, DAMAGED_TEXT, 0); return ret; }
    ret = avformat_find_stream_info(ic, NULL);
    if (ret < 0) { set_error(error, error_size, DAMAGED_TEXT, 0); goto end; }

    ret = avformat_alloc_output_context2(&oc, NULL, NULL, out_path);
    if (ret < 0 || !oc) { set_error(error, error_size, "This file type cannot be written", ret < 0 ? ret : AVERROR(EINVAL)); if (ret >= 0) ret = AVERROR(EINVAL); goto end; }
    oc->interrupt_callback.callback = reel_interrupt_callback;
    oc->interrupt_callback.opaque = (void *)cancel;

    // Only the streams known now have an entry in `map`: a transport stream can gain one in the middle of the file.
    known = ic->nb_streams;
    map = av_malloc_array(known ? known : 1, sizeof(*map));
    if (!map) { ret = AVERROR(ENOMEM); set_error(error, error_size, "Out of memory", ret); goto end; }
    if ((int)ic->nb_streams + 1 > max_streams) { ret = AVERROR(EINVAL); set_error(error, error_size, "This file has too many streams to edit", 0); goto end; }

    for (unsigned i = 0; i < ic->nb_streams; i++) {
        AVStream *st = ic->streams[i];
        map[i] = -1;
        if (cover_mode != 0 && is_cover_stream(st)) continue;   // the old cover goes (removed or replaced)
        // An MP4's chapter track is read as chapters and the discarded track is not copied: the muxer writes a new one from the chapter list.
        if (st->discard == AVDISCARD_ALL && ic->iformat && strstr(ic->iformat->name, "mov") && st->codecpar->codec_type != AVMEDIA_TYPE_VIDEO
            && st->codecpar->codec_type != AVMEDIA_TYPE_AUDIO && ic->nb_chapters > 0) continue;
        AVStream *os = avformat_new_stream(oc, NULL);
        if (!os) { ret = AVERROR(ENOMEM); set_error(error, error_size, "Out of memory", ret); goto end; }
        ret = avcodec_parameters_copy(os->codecpar, st->codecpar);
        if (ret < 0) { set_error(error, error_size, "Could not copy a stream", ret); goto end; }
        // Keep the codec tag only when the new file's format accepts it for this codec (as ffmpeg itself does).
        unsigned tag = os->codecpar->codec_tag;
        if (!oc->oformat->codec_tag || av_codec_get_id(oc->oformat->codec_tag, tag) == os->codecpar->codec_id
            || av_codec_get_tag(oc->oformat->codec_tag, os->codecpar->codec_id) == 0)
            os->codecpar->codec_tag = tag;
        else
            os->codecpar->codec_tag = 0;
        os->time_base = st->time_base;
        os->avg_frame_rate = st->avg_frame_rate;
        os->r_frame_rate = st->r_frame_rate;
        os->disposition = st->disposition;
        ret = av_dict_copy(&os->metadata, st->metadata, 0);
        if (ret < 0) { set_error(error, error_size, "Could not copy stream tags", ret); goto end; }
        map[i] = os->index;
        if (source_index) source_index[os->index] = (int)i;
    }
    out_count = oc->nb_streams;

    // A new cover: a picture stream (an attachment in Matroska).
    int cover_stream = -1;
    int cover_as_attachment = cover_mode == 2 && strcmp(oc->oformat->name, "matroska") == 0;
    if (cover_mode == 2) {
        AVStream *os = avformat_new_stream(oc, NULL);
        if (!os) { ret = AVERROR(ENOMEM); set_error(error, error_size, "Out of memory", ret); goto end; }
        os->codecpar->codec_id = cover_codec_id;
        os->codecpar->width = cover_width;
        os->codecpar->height = cover_height;
        os->time_base = (AVRational){1, 90000};
        if (cover_as_attachment) {
            os->codecpar->codec_type = AVMEDIA_TYPE_ATTACHMENT;
            os->codecpar->extradata = av_mallocz(cover_size + AV_INPUT_BUFFER_PADDING_SIZE);
            if (!os->codecpar->extradata) { ret = AVERROR(ENOMEM); set_error(error, error_size, "Out of memory", ret); goto end; }
            memcpy(os->codecpar->extradata, cover, cover_size);
            os->codecpar->extradata_size = (int)cover_size;
            av_dict_set(&os->metadata, "filename", cover_codec_id == AV_CODEC_ID_PNG ? "cover.png" : "cover.jpg", 0);
            av_dict_set(&os->metadata, "mimetype", cover_codec_id == AV_CODEC_ID_PNG ? "image/png" : "image/jpeg", 0);
        } else {
            os->codecpar->codec_type = AVMEDIA_TYPE_VIDEO;
            os->codecpar->format = cover_codec_id == AV_CODEC_ID_PNG ? AV_PIX_FMT_RGB24 : AV_PIX_FMT_YUVJ420P;
            os->disposition = AV_DISPOSITION_ATTACHED_PIC;
            av_dict_set(&os->metadata, "title", "Cover", 0);
            av_dict_set(&os->metadata, "comment", "Cover (front)", 0);
        }
        cover_stream = os->index;
        if (source_index) source_index[os->index] = -1;
        out_count = oc->nb_streams;
    }
    if (stream_count) *stream_count = out_count;

    av_dict_copy(&oc->metadata, ic->metadata, 0);
    for (int i = 0; i < edit_count; i++) {
        if (values[i] && values[i][0]) av_dict_set(&oc->metadata, keys[i], values[i], 0);
        else av_dict_set(&oc->metadata, keys[i], NULL, 0);
    }
    // Ogg keeps its tags (Vorbis comments) with the stream, not the container: the first stream gets the edits too.
    if (oc->nb_streams > 0 && (strstr(oc->oformat->name, "ogg") || strstr(oc->oformat->name, "opus"))) {
        for (int i = 0; i < edit_count; i++) {
            if (values[i] && values[i][0]) av_dict_set(&oc->streams[0]->metadata, keys[i], values[i], 0);
            else av_dict_set(&oc->streams[0]->metadata, keys[i], NULL, 0);
        }
    }
    // chapter_count < 0 keeps the file's own chapters; 0 or more replaces them with the given list (milliseconds).
    if (chapter_count < 0) ret = copy_chapters(ic, oc);
    else ret = make_chapters(oc, chapter_count, chapter_starts_ms, chapter_ends_ms, chapter_titles);
    if (ret < 0) { set_error(error, error_size, "Could not write the chapters", ret); goto end; }

    if (!(oc->oformat->flags & AVFMT_NOFILE)) {
        ret = avio_open(&oc->pb, out_path, AVIO_FLAG_WRITE);
        if (ret < 0) { set_error(error, error_size, "Could not create the temporary file", ret); goto end; }
    }
    ret = avformat_write_header(oc, NULL);
    if (ret < 0) { set_error(error, error_size, "This file's format cannot hold all of its streams", ret); goto end; }
    header_written = 1;

    pkt = av_packet_alloc();
    if (!pkt) { ret = AVERROR(ENOMEM); set_error(error, error_size, "Out of memory", ret); goto end; }

    // Pictures first: the old cover as it was (nothing is re-encoded), then the new one.
    if (cover_mode == 0) {
        for (unsigned i = 0; i < ic->nb_streams; i++) {
            AVStream *st = ic->streams[i];
            if (!(st->disposition & AV_DISPOSITION_ATTACHED_PIC) || st->attached_pic.size <= 0 || map[i] < 0) continue;
            AVPacket *pic = av_packet_alloc();
            if (!pic) { ret = AVERROR(ENOMEM); goto end; }
            av_packet_ref(pic, &st->attached_pic);
            pic->stream_index = map[i];
            pic->pts = pic->dts = 0;
            ret = av_interleaved_write_frame(oc, pic);
            av_packet_free(&pic);
            if (ret < 0) { set_error(error, error_size, "Could not write the cover picture", ret); goto end; }
        }
    }
    if (cover_stream >= 0 && !cover_as_attachment) {
        AVPacket *pic = av_packet_alloc();
        if (!pic || av_new_packet(pic, (int)cover_size) < 0) { av_packet_free(&pic); ret = AVERROR(ENOMEM); set_error(error, error_size, "Out of memory", ret); goto end; }
        memcpy(pic->data, cover, cover_size);
        pic->stream_index = cover_stream;
        pic->flags |= AV_PKT_FLAG_KEY;
        pic->pts = pic->dts = 0;
        ret = av_interleaved_write_frame(oc, pic);
        av_packet_free(&pic);
        if (ret < 0) { set_error(error, error_size, "Could not write the new cover picture", ret); goto end; }
    }

    double total = ic->duration > 0 ? (double)ic->duration / AV_TIME_BASE : 0;
    int64_t last_report = 0;
    double last_end = 0;       // the furthest moment any copied packet reaches, to notice a file that stops short of its own length
    while (1) {
        if (cancel && *cancel) { ret = AVERROR_EXIT; set_error(error, error_size, "Cancelled", 0); goto end; }
        ret = av_read_frame(ic, pkt);
        if (ret == AVERROR_EOF) { ret = 0; break; }
        if (ret < 0) {
            if (ret == AVERROR_EXIT) set_error(error, error_size, "Cancelled", 0);
            else { set_error(error, error_size, DAMAGED_TEXT, 0); ret = AVERROR_INVALIDDATA; }
            goto end;
        }
        if (pkt->flags & AV_PKT_FLAG_CORRUPT) { av_packet_unref(pkt); set_error(error, error_size, DAMAGED_TEXT, 0); ret = AVERROR_INVALIDDATA; goto end; }
        int index = pkt->stream_index;
        if (index < 0 || (unsigned)index >= known || map[index] < 0) { av_packet_unref(pkt); continue; }
        AVStream *ist = ic->streams[index];
        AVStream *ost = oc->streams[map[index]];
        if (progress && total > 0 && pkt->dts != AV_NOPTS_VALUE) {
            double seconds = (double)pkt->dts * av_q2d(ist->time_base);
            int64_t tick = (int64_t)(seconds / total * 200);
            if (tick != last_report) { last_report = tick; progress(seconds / total > 1 ? 1 : (seconds / total < 0 ? 0 : seconds / total), progress_context); }
        }
        if (!(ist->disposition & AV_DISPOSITION_ATTACHED_PIC) && ist->codecpar->codec_type != AVMEDIA_TYPE_ATTACHMENT) {
            int64_t stamp = pkt->pts != AV_NOPTS_VALUE ? pkt->pts : pkt->dts;
            if (stamp != AV_NOPTS_VALUE) {
                double end = (double)(stamp + (pkt->duration > 0 ? pkt->duration : 0)) * av_q2d(ist->time_base);
                if (end > last_end) last_end = end;
            }
        }
        av_packet_rescale_ts(pkt, ist->time_base, ost->time_base);
        pkt->pos = -1;
        pkt->stream_index = ost->index;
        if (packet_counts) packet_counts[ost->index]++;
        ret = av_interleaved_write_frame(oc, pkt);
        if (ret < 0) { set_error(error, error_size, "Could not write the new file", ret); goto end; }
    }
    // The file ended long before the length it announces: it was cut short (a download that stopped, a copy that did not finish).
    if (total > 0 && last_end > 0 && total - last_end > (total * 0.05 > 1.0 ? total * 0.05 : 1.0)) {
        set_error(error, error_size, DAMAGED_TEXT, 0);
        ret = AVERROR_INVALIDDATA;
        goto end;
    }
    ret = av_write_trailer(oc);
    header_written = 0;
    if (ret < 0) { set_error(error, error_size, "Could not finish the new file", ret); goto end; }
    if (progress) progress(1.0, progress_context);

end:
    if (ret < 0 && header_written) av_write_trailer(oc);
    av_packet_free(&pkt);
    if (oc) {
        if (!(oc->oformat->flags & AVFMT_NOFILE) && oc->pb) avio_closep(&oc->pb);
        avformat_free_context(oc);
    }
    avformat_close_input(&ic);
    av_free(map);
    return ret < 0 ? ret : 0;
}
