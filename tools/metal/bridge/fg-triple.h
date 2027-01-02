// WINMAC_METALFX_FG_FACTOR=3 or 4, or the same in the settings menu (off unless asked for; measured on Apple family 10, an M5 Pro, only): two or three pictures are made
// between every two of the title's, evenly spread, by the settle step (fg-settle-source.h). MetalFX's own
// interpolator has no time to choose, it makes the middle one only, so where the settle step cannot run one picture is
// made as without the switch.
//
// A layer has three drawables at most, and one of them is on the screen. A frame that shows three or four pictures can therefore
// not take its drawables before the first of them is shown, and the presenting thread must not wait for that. So the
// pictures are drawn into textures of our own, and a thread copies each one to a drawable and gives it the time it is due
// (fg-triple-clock.h). presentAfterMinimumDuration is no use here: it rounds each wait up to the display's next step.
//
// Included by tools/macos/metal-bridge.sh before present().
#pragma once
#include "fg-triple-clock.h"
#include "command-errors.h"
#include "window-reuse.h"

enum { FG3_SETS = 3, FG3_REAL = 1 + FG_PROJECT_MORE, FG3_PICTURES };
// The GPU's writes to a set for one frame. The display's event cannot say that they were made: the recovery of a queue
// raises it too, for a frame that is given up. So each command buffer tells here that it is done.
@interface WinMacFG3Writes : NSObject {
@public
    os_unfair_lock lock;
    int left; // command buffers not done, and one for the frame itself until it is handed over
    BOOL failed;
    double finished; // when the pictures were drawn
    dispatch_semaphore_t done;
    NSArray<id<MTLTexture>> *old; // textures nobody else has any more, to let go of after the last write
}
@end
@implementation WinMacFG3Writes
- (instancetype)init
{
    if ((self = [super init])) { lock = OS_UNFAIR_LOCK_INIT; left = 1; done = dispatch_semaphore_create(0); }
    return self;
}
@end
static void fg3_writes(WinMacFG3Writes *w)
{
    if (!w) return;
    os_unfair_lock_lock(&w->lock);
    w->left++;
    os_unfair_lock_unlock(&w->lock);
}
static void fg3_written(WinMacFG3Writes *w, BOOL failed)
{
    if (!w) return;
    NSArray<id<MTLTexture>> *old = nil;
    os_unfair_lock_lock(&w->lock);
    if (failed) w->failed = YES;
    const BOOL last = --w->left == 0;
    if (last) { old = w->old; w->old = nil; if (!w->finished) w->finished = CACurrentMediaTime(); }
    os_unfair_lock_unlock(&w->lock);
    for (id<MTLTexture> t in old) unresident(t);
    if (last) dispatch_semaphore_signal(w->done);
}

typedef struct {
    __strong WinMacFG3Writes *writes;
    __strong id<MTLTexture> tex[FG3_PICTURES]; // the made ones in order, and in [FG3_REAL] the real one
    int busy;
} FG3Set;
static FG3Set fg3_sets[FG3_SETS];
static os_unfair_lock fg3_lock = OS_UNFAIR_LOCK_INIT;
static dispatch_semaphore_t fg3_free;
static dispatch_queue_t fg3_line;
static id<MTLCommandQueue> fg3_queue;
static id<MTLRenderPipelineState> fg3_copy;
static MTLPixelFormat fg3_copy_format;
static FG3Clock fg3_clock;    // the line's
static FGAClock fga_clock;    // the line's, with a target
static double fga_last;      // the line's: when the last picture was asked for
static FGAScreen fga_screen;  // under fga_screen_hand
static os_unfair_lock fga_screen_hand = OS_UNFAIR_LOCK_INIT;
static FGAGrid fga_state;     // these four are the presenting thread's
static FGAPlan fga_plan;      // this frame's pictures
static int fga_on;            // it has them
static int fg3_third;         // the third set is in use: only with a target, whose pictures may wait longer
static double fga_before;     // the last present
_Static_assert((int)FGA_MOST == (int)FG3_REAL, "as many as the settle step makes");
static int fg3_used;          // the presenting thread's
static _Atomic int fg3_bad;   // the ordinary way from now on
static _Atomic int fg3_turn;    // goes up when the ordinary way does not wait any longer: older frames are not shown
static os_unfair_lock fg3_hand = OS_UNFAIR_LOCK_INIT; // held to change it, and from its check to the present
static FG3Behind fg3_late;      // under fg3_lock
static _Atomic int fg3_leave_out; // the next frame shows one made picture less (WINMAC_METALFX_FG_CATCH_UP)
static _Atomic int fg3_unseen;  // pictures of a plan that were not given to the display, for the frame-rate counter
static _Atomic int fg3_showing; // drawables given to the display and not shown yet
static int fg3_now = -1;      // the set of the frame being presented, under submit_lock; -1: the ordinary way
static BOOL fg3_sent;         // with it: the set is the line's now

static int fg3_on(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *e = getenv("WINMAC_METALFX_FG_FACTOR");
        if (e && e[0] && strcmp(e, "2") && strcmp(e, "3") && strcmp(e, "4"))
            fprintf(stderr, "winmac_metal: WINMAC_METALFX_FG_FACTOR=%s is not 2, 3 or 4: 2\n", e);
    });
    return fg_project_factor() > 2 && !fg3_bad; // (the settings menu changes it between two presents)
}

// With a target: which pictures this frame shows. Ahead of fg3_take. The title's frame time is the upscale's.
static void fga_next(double title, BOOL whole)
{
    const double now = CACurrentMediaTime(), wall = now - fga_before;
    int fps = fg_project_target();
    fga_before = now;
    fga_on = fps > 0;
    if (!fps) { fga_state = (FGAGrid){0}; return; }
    const int hz = atomic_load(&fg3_screen_hz);
    if (hz >= 40 && fps > hz) fps = hz;
    if (!whole || wall > 0.25) fga_state.left = fga_state.owed = 0; // the first of a pair, or after a stop: afresh
    fga_grid(&fga_state, title, wall, 1.0 / fps, &fga_plan);
}

// What a frame shows, in order: the set's textures and when each is due.
typedef struct { FGAPlan plan; int tex[FG3_PICTURES]; BOOL target; } FG3Show;
static FG3Show fg3_show(int made, double dt, BOOL aimed)
{
    FG3Show s = {.target = fga_on};
    if (aimed) {
        s.plan = fga_plan;
        s.plan.count = 0;
        for (int i = 0; i < fga_plan.count; i++) {
            const BOOL real = fga_plan.real && i == fga_plan.count - 1;
            if (!real && i >= made) continue; // (it was not drawn)
            s.plan.when[s.plan.count] = fga_plan.when[i];
            s.tex[s.plan.count++] = real ? FG3_REAL : i;
        }
        return s;
    }
    if (fga_on) { // as many as were made, evenly, and the grid starts afresh behind them
        fga_state.left = 0;
        if (!(dt > 0.004)) dt = fga_plan.dt;
        if (made > 1) made = 1;
    }
    s.plan.count = made + 1;
    s.plan.dt = dt;
    s.plan.step = dt / (made + 1);
    for (int i = 0; i <= made; i++) { s.tex[i] = i == made ? FG3_REAL : i; if (i < FGA_MOST) s.plan.when[i] = (i + 1) * s.plan.step; }
    return s;
}

static BOOL fg3_catch_up(void)
{
    static dispatch_once_t once;
    static BOOL on;
    dispatch_once(&once, ^{ const char *e = getenv("WINMAC_METALFX_FG_CATCH_UP"); on = e && !strcmp(e, "1"); }); // (the launcher sets it where it was measured)
    return on;
}

// A whole frame's last picture was on the screen at `shown`, `span` after its first.
static void fg3_seen(double finished, double shown, double span)
{
    if (!(shown > 0) || !fg3_catch_up()) return; // (0: it never was)
    os_unfair_lock_lock(&fg3_lock);
    const int behind = fg3_behind_by(&fg3_late, shown - finished, span);
    os_unfair_lock_unlock(&fg3_lock);
    if (!behind) return;
    atomic_store(&fg3_leave_out, 1);
    static _Atomic int said;
    if (atomic_fetch_add(&said, 1) < 8)
        fprintf(stderr, "winmac_metal: FG: %.0f ms from drawn to shown, one made picture is left out to catch up\n",
                (shown - finished) * 1e3);
}

static void fg3_give_back(int set)
{
    os_unfair_lock_lock(&fg3_lock);
    fg3_sets[set].busy = 0;
    os_unfair_lock_unlock(&fg3_lock);
    dispatch_semaphore_signal(fg3_free);
}

// Gives a set back that the GPU may still be writing to: the next frame gets other textures, and these go after the last write.
static void fg3_give_up(int set)
{
    FG3Set *s = &fg3_sets[set];
    WinMacFG3Writes *w = s->writes;
    os_unfair_lock_lock(&w->lock);
    const BOOL busy = w->left > 0;
    if (busy) {
        NSMutableArray<id<MTLTexture>> *old = [NSMutableArray new];
        for (int i = 0; i < FG3_PICTURES; i++) { if (s->tex[i]) [old addObject:s->tex[i]]; s->tex[i] = nil; }
        w->old = old;
    }
    os_unfair_lock_unlock(&w->lock);
    fg3_give_back(set);
}

// A copy to the display failed. Its queue is this file's, so nothing else looks after it: a new queue twice, then the
// ordinary way with one made picture.
static void fg3_copy_failed(NSError *error, const char *reason)
{
    static _Atomic int times;
    const int n = atomic_fetch_add(&times, 1) + 1;
    if (error_word) atomic_fetch_add(error_word, 1);
    note_present_error(error);
    if (n >= 3 || access_revoked(error)) atomic_store(&fg3_bad, 1);
    if (n <= 3) {
        char code[32] = "";
        if (error) snprintf(code, sizeof(code), " (code %ld)", (long)error.code);
        fprintf(stderr, "winmac_metal: FG factor 3: %s%s: %s\n", reason, code,
                atomic_load(&fg3_bad) ? "going on with 2" : "a new queue");
    }
    dispatch_async(fg3_line, ^{
        id<MTLCommandQueue> fresh = [device newCommandQueue];
        if (fresh) fg3_queue = fresh; else atomic_store(&fg3_bad, 1);
    });
}

static BOOL fg3_init(MTLPixelFormat format)
{
    if (!fg3_line) {
        // Once the line starts, only it may read or replace the queue, even across a format change.
        fg3_queue = [device newCommandQueue];
        if (!fg3_queue) {
            fprintf(stderr, "winmac_metal: FG factor over 2 unavailable, going on with 2: no queue\n");
            fg3_bad = 1;
            return NO;
        }
        fg3_free = dispatch_semaphore_create(FG3_SETS - 1);
        fg3_line = dispatch_queue_create("winmac.present3", dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    }
    if (fg3_copy && fg3_copy_format == format) return YES;
    NSError *e = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        @"vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3.0f : -1.0f, i == 2 ? 3.0f : -1.0f, 0, 1); }\n"
        @"fragment float4 f(float4 at [[position]], texture2d<float, access::read> t [[texture(0)]]) {\n"
        @"    return t.read(min(uint2(at.xy), uint2(t.get_width(), t.get_height()) - 1u));\n}\n" options:nil error:&e];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"v"];
    d.fragmentFunction = [lib newFunctionWithName:@"f"];
    d.colorAttachments[0].pixelFormat = format;
    id<MTLRenderPipelineState> made = lib ? [device newRenderPipelineStateWithDescriptor:d error:&e] : nil;
    if (!made) {
        fprintf(stderr, "winmac_metal: FG factor 3 unavailable, going on with 2: %s\n",
                e.localizedDescription.UTF8String ?: "no copy pipeline");
        fg3_bad = 1;
        return NO;
    }
    fg3_copy = made;
    fg3_copy_format = format;
    return YES;
}

// A set of textures of the layer's size, or -1. Waits for one as the ordinary way waits for a drawable, and holds
// the title back in the same way: two frames are under way at most. Not under submit_lock.
static void fg3_drain(void);
static int fg3_take(void)
{
    CGSize size = layer.drawableSize;
    MTLPixelFormat format = layer.pixelFormat;
    if (size.width < 1 || size.height < 1) return -1;
    if (fg3_copy_format != format) fg3_drain();
    if (!fg3_init(format)) return -1;
    if (fga_on && !fg3_third) { fg3_third = 1; dispatch_semaphore_signal(fg3_free); }
    else if (!fga_on && fg3_third && !dispatch_semaphore_wait(fg3_free, DISPATCH_TIME_NOW)) fg3_third = 0;
    if (dispatch_semaphore_wait(fg3_free, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC))) return -1;
    int set = 0;
    os_unfair_lock_lock(&fg3_lock);
    while (set < FG3_SETS - 1 && fg3_sets[set].busy) set++;
    fg3_sets[set].busy = 1;
    os_unfair_lock_unlock(&fg3_lock);
    FG3Set *s = &fg3_sets[set];
    s->writes = [WinMacFG3Writes new];
    const int most = fga_on ? MAX(fga_plan.count - fga_plan.real, 1) : fg_project_factor() - 1; // made ones
    for (int i = 0; i < FG3_PICTURES; i++) {
        if (i < FG3_REAL && i >= most) continue;
        id<MTLTexture> t = s->tex[i];
        if (t && t.width == (NSUInteger)size.width && t.height == (NSUInteger)size.height && t.pixelFormat == format) continue;
        if (t) unresident(t); // (a free set is done on the GPU)
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:(NSUInteger)size.width
                                                                                   height:(NSUInteger)size.height mipmapped:NO];
        d.storageMode = MTLStorageModePrivate;
        d.hazardTrackingMode = MTLHazardTrackingModeUntracked;
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        s->tex[i] = t = [device newTextureWithDescriptor:d];
        if (!t) {
            fprintf(stderr, "winmac_metal: FG factor 3: no memory, going on with 2\n");
            fg3_bad = 1;
            fg3_give_back(set);
            return -1;
        }
        make_resident(t);
    }
    fg3_used = 1;
    return set;
}

// The ordinary way takes over (frame generation switched off, a replay): what is under way is shown first. Not for ever: a
// covered window's drawables may never be reported, and a frame may wait for a GPU that hangs. After 200 ms those are dropped.
static void fg3_drain(void)
{
    if (!fg3_used) return;
    fg3_used = 0;
    const double until = CACurrentMediaTime() + 0.2;
    dispatch_semaphore_t idle = dispatch_semaphore_create(0);
    dispatch_async(fg3_line, ^{ fg3_clock = (FG3Clock){0}; fga_clock = (FGAClock){0}; dispatch_semaphore_signal(idle); });
    if (dispatch_semaphore_wait(idle, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC))) {
        os_unfair_lock_lock(&fg3_hand);
        atomic_fetch_add(&fg3_turn, 1);
        os_unfair_lock_unlock(&fg3_hand);
    }
    while (atomic_load(&fg3_showing) > 0 && CACurrentMediaTime() < until) usleep(1000);
}

// The set's pictures are drawn once `ev` reaches `value`. Never waits.
static void fg3_submit(int set, FG3Show show, id<MTLSharedEvent> ev, u64 value, int limit_s, u64 frame, BOOL fresh)
{
    BOOL trace = pace_on();
    WinMacFG3Writes *writes = fg3_sets[set].writes;
    const int turn = atomic_load(&fg3_turn);
    fg3_written(writes, NO); // (the frame's own hold: all its command buffers are counted now)
    dispatch_async(fg3_line, ^{
        @autoreleasepool {
            // The event first, then the writes: they are told a moment later, or never when a queue was given up.
            const double until = CACurrentMediaTime() + limit_s;
            BOOL drawn = NO;
            while (!drawn && atomic_load(&fg3_turn) == turn && CACurrentMediaTime() < until)
                drawn = [ev waitUntilSignaledValue:value timeoutMS:20];
            if (!drawn || atomic_load(&fg3_turn) != turn
                || dispatch_semaphore_wait(writes->done, dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC))) {
                static int said;
                if (said++ < 8) fprintf(stderr, "winmac_metal: FG factor 3: frame %llu was not done and is not shown\n", frame);
                fg3_clock = (FG3Clock){0};
                fga_clock = (FGAClock){0};
                fg3_give_up(set);
                return;
            }
            if (writes->failed) { // (the queue's own recovery has been told)
                fg3_clock = (FG3Clock){0};
                fga_clock = (FGAClock){0};
                fg3_give_back(set);
                return;
            }
            const int count = show.plan.count;
            const double dt = show.plan.dt;
            double due[FG3_PICTURES] = {0}, ready = CACurrentMediaTime();
            if (show.target) {
                fga_due(&fga_clock, ready, &show.plan, due);
                fg3_clock = (FG3Clock){.step = show.plan.step};
            } else {
                if (fresh) fg3_clock = (FG3Clock){0};
                fg3_plan(&fg3_clock, ready, dt, count, due);
                fga_clock = (FGAClock){0};
            }
            if (!count) { fg3_give_back(set); return; } // the title is faster than the target
            // A queue at the display has built up: the first made picture is not shown, and all after it come a step sooner.
            const int skip = count > 2 && !fresh && atomic_exchange(&fg3_leave_out, 0);
            if (skip) { fg3_sooner(&fg3_clock, count, due); fga_clock.base -= show.target ? show.plan.step : 0; }
            if (show.target) {
                os_unfair_lock_lock(&fga_screen_hand);
                const FGAScreen screen = fga_screen;
                os_unfair_lock_unlock(&fga_screen_hand);
                for (int i = skip; i < count; i++) due[i] = fga_snap(&screen, &fga_last, show.plan.step, due[i]);
            } else fga_last = 0;
            const double finished = writes->finished, step = fg3_clock.step;
            const double span = show.target ? show.plan.when[count - 1] - show.plan.when[0] + FGA_HOLD : (count - 1) * dt / count;
            if (trace) fprintf(stderr, "pace32 triple frame=%llu made=%d ready_ns=%llu due_ns=%llu dt_us=%.0f\n",
                               frame, count - 1, (u64)(ready * 1e9), (u64)(due[count - 1] * 1e9), dt * 1e6);
            BOOL handed = NO;
            int given = 0;
            for (int i = skip; i < count; i++) @autoreleasepool {
                BOOL real = i == count - 1; // (the last, which gives the set back: with a target it may be a made one)
                if (!real && fg3_stale(CACurrentMediaTime(), due[i], step, 1)) continue;
                id<CAMetalDrawable> d = wr_next(layer);
                if (!d) break; // hidden or minimised: a second has gone by
                os_unfair_lock_lock(&fg3_hand);
                if (atomic_load(&fg3_turn) != turn) { os_unfair_lock_unlock(&fg3_hand); break; } // the ordinary way has taken over
                if (!real && fg3_stale(CACurrentMediaTime(), due[i], step, 1)) { os_unfair_lock_unlock(&fg3_hand); continue; } // (the wait for it was too long)
                if (wr_hold() >= 0) wr_waits(d, wr_hold());
                const u64 put = wr_goes(d);
                MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                pass.colorAttachments[0].texture = d.texture;
                pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                pass.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLCommandBuffer> cb = [fg3_queue commandBuffer];
                id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass];
                if (!e) {
                    os_unfair_lock_unlock(&fg3_hand);
                    fg3_copy_failed(cb.error, cb ? "no copy encoder" : "no copy command buffer");
                    break; // give up the set below; earlier copies still hold their textures
                }
                [e setRenderPipelineState:fg3_copy];
                [e setFragmentTexture:fg3_sets[set].tex[show.tex[i]] atIndex:0];
                [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [e endEncoding];
                if (trace) pace_display(d, frame, show.tex[i] == FG3_REAL ? 0 : i + 1);
                fg3_writes(writes); // (a copy holds the textures as a write does)
                [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
                    fg3_written(writes, NO);
                    wr_begins(put, done.error ? 0 : done.GPUStartTime);
                    if (done.error) fg3_copy_failed(done.error, "a copy to the display failed");
                    if (!real) return;
                    // The title may be waiting for this set. Given back a step sooner it would only fill the place again.
                    if (skip) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(step * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{ fg3_give_back(set); });
                    else fg3_give_back(set);
                }];
                atomic_fetch_add(&fg3_showing, 1);
                [d addPresentedHandler:^(id<MTLDrawable> shown) {
                    atomic_fetch_sub(&fg3_showing, 1);
                    const int hz = atomic_load(&fg3_screen_hz);
                    if (show.target && hz > 0) {
                        os_unfair_lock_lock(&fga_screen_hand);
                        fga_screen_seen(&fga_screen, shown.presentedTime, 1.0 / hz);
                        os_unfair_lock_unlock(&fga_screen_hand);
                    }
                    if (real && count > 2 && !skip) fg3_seen(finished, shown.presentedTime, span);
                }];
                [cb presentDrawable:d atTime:due[i]];
                [cb commit];
                os_unfair_lock_unlock(&fg3_hand);
                handed = real;
                given++;
            }
            atomic_fetch_add(&fg3_unseen, count - given); // (left out to catch up, or its time went by)
            if (!handed) {
                fg3_clock = (FG3Clock){0};
                fga_clock = (FGAClock){0};
                fg3_give_up(set);
            }
        }
    });
}
