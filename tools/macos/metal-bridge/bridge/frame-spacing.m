// The spacing of presented frames when frames are made between the real ones.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

#include "frame-pace.h"
#include "fg-spacing.h"

static FGSpacing spacing;
static int spacing_slow; // presenting thread, under submit_lock
static os_unfair_lock spacing_lock = OS_UNFAIR_LOCK_INIT;
static BOOL spacing_enabled(void)
{
    static dispatch_once_t once;
    static BOOL on;
    dispatch_once(&once, ^{
        const char *v = getenv("WINMAC_METALFX_FG_SPACING");
        on = v && !strcmp(v, "1");
    });
    return on;
}

// Handlers may arrive out of order. Each pair owns its timestamps and
// neither handler retains a drawable. Only the second callback updates state.
static double spacing_pair(id<MTLDrawable> generated, id<MTLDrawable> real, u64 frame, double dt, BOOL reset)
{
    double target = fmin(0.030, fmax(0.004, dt * 0.5));
    os_unfair_lock_lock(&spacing_lock);
    double delay = spacing_delay(&spacing, target, reset);
    u64 epoch = spacing.epoch;
    os_unfair_lock_unlock(&spacing_lock);
    __block double first = 0, second = 0;
    void (^sample)(double, BOOL) = ^(double time, BOOL is_real) {
        os_unfair_lock_lock(&spacing_lock);
        if (is_real) second = time; else first = time;
        if (first && second) spacing_sample(&spacing, epoch, frame, target, first, second);
        os_unfair_lock_unlock(&spacing_lock);
    };
    [generated addPresentedHandler:^(id<MTLDrawable> d) { sample(d.presentedTime, NO); }];
    [real addPresentedHandler:^(id<MTLDrawable> d) { sample(d.presentedTime, YES); }];
    return delay;
}
