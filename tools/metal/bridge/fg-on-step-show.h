// The bridge's half of WINMAC_METALFX_FG_ON_STEP (fg-on-step.h): the switch, the limit and the lock.
#pragma once
#include "fg-on-step.h"

static OnStep on_step_state;
static os_unfair_lock on_step_lock = OS_UNFAIR_LOCK_INIT;

// Seconds of a frame at the title's limit (WINMAC_FRAME_RATE) while the switch is on, else 0. `ab`: on and off by turns of
// eight seconds, to compare the two in one drive.
static double on_step_frame(u64 now)
{
    static double frame = -1;
    static int turns;
    if (frame < 0) {
        const char *e = getenv("WINMAC_METALFX_FG_ON_STEP"), *r = getenv("WINMAC_FRAME_RATE");
        double rate = r ? atof(r) : 0;
        turns = e && !strcmp(e, "ab");
        frame = e && (turns || !strcmp(e, "1")) && rate > 0 && on_step_steps(1 / rate) ? 1 / rate : 0;
        if (e && strcmp(e, "0")) fprintf(stderr, "winmac_metal: made pictures keep their step of the screen (WINMAC_METALFX_FG_ON_STEP)%s\n",
                                         frame > 0 ? "" : ": not at this WINMAC_FRAME_RATE");
    }
    return turns && now / 8000000000ull % 2 ? 0 : frame;
}

// The made picture of `frame_id` is ready: when to show it (seconds of the host clock), 0: as soon as it can be.
static double on_step_show(id<MTLDrawable> made, u64 frame_id)
{
    u64 now = now_ns();
    double frame = on_step_frame(now), ready = (double)now / 1e9;
    if (!(frame > 0) && !on_step_state.frame) return 0;
    os_unfair_lock_lock(&on_step_lock);
    double at = on_step_at(&on_step_state, frame_id, ready, frame);
    int early = on_step_state.early;
    double least = on_step_state.least;
    os_unfair_lock_unlock(&on_step_lock);
    if (pace_on()) fprintf(stderr, "pace32 step frame=%llu on=%d now_ns=%llu wait_us=%lld early=%d least_us=%llu\n",
                           frame_id, frame > 0, now, at > 0 ? (long long)((at - ready) * 1e6) : -1, early, (u64)(least * 1e6));
    [made addPresentedHandler:^(id<MTLDrawable> shown) {
        os_unfair_lock_lock(&on_step_lock);
        on_step_shown(&on_step_state, frame_id, ready, shown.presentedTime, at > 0);
        os_unfair_lock_unlock(&on_step_lock);
    }];
    return at;
}
