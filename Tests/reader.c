#include "CFandir.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    for (int i = 1; i < argc; ++i) {
        FPReader *r = fp_create();
        if (fp_open(r, argv[i]) < 0) {
            fprintf(stderr, "%s\n", fp_error(r));
            return 1;
        }
        FPSample s;
        int audio = 0, video = 0, key = 0, signal = 0, rc;
        int64_t audio_end = 0, video_end = 0;
        while ((rc = fp_read(r, &s)) > 0) {
            assert(s.size > 0 && s.data && s.pts_us > -500000);
            if (s.kind == FP_PCM) {
                assert(s.sample_rate > 0 && s.size % 4 == 0);
                assert(s.pts_us >= audio_end - 2000);
                audio_end = s.pts_us + s.duration_us;
                for (int j = 0; j < s.size && !signal; ++j) signal |= s.data[j];
                audio++;
            } else {
                assert(s.kind == FP_H264 || s.kind == FP_HEVC);
                assert(s.size >= 4 && !s.data[0] && !s.data[1] &&
                       (s.data[2] == 1 || (!s.data[2] && s.data[3] == 1)));
                key += s.key_frame;
                if (s.pts_us + s.duration_us > video_end) video_end = s.pts_us + s.duration_us;
                video++;
            }
        }
        if (rc < 0) fprintf(stderr, "%s\n", fp_error(r));
        printf("%s: %d video, %d audio, end delta %lld us\n", argv[i], video, audio,
               (long long)(video_end - audio_end));
        assert(rc == 0 && key > 0 && video > 10);
        if (fp_has_audio(r)) assert(signal && audio > 10 && llabs(video_end - audio_end) < 150000);
        fp_destroy(r);
        r = fp_create();
        fp_cancel(r);
        int opened = fp_open(r, argv[i]);
        assert(opened < 0 || fp_read(r, &s) < 0);
        fp_destroy(r);
    }
    FPReader *bad = fp_create();
    assert(fp_open(bad, "unsupported://example") < 0);
    fp_destroy(bad);
    return 0;
}
