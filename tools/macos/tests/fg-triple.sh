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
    for (int n = 1; n < 240; n++) { fg3_plan(&c, 500 + n / 60.0, 1 / 60.0, 3, due); assert(due[2] - due[0] < 1 / 60.0); }
    assert(due[0] - (500 + 239 / 60.0) < FG3_LEAD + FG3_SLACK + 0.002);
    // Three made ones: four even steps, and no frame before the last.
    c = (FG3Clock){0}; last = 0;
    double four[4];
    for (int n = 0; n < 300; n++) {
        fg3_plan(&c, 700 + n * dt, dt, 4, four);
        for (int i = 0; i < 4; i++) { assert(!last || NEAR(four[i] - last, dt / 4)); last = four[i]; }
    }
    // Far ahead (the title's clock stood still): afresh. One made picture, or none, spread over the frame as well.
    c = (FG3Clock){.next = 900};
    fg3_plan(&c, 600, dt, 2, due);
    assert(NEAR(due[0], 600 + FG3_LEAD) && NEAR(due[1] - due[0], dt / 2));
    fg3_plan(&c, 600 + dt, dt, 1, due);
    assert(NEAR(due[0], 600 + dt + FG3_LEAD) && NEAR(c.next, due[0] + dt));
    // Frame times no title has do not stretch a frame over seconds.
    c = (FG3Clock){0}; fg3_plan(&c, 1, 9, 3, due); assert(due[2] < 1.2);
    c = (FG3Clock){0}; fg3_plan(&c, 1, NAN, 3, due); assert(isfinite(due[2]) && due[2] < 1.1);
    assert(!fg3_stale(1.0, 1.0, dt, 3) && !fg3_stale(1.010, 1.0, dt, 3) && fg3_stale(1.012, 1.0, dt, 3));
    // A queue at the display: one picture is left out after half a second of it, and none for a frame late now and then.
    FG3Behind b = {0};
    const double fine = FG3_LEAD + 0.75 * dt + FG3_SCREEN;
    for (int n = 0; n < 600; n++) assert(!fg3_behind(&b, n % 10 ? fine : fine + 0.03, dt, 4));
    int out = 0;
    for (int n = 0; n < FG3_PATIENCE; n++) out += fg3_behind(&b, fine + 0.019, dt, 4);
    assert(out == 1);
    // It does not help: ever more seldom, eight times in 100 s. Once calm for ten seconds it is as quick as before.
    for (int n = 0; n < 3000; n++) out += fg3_behind(&b, fine + 0.019, dt, 4);
    assert(out > 3 && out <= 9);
    for (int n = 0; n < FG3_CALM; n++) assert(!fg3_behind(&b, fine, dt, 4));
    assert(b.patience == FG3_PATIENCE && !fg3_behind(&b, NAN, dt, 4));
    // It helps each time: the next is left out as soon as the first was.
    b = (FG3Behind){0}; out = 0;
    for (int n = 0; n < 3 * FG3_PATIENCE; n++) out += fg3_behind(&b, fine + 0.029 - out * 0.0083, dt, 4);
    assert(out == 3);
    // The pictures after the one left out keep their steps, from the frame before to the frame after.
    c = (FG3Clock){0}; fg3_plan(&c, 800, dt, 4, four); last = four[3];
    fg3_plan(&c, 800 + dt - 0.0084, dt, 4, four); fg3_sooner(&c, 4, four);
    for (int i = 1; i < 4; i++) { assert(fabs(four[i] - last - dt / 4) < 0.0005); last = four[i]; }
    assert(NEAR(c.next - last, dt / 4));
    // A target: 80 a second from frames of 22 to 45 ms that are ready up to 6 ms early or late. After the first two seconds
    // 98 % of the steps are even to a millisecond (96 % at 120: 45 ms take more than the five there are), what they show
    // moves as far as the time between them, and the wait stays bounded.
    for (int fps = 60; fps <= 120; fps += fps == 60 ? 20 : 40) {
        FGAGrid g = {0}; FGAClock k = {0}; FGAPlan p; double d[FGA_MOST];
        const double step = 1.0 / fps;
        double t = 0, world = 0, shown = 0, seen = 0, most = 0; int many = 0, odd = 0, off = 0;
        for (int n = 0; n < 6000; n++) {
            const double len = 0.0335 + 0.0115 * sin(n / 40.0);
            t += len;
            fga_grid(&g, len, len, step, &p);
            fga_due(&k, 1000 + t + 0.012 * ((double)rand() / RAND_MAX), &p, d);
            assert(p.count >= 1 && p.count <= FGA_MOST);
            for (int i = 0; i < p.count; i++) {
                const double what = world + p.at[i] * p.dt;
                assert(p.at[i] > 0 && p.at[i] <= 1 && (!shown || d[i] > shown));
                if (n > 60) { many++; odd += fabs(d[i] - shown - step) > 0.001; off += fabs(what - seen - step) > 0.13 * step + 0.0002; }
                shown = d[i]; seen = what;
            }
            world += p.dt;
            if (n > 60 && d[p.count - 1] - (1000 + t) > most) most = d[p.count - 1] - (1000 + t);
        }
        printf("target %d: %d pictures in %.0f s, %.2f %% of the steps off by over 1 ms, %.2f %% of the motion, at most %.0f ms after the frame\n", fps, many, t, 100.0 * odd / many, 100.0 * off / many, most * 1e3);
        assert(fabs(many / t - fps) < fps * (fps > 80 ? 0.04 : 0.02) && odd < many / (fps > 80 ? 30 : 50) && off < many / 50 && most < 0.045 + 0.012 + FG3_LEAD + FGA_CALM);
        // A hitch of 200 ms: gone through in an ordinary frame's time, and it leaves no wait. One that is drawn 150 ms late
        // too leaves one, which is gone within three seconds.
        FGAGrid g2 = g; FGAClock k2 = k; double t2 = t + 0.2;
        fga_grid(&g2, 0.2, 0.2, step, &p); fga_due(&k2, 1000 + t2, &p, d); assert(d[p.count - 1] - (1000 + t2) < 0.07);
        t2 += dt; fga_grid(&g2, dt, dt, step, &p); fga_due(&k2, 1000 + t2, &p, d); assert(d[p.count - 1] - (1000 + t2) < 0.07);
        fga_grid(&g, 0.2, 0.2, step, &p); assert(p.count >= 1 && p.real && p.at[p.count - 1] == 1 && p.dt < 0.05);
        t += 0.2; fga_due(&k, 1000 + t + 0.15, &p, d); // (drawn 150 ms late too)
        shown = d[p.count - 1];
        for (int n = 0; n < 90; n++) { t += dt; fga_grid(&g, dt, dt, step, &p); fga_due(&k, 1000 + t, &p, d); assert(d[0] > shown); shown = d[p.count - 1]; }
        assert(k.spare[(k.n - 1) % FGA_SEEN] < FGA_HOLD + 0.002);
    }
    { // A title that counts 0.6 of the time that goes by (it caps its step, or runs slowed down): shown in real time all the same,
      // and a longer frame of its still counts for more.
        FGAGrid g = {0}; FGAClock k = {0}; FGAPlan p; double d[FGA_MOST], t = 0, shown = 0, taken = 0; int many = 0, odd = 0;
        for (int n = 0; n < 3000; n++) {
            const double len = 0.0335 + 0.008 * sin(n / 40.0);
            t += len;
            fga_grid(&g, 0.6 * len, len, 1 / 60.0, &p);
            fga_due(&k, 1000 + t, &p, d);
            taken += p.dt;
            for (int i = 0; i < p.count; i++) { if (n > 60) { many++; odd += fabs(d[i] - shown - 1 / 60.0) > 0.001; } shown = d[i]; }
        }
        printf("title at 0.6: %d of %d steps off by over 1 ms, %.3f of the time\n", odd, many, taken / t);
        assert(odd < many / 50 && fabs(taken / t - 1) < 0.01);
    }
    { // On the screen: asked for close to the edge of a refresh and moving about it, each still gets a step of two. Seen at odd
      // times (no fixed refresh), or at a target that does not fit, nothing is moved.
        FGAScreen s = {0}; const double r = 1 / 120.0; double last = 0, was = 0;
        for (int n = 0; n < 80; n++) fga_screen_seen(&s, 500 + 2 * n * r + 1e-4 * (n % 3), r);
        assert(s.steady > FGA_REGULAR);
        for (int n = 0; n < 500; n++) {
            const double due = 501 + 2 * n * r + 0.003 * ((double)rand() / RAND_MAX - 0.5), at = fga_snap(&s, &last, 2 * r, due);
            assert(at - due > -0.06 * r && at - due < 1.45 * r && (n < 100 || fabs(at - was - 2 * r) < 1e-6)); // (it finds its place once)
            was = at;
        }
        const double jump = fga_snap(&s, &last, 2 * r, was + 4.8 * r); assert(fabs(jump - was - 5 * r) < 1e-6); // a late frame
        assert(fga_snap(&s, &last, 2 * r, jump - 9 * r) > jump); // never back
        assert(fga_snap(&s, &last, 1.5 * r, 700.001) == 700.001 && !last);
        for (int n = 0; n < 40; n++) fga_screen_seen(&s, 600 + n * 0.0117, r);
        assert(fga_snap(&s, &last, 2 * r, 700.001) == 700.001);
        // A screen that shows each when it is asked for: it is tried a few times in ten minutes, and else nothing is moved.
        s = (FGAScreen){0}; last = 0; int moved = 0;
        for (int n = 0; n < 36000; n++) {
            const double due = 1000 + 2 * n * r + 0.003 * sin(n / 900.0), at = fga_snap(&s, &last, 2 * r, due);
            moved += at != due;
            fga_screen_seen(&s, at + 0.0013, r);
        }
        assert(moved < 20);
    }
    { // 60 from an even 30: the rendered pictures come to be shown themselves. From 90: fewer than are rendered.
        FGAGrid g = {.left = 0.005}; FGAPlan p; int real = 0, all = 0;
        for (int n = 0; n < 300; n++) { fga_grid(&g, dt, dt, 1 / 60.0, &p); all += p.count; if (n >= 200) { real += p.real; assert(p.count == 2); } }
        assert(real == 100 && all >= 600 && all <= 601); // (one more, once, as the grid comes onto them)
        all = 0;
        for (int n = 0; n < 900; n++) { fga_grid(&g, 1 / 90.0, 1 / 90.0, 1 / 60.0, &p); all += p.count; }
        assert(abs(all - 600) < 6);
        fga_grid(&g, NAN, NAN, 1 / 60.0, &p); assert(p.dt > 0 && p.dt < 0.3); // no number does no harm
    }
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
static int count_copies, copies;
static int pace_on(void) { return count_copies; }
static void pace_display(id<CAMetalDrawable> d, u64 frame, int made) { (void)d; (void)frame; (void)made; copies++; }
static int target;
enum { FG_PROJECT_MORE = 4 };
static _Atomic int fg3_screen_hz;
static int fg_project_target(void) { return target; }
static int fg_project_factor(void) { return atoi(getenv("WINMAC_METALFX_FG_FACTOR")); }
#include "tools/metal/bridge/fg-triple.h"
#define fg3_submit(SET, MADE, EV, VALUE, LIMIT, DT, FRAME, FRESH) fg3_submit(SET, fg3_show(MADE, DT, NO), EV, VALUE, LIMIT, FRAME, FRESH)
static void idle(void) { dispatch_sync(fg3_line, ^{}); }
// Refuse a command buffer, or let one copy through and refuse the next encoder.
@interface RefuseCopy : NSObject {
@public
    id<MTLCommandBuffer> first;
    BOOL refuseEncoder;
}
@end
@implementation RefuseCopy
- (id<MTLCommandBuffer>)commandBuffer {
    if (first) { id<MTLCommandBuffer> cb = first; first = nil; return cb; }
    return refuseEncoder ? (id)self : nil;
}
- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)pass { return nil; }
- (NSError *)error { return nil; }
- (void)addCompletedHandler:(MTLCommandBufferHandler)handler { assert(0 && "empty copy"); }
@end
static void refuse_copy(BOOL encoder, id<MTLSharedEvent> ev) {
    count_copies = 1;
    int set = fg3_take();
    assert(set >= 0);
    WinMacFG3Writes *w = fg3_sets[set].writes;
    RefuseCopy *q = [RefuseCopy new];
    q->refuseEncoder = encoder;
    id<MTLCommandBuffer> first = nil;
    if (encoder) {
        first = [fg3_queue commandBuffer];
        [first encodeWaitForEvent:ev value:2];
        q->first = first;
    }
    fg3_queue = (id)q;
    fg3_submit(set, encoder ? 1 : 0, ev, 1, 5, 0.125, 1, YES);
    idle(); idle(); // the frame, then the replacement it queued
    assert(w->left == encoder && fg3_showing == encoder && !fg3_sets[set].busy);
    assert(copies == encoder && !fg3_clock.next);
    assert(fg3_queue && fg3_queue != (id)q && fg3_on() && errors == 1);
    assert(fg3_take() == set);
    const int of = fg_project_factor();
    assert(resident == (encoder ? 2 * of : of)); // only the committed copy keeps its textures
    if (encoder) {
        ev.signaledValue = 2;
        [first waitUntilCompleted];
        assert(!w->left && resident == of);
    }
    int other = fg3_take();
    assert(other >= 0 && other != set);
    fg3_submit(set, 0, ev, 1, 5, 1 / 30.0, 2, YES);
    idle();
    assert(fg3_take() == set && copies == 1 + encoder && errors == 1);
}
int main(int argc, char **argv) { @autoreleasepool {
    device = MTLCreateSystemDefaultDevice();
    layer = [Counted layer];
    layer.device = device; layer.pixelFormat = MTLPixelFormatBGRA8Unorm; layer.drawableSize = CGSizeMake(64, 32);
    id<MTLSharedEvent> ev = [device newSharedEvent];
    const double dt = 1 / 30.0;
    const int of = fg_project_factor(), made = of - 1;
    assert(fg3_on());
    if (argc > 1) {
        ev.signaledValue = 1;
        refuse_copy(!strcmp(argv[1], "encoder"), ev);
        return 0;
    }
    // Drawn: all three are shown and the set is free again.
    int set = fg3_take();
    WinMacFG3Writes *w = fg3_sets[set].writes;
    assert(set == 0 && resident == of);
    fg3_writes(w); fg3_writes(w); fg3_submit(set, made, ev, 1, 5, dt, 1, NO);
    fg3_written(w, NO); fg3_written(w, NO); ev.signaledValue = 1;
    idle(); assert(layer->asked == of && !fg3_unseen);
    fg3_drain(); [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    // The recovery of a queue raises the event for a frame it gave up: not shown, and its textures are not the next frame's.
    layer->asked = 0;
    set = fg3_take(); w = fg3_sets[set].writes;
    id<MTLTexture> before = fg3_sets[set].tex[0];
    fg3_writes(w); fg3_submit(set, made, ev, 2, 5, dt, 2, NO); ev.signaledValue = 2;
    idle(); assert(!layer->asked && !fg3_sets[set].tex[0] && resident == of);
    assert(fg3_take() == set && fg3_sets[set].tex[0] != before && resident == 2 * of);
    fg3_written(w, NO); assert(resident == of); // (a late write is over: now they go)
    fg3_written(fg3_sets[set].writes, NO); fg3_give_up(set); assert(fg3_sets[set].tex[0]); // nothing was written: kept
    // Never done at all, and a write that failed: not shown either.
    set = fg3_take(); w = fg3_sets[set].writes;
    fg3_writes(w); fg3_submit(set, made, ev, 99, 1, dt, 3, NO); idle(); assert(!layer->asked); fg3_written(w, NO);
    set = fg3_take(); w = fg3_sets[set].writes;
    fg3_writes(w); fg3_submit(set, made, ev, 3, 5, dt, 4, NO); fg3_written(w, YES); ev.signaledValue = 3;
    idle(); assert(!layer->asked);
    // A drawable that comes late: the made pictures whose time went by are left out, the real one is shown.
    atomic_store(&fg3_unseen, 0);
    layer->slow = 60000;
    set = fg3_take(); w = fg3_sets[set].writes;
    fg3_submit(set, made, ev, 3, 5, dt, 5, YES);
    idle(); assert(layer->asked == 2 && atomic_exchange(&fg3_unseen, 0) == of - 1); layer->slow = 0;
    fg3_drain(); [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
    // Catching up leaves one made picture out, and the counter is told.
    layer->asked = 0; atomic_store(&fg3_leave_out, 1);
    set = fg3_take(); fg3_submit(set, made, ev, 3, 5, dt, 5, NO);
    idle(); assert(layer->asked == of - 1 && atomic_exchange(&fg3_unseen, 0) == 1);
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
    fg3_writes(w); fg3_submit(set, made, ev, 99, 20, dt, 6, NO);
    from = CACurrentMediaTime(); fg3_drain(); took = CACurrentMediaTime() - from; assert(took < 0.35);
    idle(); assert(CACurrentMediaTime() - from < 0.5 && !layer->asked); fg3_written(w, NO);
    layer->slow = 600000;
    set = fg3_take(); w = fg3_sets[set].writes;
    fg3_submit(set, made, ev, 3, 5, dt, 7, YES);
    from = CACurrentMediaTime(); fg3_drain(); took = CACurrentMediaTime() - from; assert(took < 0.35);
    idle(); assert(layer->asked == 1 && !atomic_load(&fg3_showing)); layer->slow = 0;
    set = fg3_take(); assert(set >= 0); fg3_submit(set, made, ev, 3, 5, dt, 8, YES); idle(); assert(layer->asked == 1 + of); // and on again
    // A target: as many as are due, a made one last or the rendered one, a third set, and none at all when it is faster.
#undef fg3_submit
    target = 80; fga_before = CACurrentMediaTime() - dt;
    for (int n = 0; n < 6; n++) {
        usleep(20000); layer->asked = 0; fga_next(0.033, n > 0);
        set = fg3_take(); assert(set >= 0 && fga_on);
        const FG3Show show = fg3_show(MAX(fga_plan.count - fga_plan.real, 1), dt, YES);
        assert(show.plan.count == fga_plan.count && (!fga_plan.real || show.tex[show.plan.count - 1] == FG3_REAL));
        fg3_submit(set, show, ev, 3, 5, 9, NO); idle(); assert(layer->asked == show.plan.count);
    }
    fga_plan.count = 0; set = fg3_take(); layer->asked = 0; fg3_submit(set, fg3_show(1, dt, YES), ev, 3, 5, 9, NO); idle(); assert(!layer->asked);
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    int held[3]; for (int i = 0; i < 3; i++) assert((held[i] = fg3_take()) >= 0);
    for (int i = 0; i < 3; i++) { fg3_written(fg3_sets[held[i]].writes, NO); fg3_give_back(held[i]); }
    target = 0; fga_next(0, YES); set = fg3_take(); assert(!fg3_third && !fga_on); fg3_written(fg3_sets[set].writes, NO); fg3_give_back(set);
    // Copies that fail: a new queue twice, then the ordinary way.
    NSError *bad = [NSError errorWithDomain:MTLCommandBufferErrorDomain code:MTLCommandBufferErrorTimeout userInfo:nil];
    for (int i = 0; i < 3; i++) {
        assert(fg3_on()); id q = fg3_queue;
        fg3_copy_failed(bad, "a copy to the display failed"); idle();
        assert(fg3_queue && fg3_queue != q);
    }
    assert(!fg3_on() && errors == 3);
    puts("presenter passed");
} return 0; }
OBJC
/usr/bin/clang -fobjc-arc -Wall -Werror -Wno-unused-function -mmacosx-version-min=15.0 -I. -framework Metal -framework QuartzCore -framework Foundation "$tmp/line.m" -o "$tmp/line"
for factor in 3 4; do for fault in "" buffer encoder; do WINMAC_METALFX_FG_FACTOR=$factor MTL_DEBUG_LAYER=1 "$tmp/line" $fault; done; done
# Two pictures between two real ones have to reach the presenter by the switch alone, and one stays the default.
grep -q 'fg3_on() && mfx_fg_enabled' tools/macos/metal-bridge.sh
# No set to be had: the frame goes the ordinary way and is not lost.
grep -q 'if (triple && set3 < 0) { triple = NO; fg3_drain(); }' tools/macos/metal-bridge.sh
grep -q '(float)(i + 1) / (extra + 2)' tools/metal/bridge/mtl4-fx.h
grep -q '0.5f - at\[0\]' tools/metal/bridge/mtl4-fx.h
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
python3 - <<'PY'
import sys
sys.path.insert(0, "tools/macos")
cadence = __import__("fg-cadence")
lines, ns = [], 1000
for frame, made in enumerate(((), (1,), (1, 2), (1, 2, 3), (1, 2, 3, 4), (1, 2, 3, 4)), 1):
    for i in (*made, 0):
        lines.append(f"pace32 display frame={frame} fg={i} shown_ns={ns}")
        ns += 8333333
out = cadence.analyse(lines)
assert [out[f"real_{k}"] for k in ("alone", "with_one_made", "with_two_made", "with_three_made", "with_four_made")] == [1, 1, 1, 1, 2], out
PY
echo 'FG factor 3 checks passed'
