#include "CFandir.h"
#include <limits.h>

// The producer measures media time received between waits. Backpressure
// is not evidence of a slow connection. Keep a smoothed delivery deficit.
void fp_delivery(FPBufferPolicy *p, int64_t wall_us, int64_t video_us, int blocked) {
    if (blocked || wall_us <= 0 || video_us < 0) return;
    int64_t deficit = wall_us > video_us ? wall_us - video_us : 0;
    if (deficit > 600000) deficit = 600000;
    p->jitter_us = (3 * p->jitter_us + deficit) / 4;
}

int fp_hold(FPBufferPolicy *p, int playing, int64_t ahead_us, int64_t queued_us,
            int empty, int full, int closed) {
    if (p->holding) {
        if (closed || full || queued_us >= p->target_us) p->holding = 0;
    } else if (playing && !closed && empty && ahead_us <= 15000) {
        if (p->holds < INT_MAX) p->holds++;
        int level = p->holds < 3 ? p->holds : 3;
        p->target_us = level * 300000 + p->jitter_us;
        if (p->target_us > 900000) p->target_us = 900000;
        p->holding = 1;
    }
    return p->holding;
}

// Zero-based consecutive failures. A new picture alone does not reset the budget.
int fp_retry_ms(int failures) {
    return failures >= 0 && failures < 3 ? 250 << failures : -1;
}

// Each track has its own epoch. Repair large jumps relative to the expected
// next sample, retaining ordinary presentation reordering and initial A/V offset.
int64_t fp_timeline(FPTimeline *t, int64_t pts, int64_t duration) {
    if (pts < -INT64_C(1000000000000000) || pts > INT64_C(1000000000000000)) return pts;
    if (t->ready && (pts > t->next + 2000000 || pts < t->next - 2000000)) {
        t->correction = t->out - pts;
        t->jumps++;
        t->ready = 0;
    }
    int64_t adjusted = pts + t->correction;
    int64_t end = adjusted + (duration > 0 && duration < 1000000 ? duration : 0);
    if (!t->ready || end > t->out) {
        t->out = end;
        t->next = end - t->correction;
    }
    t->ready = 1;
    return adjusted;
}
