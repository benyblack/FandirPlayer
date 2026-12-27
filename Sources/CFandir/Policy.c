#include "CFandir.h"
#include <limits.h>

// Accumulate short intervals before measuring a deficit. A demuxer can
// return several frames in one burst. Never charge time blocked on the
// consumer to the network. The peak decays by 50 ms per second delivered.
void fp_delivery(FPBufferPolicy *p, int64_t wall_us, int64_t video_us, int blocked) {
    if (wall_us < 0 || video_us < 0) return;
    if (video_us > 2000000) video_us = 2000000;
    p->delivered_us += video_us;
    if (blocked) {
        p->window_wall_us = p->window_video_us = 0;
        return;
    }
    p->window_wall_us += wall_us > 2000000 ? 2000000 : wall_us;
    p->window_video_us += video_us;
    if (p->window_video_us < 250000 && p->window_wall_us < 250000) return;
    int64_t deficit = p->window_wall_us - p->window_video_us;
    int64_t decayed = p->jitter_us - p->window_video_us / 20;
    p->jitter_us = deficit > decayed ? deficit : decayed;
    if (p->jitter_us < 0) p->jitter_us = 0;
    if (p->jitter_us > 400000) p->jitter_us = 400000;
    p->window_wall_us = p->window_video_us = 0;
}

int fp_hold(FPBufferPolicy *p, int playing, int64_t ahead_us, int64_t queued_us,
            int empty, int full, int closed) {
    if (p->holding) {
        // A blocked read may only reveal the size of the outage when the
        // first packet returns. Finish building that reserve before resuming.
        if (p->jitter_us > p->target_us) p->target_us = p->jitter_us;
        if (closed || full || queued_us >= p->target_us) {
            p->holding = 0;
            p->recovery_at_us = p->delivered_us;
        }
    } else if (playing && !closed && !full && empty && ahead_us <= 15000) {
        if (p->holds < INT_MAX) p->holds++;
        // Keep lifetime diagnostics separate from recent starvation. Every
        // 12 seconds of uninterrupted media retires one level of pressure.
        int64_t stable = (p->delivered_us - p->recovery_at_us) / 12000000;
        p->pressure = stable >= p->pressure ? 0 : p->pressure - (int)stable;
        if (p->pressure < 3) p->pressure++;
        p->target_us = 220000 + (p->pressure - 1) * 340000 + p->jitter_us;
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
