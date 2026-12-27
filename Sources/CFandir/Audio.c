#include "CFandir.h"
#include <string.h>

// The reader emits interleaved L R C LFE Ls Rs. Keep inputs in native
// byte order without assuming that borrowed packet storage is aligned.
static int16_t fold(int front, int center, int side, int boost) {
    // Relative gains: front 1, center and side 1/sqrt(2). Double the
    // center weight for dialogue, then normalize to unity peak in Q15.
    const int f = boost ? 10498 : 13574;
    const int s = boost ? 7423 : 9597;
    int sum = front * f + center * (32768 - f - s) + side * s;
    return (int16_t)((sum + (sum < 0 ? -16384 : 16384)) / 32768);
}

int fp_mix_51(const uint8_t *input, int bytes, uint8_t *output, int capacity,
              int channels, int dialogue_boost) {
    if (!input || !output || bytes <= 0 || bytes % 12 || (channels != 2 && channels != 6)) return -1;
    int size = bytes / 12 * channels * 2;
    if (capacity < size) return -1;
    if (channels == 6 && !dialogue_boost) {
        memmove(output, input, bytes);
        return bytes;
    }
    for (int i = 0; i < bytes; i += 12) {
        int16_t sample[6];
        memcpy(sample, input + i, sizeof(sample));
        if (channels == 2) {
            // Omit the effects-only LFE. Preserve the side of each surround.
            sample[0] = fold(sample[0], sample[2], sample[4], dialogue_boost);
            sample[1] = fold(sample[1], sample[2], sample[5], dialogue_boost);
        } else {
            // Keep the center at full level. Lower the bed instead of
            // amplifying and clipping speech that already reaches full scale.
            for (int c = 0; c < 6; ++c) if (c != 2) sample[c] /= 2;
        }
        memcpy(output, sample, channels * 2);
        output += channels * 2;
    }
    return size;
}
