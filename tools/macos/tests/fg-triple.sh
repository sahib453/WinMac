#!/bin/sh
# WINMAC_METALFX_FG_FACTOR=3 without a display and without title files: the clock its three pictures go by, and the
# projection at one and two thirds of the way against pictures computed for those times.
set -eu
cd "$(dirname "$0")/../../.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/winmac-triple.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
clang -std=c11 -Wall -Werror -I. -x c -o "$tmp/clock" - <<'C'
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include "tools/metal/bridge/fg-triple-clock.h"
#define NEAR(a, b) (fabs((a) - (b)) < 1e-9)
int main(void) {
    const double dt = 1 / 30.0;
    double due[3], last = 0;
    FG3Clock c = {0};
    // Even frames: evenly spaced, in order, and no delay beyond the lead.
    for (int n = 0; n < 300; n++) {
        double ready = 100 + n * dt;
        fg3_plan(&c, ready, dt, 3, due);
        assert(NEAR(due[0], ready + FG3_LEAD) && NEAR(due[1] - due[0], dt / 3) && NEAR(due[2] - due[1], dt / 3));
        assert(!last || NEAR(due[0] - last, dt / 3));
        last = due[2];
    }
    // Frames that come up to 3 ms early or late: never before they are ready, always in order, the wait bounded, and no
    // step further from a third of the frame than the lateness itself.
    srand(7);
    c = (FG3Clock){0}; last = 0;
    for (int n = 0; n < 3000; n++) {
        double ready = 200 + n * dt + 0.006 * ((double)rand() / RAND_MAX - 0.5);
        fg3_plan(&c, ready, dt, 3, due);
        assert(due[0] >= ready + FG3_LEAD - 1e-9 && due[0] - ready < FG3_LEAD + 0.010);
        assert(!last || (due[0] > last && fabs(due[0] - last - dt / 3) < 0.0061));
        last = due[2];
    }
    // A hitch of 200 ms: the clock moves back, and the delay is not kept.
    fg3_plan(&c, 400, dt, 3, due); fg3_plan(&c, 400.2, dt, 3, due);
    assert(NEAR(due[0], 400.2 + FG3_LEAD));
    // A wait of a whole frame left behind, then a frame that comes early: no picture is due before the one before it, and
    // the wait is gone within a second.
    c = (FG3Clock){.next = 450 + FG3_LEAD + dt}; last = 0;
    for (int n = 0; n < 30; n++) {
        double ready = 450 + n * dt - (n == 3 ? 0.007 : 0);
        fg3_plan(&c, ready, dt, 3, due);
        assert(!last || due[0] - last > dt / 3 * 0.6);
        last = due[2];
    }
    assert(due[0] - (450 + 29 * dt) < FG3_LEAD + FG3_SLACK + dt / 3);
    // Such a wait, and one picture alone after three (a cut): not due with the last of them.
    c = (FG3Clock){0};
    fg3_plan(&c, 480, dt, 3, due); last = due[2];
    fg3_plan(&c, 480 - 2 * dt, dt, 1, due);
    assert(due[0] - last > dt / 3 * 0.6);
    // A frame time that halves at once (60 a second after 30): the wait goes back towards the slack within four seconds.
    c = (FG3Clock){0};
    fg3_plan(&c, 500, dt, 3, due);
    for (int n = 1; n < 240; n++) { fg3_plan(&c, 500 + n / 60.0, 1 / 60.0, 3, due); assert(n == 1 || due[2] - due[0] < 1 / 60.0); }
    assert(due[0] - (500 + 239 / 60.0) < FG3_LEAD + FG3_SLACK + 0.002);
    // Far ahead (the title's clock stood still): afresh. One made picture, or none, spread over the frame as well.
    c = (FG3Clock){.next = 900};
    fg3_plan(&c, 600, dt, 2, due);
    assert(NEAR(due[0], 600 + FG3_LEAD) && NEAR(due[1] - due[0], dt / 2));
    fg3_plan(&c, 600 + dt, dt, 1, due);
    assert(NEAR(due[0], 600 + dt + FG3_LEAD) && NEAR(c.next, due[0] + dt));
    // Frame times no title has do not stretch a frame over seconds.
    c = (FG3Clock){0}; fg3_plan(&c, 1, 9, 3, due); assert(due[2] < 1.2);
    c = (FG3Clock){0}; fg3_plan(&c, 1, NAN, 3, due); assert(isfinite(due[2]) && due[2] < 1.1);
    assert(!fg3_stale(1.0, 1.0, dt, 3) && !fg3_stale(1.008, 1.0, dt, 3) && fg3_stale(1.010, 1.0, dt, 3));
    puts("clock passed");
}
C
"$tmp/clock"
# The real presenter of tools/metal/bridge/fg-triple.h with a layer that counts: which frames it shows, and whose textures are whose.
cat > "$tmp/line.m" <<'OBJC'
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <assert.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <unistd.h>
typedef unsigned long long u64;
@interface Counted : CAMetalLayer { @public _Atomic int asked; useconds_t slow; }
@end
@implementation Counted
- (id<CAMetalDrawable>)nextDrawable { atomic_fetch_add(&asked, 1); usleep(slow); return [super nextDrawable]; }
@end
static id<MTLDevice> device;
static Counted *layer;
static _Atomic u64 errors, *error_word = &errors;
static _Atomic int resident;
static void make_resident(id<MTLAllocation> a) { (void)a; atomic_fetch_add(&resident, 1); }
static void unresident(id<MTLAllocation> a) { (void)a; atomic_fetch_sub(&resident, 1); }
static int pace_on(void) { return 0; }
static void pace_display(id<CAMetalDrawable> d, u64 frame, int made) { (void)d; (void)frame; (void)made; }
static _Atomic int fg_hud_active_factor = 0;
#include "tools/metal/bridge/fg-triple.h"
static void idle(void) { dispatch_sync(fg3_line, ^{}); }
int main(void) { @autoreleasepool {
    device = MTLCreateSystemDefaultDevice();
    layer = [Counted layer];
    layer.device = device; layer.pixelFormat = MTLPixelFormatBGRA8Unorm; layer.drawableSize = CGSizeMake(64, 32);
    id<MTLSharedEvent> ev = [device newSharedEvent];
    const double dt = 1 / 30.0;
    assert(fg3_on());
    // Drawn: all three are shown and the set is free again.
    int set = fg3_take();
    WinMacFG3Writes *w = fg3_sets[set].writes;
    assert(set == 0 && resident == 4);
    fg3_writes(w); fg3_writes(w); fg3_submit(set, 2, ev, 1, 5, dt, 1, NO);
    fg3_written(w, NO); fg3_written(w, NO); ev.signaledValue = 1;
    idle(); assert(layer->asked == 3);
    fg3_drain(); [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    // The recovery of a queue raises the event for a frame it gave up: not shown, and its textures are not the next frame's.
    layer->asked = 0;
    set = fg3_take(); w = fg3_sets[set].writes;
    id<MTLTexture> before = fg3_sets[set].tex[0];
    fg3_writes(w); fg3_submit(set, 2, ev, 2, 5, dt, 2, NO); ev.signaledValue = 2;
    idle(); assert(!layer->asked && !fg3_sets[set].tex[0] && resident == 4);
    assert(fg3_take() == set && fg3_sets[set].tex[0] != before && resident == 8);
    fg3_written(w, NO); assert(resident == 4); // (a late write is over: now they go)
    fg3_written(fg3_sets[set].writes, NO); fg3_give_up(set); assert(fg3_sets[set].tex[0]); // nothing was written: kept
    // Never done at all, and a write that failed: not shown either.
    set = fg3_take(); w = fg3_sets[set].writes;
    fg3_writes(w); fg3_submit(set, 2, ev, 99, 1, dt, 3, NO); idle(); assert(!layer->asked); fg3_written(w, NO);
    set = fg3_take(); w = fg3_sets[set].writes;
    fg3_writes(w); fg3_submit(set, 2, ev, 3, 5, dt, 4, NO); fg3_written(w, YES); ev.signaledValue = 3;
    idle(); assert(!layer->asked);
    // A drawable that comes late: the made pictures whose time went by are left out, the real one is shown.
    layer->slow = 60000;
    set = fg3_take(); w = fg3_sets[set].writes;
    fg3_submit(set, 2, ev, 3, 5, dt, 5, YES);
    idle(); assert(layer->asked == 2); layer->slow = 0;
    fg3_drain(); [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
    printf("%d not reported as shown\n", atomic_load(&fg3_showing));
    // The ordinary way waits for what is on its way to the display, and not for ever.
    fg3_used = 1; atomic_store(&fg3_showing, 1);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_MSEC), dispatch_get_global_queue(0, 0), ^{ atomic_store(&fg3_showing, 0); });
    double from = CACurrentMediaTime(); fg3_drain(); double took = CACurrentMediaTime() - from; printf("drained in %.3f s\n", took); assert(took > 0.05 && took < 0.19);
    fg3_used = 1; atomic_store(&fg3_showing, 1);
    from = CACurrentMediaTime(); fg3_drain(); took = CACurrentMediaTime() - from; assert(took > 0.19 && took < 1);
    // A frame that waits for a GPU that hangs, and a drawable that does not come: neither holds the ordinary way up, and
    // neither is shown after it has taken over.
    atomic_store(&fg3_showing, 0); layer->asked = 0;
    set = fg3_take(); w = fg3_sets[set].writes;
    fg3_writes(w); fg3_submit(set, 2, ev, 99, 20, dt, 6, NO);
    from = CACurrentMediaTime(); fg3_drain(); took = CACurrentMediaTime() - from; assert(took < 0.35);
    idle(); assert(CACurrentMediaTime() - from < 0.5 && !layer->asked); fg3_written(w, NO);
    layer->slow = 600000;
    set = fg3_take(); w = fg3_sets[set].writes;
    fg3_submit(set, 2, ev, 3, 5, dt, 7, YES);
    from = CACurrentMediaTime(); fg3_drain(); took = CACurrentMediaTime() - from; assert(took < 0.35);
    idle(); assert(layer->asked == 1 && !atomic_load(&fg3_showing)); layer->slow = 0;
    set = fg3_take(); assert(set >= 0); fg3_submit(set, 2, ev, 3, 5, dt, 8, YES); idle(); assert(layer->asked == 4); // and on again
    // Copies that fail: a new queue twice, then the ordinary way.
    NSError *bad = [NSError errorWithDomain:MTLCommandBufferErrorDomain code:MTLCommandBufferErrorTimeout userInfo:nil];
    for (int i = 0; i < 3; i++) { assert(fg3_on()); id q = fg3_queue; fg3_copy_failed(bad); idle(); assert(fg3_queue && fg3_queue != q); }
    assert(!fg3_on() && errors == 3);
    puts("presenter passed");
} return 0; }
OBJC
/usr/bin/clang -fobjc-arc -Wall -Werror -Wno-unused-function -mmacosx-version-min=15.0 -I. -framework Metal -framework QuartzCore -framework Foundation "$tmp/line.m" -o "$tmp/line"
WINMAC_METALFX_FG_FACTOR=3 MTL_DEBUG_LAYER=1 "$tmp/line"
# Two pictures between two real ones have to reach the presenter by the switch alone, and one stays the default.
grep -q 'fg3_on() && mfx_fg_enabled' tools/macos/metal-bridge.sh
# No set to be had: the frame goes the ordinary way and is not lost.
grep -q 'if (triple && set3 < 0) { triple = NO; fg3_drain(); }' tools/macos/metal-bridge.sh
grep -q 'dst2 ? 1.0f / 6.0f : 0.0f' tools/metal/bridge/mtl4-fx.h
if [ "$(sw_vers -productVersion | cut -d. -f1)" -lt 26 ]; then echo 'FG factor 3: clock only (macOS 26 or newer for the rest)'; exit 0; fi
pids=
for shape in ADAPTIVE BALANCED; do for third in 1 2; do
    (
        /usr/bin/clang -O3 -Wall -Wextra -Werror -fobjc-arc "-D$shape" "-DTHIRD=$third" -mmacosx-version-min=26.0 \
            -framework Metal -framework MetalFX -framework Foundation tools/metal/fg-projection/probe.m -o "$tmp/$shape$third"
        MTL_DEBUG_LAYER=1 "$tmp/$shape$third" 0 > "$tmp/$shape$third.log" 2>&1 || { cat "$tmp/$shape$third.log" >&2; exit 1; }
    ) & pids="$pids $!"
done; done
for pid in $pids; do wait "$pid"; done
grep -h 'case=[16] rev=1 method=motion' "$tmp"/*.log
echo 'FG factor 3 checks passed'
