#ifndef CFANDIR_H
#define CFANDIR_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct FPReader FPReader;
enum { FP_H264 = 1, FP_HEVC = 2, FP_PCM = 3, FP_TEXT = 4 };
typedef struct {
    int kind;
    int64_t pts_us; // Common timeline. B-frames may arrive out of presentation order.
    int64_t duration_us;
    const uint8_t *data; // Borrowed until next read or destroy.
    int size;
    int key_frame;
    int sample_rate; // PCM only: signed 16-bit, interleaved, native endian.
    int interlaced; // Stream-level field order indicates interlace.
    int reorder_depth; // Decoder-reported presentation delay, zero when unknown.
    int channels; // PCM only: 2 or 6 (L R C LFE Ls Rs). Stereo unless opted in.
} FPSample;

// Signed 16-bit native-endian 5.1 PCM to stereo or 5.1. In-place is safe.
// Returns bytes written or -1 on invalid size, capacity or layout.
int fp_mix_51(const uint8_t *input, int bytes, uint8_t *output, int capacity,
              int channels, int dialogue_boost);

// All policy structs start zeroed. Times in microseconds except retry delay.
typedef struct {
    int holds, holding, pressure;
    int64_t jitter_us, target_us;
    int64_t window_wall_us, window_video_us, delivered_us, recovery_at_us;
} FPBufferPolicy;
void fp_delivery(FPBufferPolicy *, int64_t wall_us, int64_t video_us, int blocked);
int fp_hold(FPBufferPolicy *, int playing, int64_t ahead_us, int64_t queued_us,
            int empty, int full, int closed);
int fp_retry_ms(int failures);
typedef struct {
    int ready, jumps;
    int64_t next, out, correction;
} FPTimeline;
int64_t fp_timeline(FPTimeline *, int64_t pts, int64_t duration);

// One owner thread per reader. Only cancel is safe to call concurrently.
// Open once with an absolute file path or HTTP(S) URL. Destroy even on failure.
FPReader *fp_create(void);
int fp_open(FPReader *reader, const char *source);
// A shorter probe budget is opt-in. Files retain the full analysis window.
int fp_open_live(FPReader *reader, const char *source);
int fp_video_width(const FPReader *);
int fp_video_height(const FPReader *);
int64_t fp_duration_us(const FPReader *);
int fp_discontinuities(const FPReader *);
int fp_corrupt_packets(const FPReader *);
int fp_retryable(const FPReader *);
// Select streams after open, before reading. Text returned as UTF-8 bytes.
int fp_stream_count(const FPReader *);
int fp_track_kind(const FPReader *, int index);
const char *fp_language(const FPReader *, int index);
int fp_audio_index(const FPReader *);
int fp_select(FPReader *, int audio, int subtitle);
int fp_seek(FPReader *, int64_t us);
// Set before the first read. Mix wider layouts down to 5.1, never upmix.
void fp_enable_surround(FPReader *reader);
int fp_has_audio(const FPReader *reader);
// 1 = sample, 0 = end of stream, negative = error. Video is Annex B.
int fp_read(FPReader *reader, FPSample *sample);
const char *fp_error(const FPReader *reader);
void fp_cancel(FPReader *reader);
void fp_destroy(FPReader *reader);

// Optional portable H.264 decoder for field-coded streams. Single owner.
// Send an Annex B access unit (NULL drains), then receive until zero.
// Each returned picture is valid until the next receive or destroy.
typedef struct FPFields FPFields;
typedef struct {
    int width, height;
    int64_t pts_us, duration_us;
    int full_range, bt709;
} FPPicture;
FPFields *fp_fields_create(void);
void fp_fields_destroy(FPFields *fields);
int fp_fields_send(FPFields *fields, const FPSample *sample);
int fp_fields_receive(FPFields *fields, FPPicture *picture);
int fp_fields_copy_nv12(FPFields *fields, uint8_t *y, int y_stride, uint8_t *uv, int uv_stride);

#ifdef __cplusplus
}
#endif
#endif
