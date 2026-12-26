#ifndef CFANDIR_H
#define CFANDIR_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct FPReader FPReader;
enum { FP_H264 = 1, FP_HEVC = 2, FP_PCM = 3 };
typedef struct {
    int kind;
    int64_t pts_us; // Common timeline. B-frames may arrive out of presentation order.
    int64_t duration_us;
    const uint8_t *data; // Borrowed until next read or destroy.
    int size;
    int key_frame;
    int sample_rate; // PCM only: signed 16-bit, interleaved stereo, native endian.
    int interlaced; // Stream-level field order indicates interlace.
    int reorder_depth; // Decoder-reported presentation delay, zero when unknown.
} FPSample;

// One owner thread per reader. Only cancel is safe to call concurrently.
// Open once with an absolute file path or HTTP(S) URL. Destroy even on failure.
FPReader *fp_create(void);
int fp_open(FPReader *reader, const char *source);
// A shorter probe budget is opt-in. Files retain the full analysis window.
int fp_open_live(FPReader *reader, const char *source);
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
