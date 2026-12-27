#include "CFandir.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <libavcodec/avcodec.h>
#include <libavfilter/avfilter.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>

// Keep decoding and deinterlacing separate from demux and platform surfaces.
// The decoder puts B-frames in presentation order. BWDIF produces one output
// per field, including the last pair when the decoder and graph are drained.
struct FPFields {
    AVCodecContext *decoder;
    AVFilterGraph *graph;
    AVFilterContext *source, *sink;
    AVFrame *decoded, *output;
    AVPacket *packet;
    int drained;
};

void fp_fields_destroy(FPFields *v) {
    if (!v) return;
    avfilter_graph_free(&v->graph);
    avcodec_free_context(&v->decoder);
    av_packet_free(&v->packet);
    av_frame_free(&v->decoded);
    av_frame_free(&v->output);
    free(v);
}

FPFields *fp_fields_create(void) {
    const AVCodec *codec = avcodec_find_decoder(AV_CODEC_ID_H264);
    if (!codec) return NULL;
    FPFields *v = calloc(1, sizeof(*v));
    if (!v) return NULL;
    v->decoder = avcodec_alloc_context3(codec);
    v->decoded = av_frame_alloc();
    v->output = av_frame_alloc();
    v->packet = av_packet_alloc();
    if (v->decoder && v->decoded && v->output && v->packet) {
        v->decoder->pkt_timebase = AV_TIME_BASE_Q;
        v->decoder->thread_count = 3;
        v->decoder->thread_type = FF_THREAD_SLICE;
        if (avcodec_open2(v->decoder, codec, NULL) >= 0) return v;
    }
    fp_fields_destroy(v);
    return NULL;
}

#define TRY(expr) do { int rc_ = (expr); if (rc_ < 0) return rc_; } while (0)

static int setup(FPFields *v) {
    AVFrame *frame = v->decoded;
    if (frame->format != AV_PIX_FMT_YUV420P || (frame->width | frame->height) & 1)
        return AVERROR(ENOSYS);
    v->graph = avfilter_graph_alloc();
    if (!v->graph) return AVERROR(ENOMEM);
    v->graph->nb_threads = 3;
    AVFilterContext *filter = NULL;
    char config[160];
    snprintf(config, sizeof(config), "video_size=%dx%d:pix_fmt=%d:time_base=1/%d:pixel_aspect=1/1",
             frame->width, frame->height, frame->format, AV_TIME_BASE);
    TRY(avfilter_graph_create_filter(&v->source, avfilter_get_by_name("buffer"), "in", config, NULL, v->graph));
    TRY(avfilter_graph_create_filter(&filter, avfilter_get_by_name("bwdif"), "fields",
                                     "mode=send_field:parity=auto:deint=interlaced", NULL, v->graph));
    TRY(avfilter_graph_create_filter(&v->sink, avfilter_get_by_name("buffersink"), "out", NULL, NULL, v->graph));
    TRY(avfilter_link(v->source, 0, filter, 0));
    TRY(avfilter_link(filter, 0, v->sink, 0));
    return avfilter_graph_config(v->graph, NULL);
}

int fp_fields_send(FPFields *v, const FPSample *s) {
    if (!s) return avcodec_send_packet(v->decoder, NULL);
    if (s->kind != FP_H264 || !s->data || s->size <= 0) return AVERROR(EINVAL);
    AVPacket *packet = v->packet;
    // The sample is borrowed. Give the decoder a padded, reference-counted copy.
    int rc = av_new_packet(packet, s->size);
    if (rc >= 0) {
        memcpy(packet->data, s->data, s->size);
        packet->pts = s->pts_us;
        packet->duration = s->duration_us;
        rc = avcodec_send_packet(v->decoder, packet);
    }
    av_packet_unref(packet);
    return rc;
}

int fp_fields_receive(FPFields *v, FPPicture *p) {
    AVFrame *out = v->output;
    av_frame_unref(out);
    for (;;) {
        if (v->sink) {
            int rc = av_buffersink_get_frame(v->sink, out);
            if (rc == 0) {
                if (out->pts == AV_NOPTS_VALUE || out->format != AV_PIX_FMT_YUV420P)
                    return AVERROR_INVALIDDATA;
                AVRational tb = av_buffersink_get_time_base(v->sink);
                *p = (FPPicture){ .width = out->width, .height = out->height,
                    .pts_us = av_rescale_q(out->pts, tb, AV_TIME_BASE_Q),
                    .duration_us = av_rescale_q(out->duration, tb, AV_TIME_BASE_Q),
                    .full_range = out->color_range == AVCOL_RANGE_JPEG,
                    .bt709 = out->colorspace == AVCOL_SPC_BT709 };
                return 1;
            }
            if (rc == AVERROR_EOF) return 0;
            if (rc != AVERROR(EAGAIN)) return rc;
        }
        if (v->drained) return 0;
        int rc = avcodec_receive_frame(v->decoder, v->decoded);
        if (rc == AVERROR(EAGAIN)) return 0;
        if (rc == AVERROR_EOF) {
            v->drained = 1;
            if (v->source) TRY(av_buffersrc_add_frame_flags(v->source, NULL, 0));
            continue;
        }
        TRY(rc);
        if (!v->source) TRY(setup(v));
        TRY(av_buffersrc_add_frame_flags(v->source, v->decoded, 0));
    }
}

int fp_fields_copy_nv12(FPFields *v, uint8_t *y, int ys, uint8_t *uv, int uvs) {
    AVFrame *f = v->output;
    if (!f->data[0] || !y || !uv || ys < f->width || uvs < f->width) return AVERROR(EINVAL);
    if (ys == f->width && f->linesize[0] == ys) {
        memcpy(y, f->data[0], (size_t)ys * f->height);
    } else {
        for (int row = 0; row < f->height; ++row)
            memcpy(y + (size_t)row * ys, f->data[0] + (ptrdiff_t)row * f->linesize[0], f->width);
    }
    for (int row = 0; row < f->height / 2; ++row) {
        uint8_t *dst = uv + (size_t)row * uvs;
        const uint8_t *u = f->data[1] + (ptrdiff_t)row * f->linesize[1];
        const uint8_t *w = f->data[2] + (ptrdiff_t)row * f->linesize[2];
        for (int x = 0; x < f->width / 2; ++x) {
            dst[2*x] = u[x];
            dst[2*x+1] = w[x];
        }
    }
    return 0;
}
