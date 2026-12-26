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
} FPSample;

// One owner thread per reader. Only cancel is safe to call concurrently.
// Open once with an absolute file path or HTTP(S) URL. Destroy even on failure.
FPReader *fp_create(void);
int fp_open(FPReader *reader, const char *source);
int fp_has_audio(const FPReader *reader);
// 1 = sample, 0 = end of stream, negative = error. Video is Annex B.
int fp_read(FPReader *reader, FPSample *sample);
const char *fp_error(const FPReader *reader);
void fp_cancel(FPReader *reader);
void fp_destroy(FPReader *reader);

#ifdef __cplusplus
}
#endif
#endif
