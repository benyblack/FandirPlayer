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
    int video, audio, kind, rate;
    bool draining;
    int64_t origin;
    int64_t audio_anchor_us, audio_samples;
    bool audio_anchored;
    char error[160];
};

static int fail(FPReader *r, int code, const char *context) {
    char detail[AV_ERROR_MAX_STRING_SIZE] = {0};
    av_strerror(code, detail, sizeof(detail));
    snprintf(r->error, sizeof(r->error), "%s (%s)", context, detail);
    return code;
}

#define CHECK(expr, message) do { int result_ = (expr); if (result_ < 0) return fail(r, result_, message); } while (0)

static int interrupted(void *context) {
    FPReader *r = context;
    return atomic_load(&r->cancelled);
}

FPReader *fp_create(void) {
    FPReader *r = calloc(1, sizeof(*r));
    if (r) {
        atomic_init(&r->cancelled, false);
        r->audio = r->video = -1;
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

static int open_source(FPReader *r, const char *source, bool live) {
    if (!source || r->packet) return fail(r, AVERROR(EINVAL), "Invalid input");
    bool local = source[0] == '/';
    bool https = !strncmp(source, "https://", 8);
    if (!local && !https && strncmp(source, "http://", 7))
        return fail(r, AVERROR(EINVAL), "Unsupported URL scheme");
    r->format = avformat_alloc_context();
    r->packet = av_packet_alloc();
    r->frame = av_frame_alloc();
    if (!r->format || !r->packet || !r->frame) return fail(r, AVERROR(ENOMEM), "Allocate reader");
    r->format->interrupt_callback = (AVIOInterruptCB){interrupted, r};
    AVDictionary *options = NULL;
    av_dict_set(&options, "protocol_whitelist", local ? "file" :
                (https ? "https,tls,tcp" : "http,https,tls,tcp"), 0);
    av_dict_set(&options, "tls_verify", "1", 0);
    av_dict_set(&options, "rw_timeout", "10000000", 0);
    av_dict_set(&options, "analyzeduration", live ? "300000" : "1500000", 0);
    if (live) {
        av_dict_set(&options, "probesize", "524288", 0);
        av_dict_set(&options, "fpsprobesize", "3", 0);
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
    r->audio = av_find_best_stream(f, AVMEDIA_TYPE_AUDIO, -1, r->video, NULL, 0);
    if (r->audio == AVERROR_STREAM_NOT_FOUND) return 0;
    CHECK(r->audio, "Find audio");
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

static int emit_audio(FPReader *r, FPSample *s) {
    AVFrame *frame = r->frame;
    if (frame->sample_rate <= 0 ||
        frame->nb_samples <= 0 || frame->nb_samples > INT_MAX / 4)
        return fail(r, AVERROR_INVALIDDATA, "Invalid audio frame");
    // MPEG-TS can pack several AAC frames behind one PES timestamp. Count
    // samples from the last real anchor so rounding never accumulates.
    if (frame->pts != AV_NOPTS_VALUE) {
        r->audio_anchor_us = timestamp(r, r->audio, frame->pts);
        r->audio_samples = 0;
        r->audio_anchored = true;
    }
    if (!r->audio_anchored) return 0;
    if (!r->resampler) {
        AVChannelLayout stereo = AV_CHANNEL_LAYOUT_STEREO;
        r->rate = frame->sample_rate;
        CHECK(swr_alloc_set_opts2(&r->resampler, &stereo, AV_SAMPLE_FMT_S16, r->rate,
                                  &frame->ch_layout, frame->format, r->rate, 0, NULL), "Configure stereo");
        CHECK(swr_init(r->resampler), "Initialize stereo");
    }
    CHECK(av_reallocp(&r->pcm, (size_t)frame->nb_samples * 4), "Allocate PCM");
    AVFrame output = {0};
    output.ch_layout = (AVChannelLayout)AV_CHANNEL_LAYOUT_STEREO;
    output.format = AV_SAMPLE_FMT_S16;
    output.sample_rate = r->rate;
    output.data[0] = r->pcm;
    output.extended_data = output.data;
    output.linesize[0] = frame->nb_samples * 4;
    output.nb_samples = frame->nb_samples;
    CHECK(swr_convert_frame(r->resampler, &output, frame), "Convert stereo");
    int64_t offset = av_rescale(r->audio_samples, AV_TIME_BASE, r->rate);
    r->audio_samples += output.nb_samples;
    *s = (FPSample){ .kind = FP_PCM, .data = r->pcm, .size = output.nb_samples * 4,
                     .sample_rate = r->rate, .pts_us = av_sat_add64(r->audio_anchor_us, offset),
                     .duration_us = av_rescale(output.nb_samples, AV_TIME_BASE, r->rate) };
    return 1;
}

int fp_read(FPReader *r, FPSample *s) {
    AVPacket *p = r->packet;
    while (!interrupted(r)) {
        if (r->decoder) {
            int rc = avcodec_receive_frame(r->decoder, r->frame);
            if (rc == 0) {
                int emitted = emit_audio(r, s);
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
        if (p->stream_index == r->audio) {
            CHECK(avcodec_send_packet(r->decoder, p), "Submit audio");
        } else if (p->stream_index == r->video) {
            if (p->pts == AV_NOPTS_VALUE) continue;
            // Each mp4toannexb filter returns exactly one access unit per input.
            CHECK(av_bsf_send_packet(r->filter, p), "Submit video");
            CHECK(av_bsf_receive_packet(r->filter, p), "Convert video");
            const AVCodecParameters *par = r->format->streams[r->video]->codecpar;
            *s = (FPSample){ .interlaced = par->field_order > AV_FIELD_PROGRESSIVE,
                             .reorder_depth = par->video_delay, .kind = r->kind, .data = p->data, .size = p->size,
                             .key_frame = !!(p->flags & AV_PKT_FLAG_KEY),
                             .pts_us = timestamp(r, r->video, p->pts),
                             .duration_us = av_rescale_q(p->duration, r->filter->time_base_out, AV_TIME_BASE_Q) };
            return 1;
        }
    }
    return fail(r, AVERROR_EXIT, "Cancelled");
}
