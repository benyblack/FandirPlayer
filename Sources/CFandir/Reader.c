#include "CFandir.h"
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <libavcodec/avcodec.h>
#include <libavcodec/bsf.h>
#include <libavformat/avformat.h>
#include <libavutil/error.h>
#include <libavutil/time.h>
#include <libswresample/swresample.h>

struct FPReader {
    atomic_bool cancelled;
    AVFormatContext *format;
    AVCodecContext *decoder;
    AVBSFContext *filter;
    SwrContext *resampler;
    AVPacket *packet;
    AVFrame *frame;
    uint8_t *pcm;
    int pcm_capacity, channels;
    bool surround;
    int video, audio, kind, rate;
    bool draining, live, retryable, local, secure, opened, checked_fields, fields;
    int subtitle, corrupt;
    int64_t deadline;
    FPTimeline timelines[2];
    int64_t origin;
    int64_t audio_anchor_us, audio_samples;
    bool audio_anchored;
    char error[160];
};

static int fail(FPReader *r, int code, const char *context) {
    r->retryable = r->live && !r->local &&
        (code == AVERROR(EIO) || code == AVERROR(ECONNRESET) || code == AVERROR(EPIPE) ||
         code == AVERROR(ETIMEDOUT) || code == AVERROR(ECONNREFUSED) || code == AVERROR_EXIT ||
         code == AVERROR_HTTP_SERVER_ERROR || code == AVERROR_EOF || code == AVERROR_INVALIDDATA);
    char detail[AV_ERROR_MAX_STRING_SIZE] = {0};
    av_strerror(code, detail, sizeof(detail));
    snprintf(r->error, sizeof(r->error), "%s (%s)", context, detail);
    return code;
}

#define CHECK(expr, message) do { int result_ = (expr); if (result_ < 0) return fail(r, result_, message); } while (0)

static int interrupted(void *context) {
    FPReader *r = context;
    return atomic_load(&r->cancelled) || (r->deadline && av_gettime_relative() > r->deadline);
}

FPReader *fp_create(void) {
    FPReader *r = calloc(1, sizeof(*r));
    if (r) {
        atomic_init(&r->cancelled, false);
        r->subtitle = r->audio = r->video = -1;
    }
    return r;
}

void fp_cancel(FPReader *r) { atomic_store(&r->cancelled, true); }
const char *fp_error(const FPReader *r) { return r->error; }
int fp_has_audio(const FPReader *r) { return r->decoder != NULL; }

void fp_destroy(FPReader *r) {
    if (!r) return;
    swr_free(&r->resampler);
    av_freep(&r->pcm);
    av_frame_free(&r->frame);
    av_packet_free(&r->packet);
    av_bsf_free(&r->filter);
    avcodec_free_context(&r->decoder);
    avformat_close_input(&r->format);
    free(r);
}

int fp_video_width(const FPReader *r) { return r->format->streams[r->video]->codecpar->width; }
int fp_video_height(const FPReader *r) { return r->format->streams[r->video]->codecpar->height; }
int64_t fp_duration_us(const FPReader *r) { return r->format->duration; }
int fp_discontinuities(const FPReader *r) { return r->timelines[0].jumps + r->timelines[1].jumps; }
int fp_corrupt_packets(const FPReader *r) { return r->corrupt; }
int fp_retryable(const FPReader *r) { return r->retryable; }
int fp_stream_count(const FPReader *r) { return (int)r->format->nb_streams; }
void fp_enable_surround(FPReader *r) { r->surround = true; }
int fp_audio_index(const FPReader *r) { return r->audio; }

int fp_track_kind(const FPReader *r, int index) {
    if (index < 0 || index >= fp_stream_count(r)) return 0;
    AVCodecParameters *par = r->format->streams[index]->codecpar;
    if (par->codec_type == AVMEDIA_TYPE_AUDIO && avcodec_find_decoder(par->codec_id)) return FP_PCM;
    if (par->codec_id == AV_CODEC_ID_SUBRIP || par->codec_id == AV_CODEC_ID_WEBVTT ||
        par->codec_id == AV_CODEC_ID_TEXT || par->codec_id == AV_CODEC_ID_MOV_TEXT) return FP_TEXT;
    return 0;
}

const char *fp_language(const FPReader *r, int index) {
    if (!fp_track_kind(r, index)) return NULL;
    const AVDictionaryEntry *e = av_dict_get(r->format->streams[index]->metadata, "language", NULL, 0);
    return e ? e->value : "und";
}

int fp_seek(FPReader *r, int64_t us) {
    if (us < 0 || r->live) return fail(r, AVERROR(EINVAL), "Invalid seek");
    int64_t start = r->origin == AV_NOPTS_VALUE ? 0 : r->origin;
    int64_t target = av_sat_add64(start, us);
    r->deadline = av_gettime_relative() + 15000000;
    CHECK(avformat_seek_file(r->format, -1, INT64_MIN, target, target, 0), "Seek");
    av_bsf_flush(r->filter);
    if (r->decoder) avcodec_flush_buffers(r->decoder);
    swr_free(&r->resampler);
    r->draining = r->audio_anchored = false;
    return 0;
}

// Enforce the input's protocol boundary for every HLS child request too.
static int open_io(AVFormatContext *f, AVIOContext **pb, const char *url, int flags, AVDictionary **options) {
    FPReader *r = f->opaque;
    if (!r || (flags & AVIO_FLAG_WRITE)) return AVERROR(EACCES);
    if (r->local) {
        if (r->opened || url[0] != '/') return AVERROR(EACCES);
    } else if (strncmp(url, "https://", 8) && (r->secure || strncmp(url, "http://", 7))) {
        return AVERROR(EACCES);
    }
    r->opened = true;
    AVDictionary *opts = NULL;
    if (options) av_dict_copy(&opts, *options, 0);
    av_dict_set(&opts, "tls_verify", "1", 0);
    av_dict_set(&opts, "rw_timeout", "10000000", 0);
    av_dict_set(&opts, "protocol_whitelist", r->local ? "file" :
                (r->secure ? "https,tls,tcp" : "http,https,tls,tcp"), 0);
    int rc = avio_open2(pb, url, flags, &f->interrupt_callback, &opts);
    if (options) { av_dict_free(options); *options = opts; }
    else av_dict_free(&opts);
    return rc;
}

static int open_source(FPReader *r, const char *source, bool live) {
    if (!source || r->packet) return fail(r, AVERROR(EINVAL), "Invalid input");
    bool local = source[0] == '/';
    bool https = !strncmp(source, "https://", 8);
    if (!local && !https && strncmp(source, "http://", 7))
        return fail(r, AVERROR(EINVAL), "Unsupported URL scheme");
    r->local = local;
    r->live = live;
    r->secure = https;
    r->deadline = av_gettime_relative() + 15000000;
    r->format = avformat_alloc_context();
    r->packet = av_packet_alloc();
    r->frame = av_frame_alloc();
    if (!r->format || !r->packet || !r->frame) return fail(r, AVERROR(ENOMEM), "Allocate reader");
    r->format->opaque = r;
    r->format->io_open = open_io;
    r->format->interrupt_callback = (AVIOInterruptCB){interrupted, r};
    AVDictionary *options = NULL;
    av_dict_set(&options, "protocol_whitelist", local ? "file" :
                (https ? "https,tls,tcp" : "http,https,tls,tcp"), 0);
    av_dict_set(&options, "tls_verify", "1", 0);
    av_dict_set(&options, "rw_timeout", "10000000", 0);
    av_dict_set(&options, "analyzeduration", live ? "150000" : "1500000", 0);
    if (live) {
        av_dict_set(&options, "probesize", "524288", 0);
        // Presentation uses packet timestamps. Do not wait for an FPS
        // estimate or scan the end of a nominally seekable live transport.
        av_dict_set(&options, "fpsprobesize", "0", 0);
        av_dict_set(&options, "skip_estimate_duration_from_pts", "1", 0);
        // TS probes AAC again even when its program table identifies it.
        // Bound this per-stream lookahead independently of aggregate bitrate.
        av_dict_set(&options, "max_probe_packets", "3", 0);
    }
    int status = avformat_open_input(&r->format, source, NULL, &options);
    av_dict_free(&options);
    CHECK(status, "Open input");
    AVFormatContext *f = r->format;
    CHECK(avformat_find_stream_info(f, NULL), "Read stream information");
    r->origin = f->start_time;
    r->video = av_find_best_stream(f, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    CHECK(r->video, "Find video");
    AVStream *video = f->streams[r->video];
    switch (video->codecpar->codec_id) {
        case AV_CODEC_ID_H264: r->kind = FP_H264; break;
        case AV_CODEC_ID_HEVC: r->kind = FP_HEVC; break;
        default: return fail(r, AVERROR_DECODER_NOT_FOUND, "Expected H.264 or HEVC");
    }
    const AVBitStreamFilter *bsf = av_bsf_get_by_name(
        r->kind == FP_H264 ? "h264_mp4toannexb" : "hevc_mp4toannexb");
    if (!bsf) return fail(r, AVERROR_BSF_NOT_FOUND, "Missing Annex B filter");
    CHECK(av_bsf_alloc(bsf, &r->filter), "Allocate video filter");
    CHECK(avcodec_parameters_copy(r->filter->par_in, video->codecpar), "Read video format");
    r->filter->time_base_in = video->time_base;
    CHECK(av_bsf_init(r->filter), "Initialize video filter");
    int audio = av_find_best_stream(f, AVMEDIA_TYPE_AUDIO, -1, r->video, NULL, 0);
    if (fp_track_kind(r, audio) != FP_PCM) {
        for (int i = 0; i < fp_stream_count(r); i++)
            if (fp_track_kind(r, i) == FP_PCM) { audio = i; break; }
    }
    if (audio == AVERROR_STREAM_NOT_FOUND) return 0;
    if (audio < 0) return fail(r, AVERROR_DECODER_NOT_FOUND, "Unsupported audio");
    return fp_select(r, audio, -1);
}

int fp_select(FPReader *r, int index, int subtitle) {
    if ((index != -1 && fp_track_kind(r, index) != FP_PCM) ||
        (subtitle != -1 && fp_track_kind(r, subtitle) != FP_TEXT))
        return fail(r, AVERROR(EINVAL), "Unsupported audio or subtitle");
    AVFormatContext *f = r->format;
    r->subtitle = subtitle;
    if (r->audio == index) return 0;
    avcodec_free_context(&r->decoder);
    swr_free(&r->resampler);
    r->audio_anchored = false;
    r->audio = index;
    if (index == -1) return 0;
    AVStream *audio = f->streams[r->audio];
    const AVCodec *codec = avcodec_find_decoder(audio->codecpar->codec_id);
    if (!codec) return fail(r, AVERROR_DECODER_NOT_FOUND, "Unsupported audio");
    r->decoder = avcodec_alloc_context3(codec);
    if (!r->decoder) return fail(r, AVERROR(ENOMEM), "Allocate audio decoder");
    CHECK(avcodec_parameters_to_context(r->decoder, audio->codecpar), "Read audio format");
    r->decoder->pkt_timebase = audio->time_base;
    CHECK(avcodec_open2(r->decoder, codec, NULL), "Open audio decoder");
    return 0;
}

int fp_open(FPReader *r, const char *source) { return open_source(r, source, false); }
int fp_open_live(FPReader *r, const char *source) { return open_source(r, source, true); }

static int64_t timestamp(FPReader *r, int stream, int64_t pts) {
    int64_t time = av_rescale_q(pts, r->format->streams[stream]->time_base, AV_TIME_BASE_Q);
    if (r->origin == AV_NOPTS_VALUE) r->origin = time;
    return av_sat_sub64(time, r->origin);
}

static int emit_audio(FPReader *r, FPSample *s, bool reconfigured) {
    AVFrame *frame = r->frame;
    if (frame->sample_rate <= 0 ||
        frame->nb_samples <= 0 || frame->nb_samples > INT_MAX / 12)
        return fail(r, AVERROR_INVALIDDATA, "Invalid audio frame");
    // MPEG-TS can pack several AAC frames behind one PES timestamp. Count
    // samples from the last real anchor so rounding never accumulates.
    if (frame->pts != AV_NOPTS_VALUE) {
        r->audio_anchor_us = timestamp(r, r->audio, frame->pts);
        r->audio_samples = 0;
        r->audio_anchored = true;
    }
    if (!r->audio_anchored) return 0;
    if (r->rate && r->rate != frame->sample_rate) swr_free(&r->resampler);
    if (!r->resampler) {
        // Only preserve surround when the input speakers are identified.
        // swresample maps side/back variants and folds 7.1 into the side pair.
        r->channels = r->surround && frame->ch_layout.nb_channels >= 6 &&
                      frame->ch_layout.order != AV_CHANNEL_ORDER_UNSPEC ? 6 : 2;
        AVChannelLayout layout = r->channels == 6 ? (AVChannelLayout)AV_CHANNEL_LAYOUT_5POINT1
                                                  : (AVChannelLayout)AV_CHANNEL_LAYOUT_STEREO;
        r->rate = frame->sample_rate;
        CHECK(swr_alloc_set_opts2(&r->resampler, &layout, AV_SAMPLE_FMT_S16, r->rate,
                                  &frame->ch_layout, frame->format, r->rate, 0, NULL), "Configure PCM");
        CHECK(swr_init(r->resampler), "Initialize PCM");
    }
    // Stable AAC and AC-3 frames reuse the same storage. Keep capacity
    // separate from the emitted length when the frame size changes.
    int bytes = frame->nb_samples * 2 * r->channels;
    if (bytes > r->pcm_capacity) {
        uint8_t *larger = av_realloc(r->pcm, (size_t)bytes);
        if (!larger) return fail(r, AVERROR(ENOMEM), "Allocate PCM");
        r->pcm = larger;
        r->pcm_capacity = bytes;
    }
    AVFrame output = {0};
    output.ch_layout = r->channels == 6 ? (AVChannelLayout)AV_CHANNEL_LAYOUT_5POINT1
                                       : (AVChannelLayout)AV_CHANNEL_LAYOUT_STEREO;
    output.format = AV_SAMPLE_FMT_S16;
    output.sample_rate = r->rate;
    output.data[0] = r->pcm;
    output.extended_data = output.data;
    output.linesize[0] = bytes;
    output.nb_samples = frame->nb_samples;
    int rc = swr_convert_frame(r->resampler, &output, frame);
    if (rc == AVERROR_INPUT_CHANGED && !reconfigured) {
        swr_free(&r->resampler);
        return emit_audio(r, s, true);
    }
    CHECK(rc, "Convert PCM");
    int64_t offset = av_rescale(r->audio_samples, AV_TIME_BASE, r->rate);
    r->audio_samples += output.nb_samples;
    *s = (FPSample){ .kind = FP_PCM, .data = r->pcm, .size = output.nb_samples * 2 * r->channels,
                     .channels = r->channels,
                     .sample_rate = r->rate, .pts_us = av_sat_add64(r->audio_anchor_us, offset),
                     .duration_us = av_rescale(output.nb_samples, AV_TIME_BASE, r->rate) };
    return 1;
}

// Segment demuxers sometimes omit field order, even when each access
// unit is a single field. Inspect one random access unit before selecting
// a platform decoder. FFmpeg owns the padded, Annex B packet.
static bool field_coded(FPReader *r, const AVCodecParameters *par, const AVPacket *p) {
    if (par->field_order > AV_FIELD_PROGRESSIVE) return true;
    if (r->kind != FP_H264 || r->checked_fields || !(p->flags & AV_PKT_FLAG_KEY) ||
        par->field_order != AV_FIELD_UNKNOWN) return r->fields;
    r->checked_fields = true;
    AVCodecParserContext *parser = av_parser_init(AV_CODEC_ID_H264);
    AVCodecContext *context = avcodec_alloc_context3(NULL);
    if (parser && context) {
        uint8_t *out;
        int size;
        parser->flags |= PARSER_FLAG_COMPLETE_FRAMES;
        int used = av_parser_parse2(parser, context, &out, &size, p->data, p->size, p->pts, p->dts, p->pos);
        if (used >= 0)
            r->fields = parser->picture_structure == AV_PICTURE_STRUCTURE_TOP_FIELD ||
                        parser->picture_structure == AV_PICTURE_STRUCTURE_BOTTOM_FIELD ||
                        parser->field_order > AV_FIELD_PROGRESSIVE;
    }
    if (parser) av_parser_close(parser);
    avcodec_free_context(&context);
    return r->fields;
}

static int read_sample(FPReader *r, FPSample *s) {
    r->deadline = av_gettime_relative() + 12000000;
    AVPacket *p = r->packet;
    while (!interrupted(r)) {
        if (r->decoder) {
            int rc = avcodec_receive_frame(r->decoder, r->frame);
            if (rc == 0) {
                int emitted = emit_audio(r, s, false);
                if (emitted == 0) continue;
                return emitted;
            }
            if (rc == AVERROR_EOF) return 0;
            if (rc != AVERROR(EAGAIN)) return fail(r, rc, "Decode audio");
        }
        if (r->draining) return 0;
        av_packet_unref(p);
        int rc = av_read_frame(r->format, p);
        if (rc == AVERROR_EOF) {
            r->draining = true;
            if (r->decoder) CHECK(avcodec_send_packet(r->decoder, NULL), "Drain audio");
            continue;
        }
        CHECK(rc, "Read stream");
        if (p->flags & AV_PKT_FLAG_CORRUPT) {
            r->corrupt++;
            continue;
        }
        if (p->stream_index == r->subtitle) {
            if (p->pts == AV_NOPTS_VALUE || p->size <= 0 || p->size > 65536) continue;
            AVStream *st = r->format->streams[r->subtitle];
            int offset = st->codecpar->codec_id == AV_CODEC_ID_MOV_TEXT ? 2 : 0;
            if (p->size <= offset) continue;
            int length = offset ? (p->data[0] << 8) + p->data[1] : p->size;
            if (length <= 0 || length > p->size - offset) continue;
            *s = (FPSample){ .kind = FP_TEXT, .data = p->data + offset, .size = length,
                .pts_us = timestamp(r, r->subtitle, p->pts),
                .duration_us = av_rescale_q(p->duration, st->time_base, AV_TIME_BASE_Q) };
            return 1;
        }
        if (p->stream_index == r->audio) {
            int sent = avcodec_send_packet(r->decoder, p);
            if (sent == AVERROR_INVALIDDATA && r->live) { r->corrupt++; continue; }
            CHECK(sent, "Submit audio");
        } else if (p->stream_index == r->video) {
            if (p->pts == AV_NOPTS_VALUE) continue;
            // Each mp4toannexb filter returns exactly one access unit per input.
            CHECK(av_bsf_send_packet(r->filter, p), "Submit video");
            CHECK(av_bsf_receive_packet(r->filter, p), "Convert video");
            const AVCodecParameters *par = r->format->streams[r->video]->codecpar;
            *s = (FPSample){ .interlaced = field_coded(r, par, p),
                             .reorder_depth = par->video_delay, .kind = r->kind, .data = p->data, .size = p->size,
                             .key_frame = !!(p->flags & AV_PKT_FLAG_KEY),
                             .pts_us = timestamp(r, r->video, p->pts),
                             .duration_us = av_rescale_q(p->duration, r->filter->time_base_out, AV_TIME_BASE_Q) };
            return 1;
        }
    }
    return fail(r, AVERROR_EXIT, "Cancelled");
}


int fp_read(FPReader *r, FPSample *s) {
    int result = read_sample(r, s);
    if (result > 0 && s->kind != FP_TEXT) {
        if (s->pts_us < -INT64_C(1000000000000000) || s->pts_us > INT64_C(1000000000000000))
            return fail(r, AVERROR_INVALIDDATA, "Invalid timestamp");
        if (r->live) s->pts_us = fp_timeline(&r->timelines[s->kind == FP_PCM], s->pts_us, s->duration_us);
    }
    return result;
}
