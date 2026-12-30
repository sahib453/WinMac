// WINMAC_METALFX_FG_FACTOR=3 (off unless set; measured on Apple family 10, an M5 Pro, only): two pictures are made between
// every two of the title's, at one and two thirds of the way, by the settle step (fg-settle-source.h). MetalFX's own
// interpolator has no time to choose, it makes the middle one only, so where the settle step cannot run one picture is
// made as without the switch.
//
// A layer has three drawables at most, and one of them is on the screen. A frame that shows three pictures can therefore
// not take its drawables before the first of them is shown, and the presenting thread must not wait for that. So the three
// pictures are drawn into textures of our own, and a thread copies each one to a drawable and gives it the time it is due
// (fg-triple-clock.h). presentAfterMinimumDuration is no use here: it rounds each wait up to the display's next step.
//
// Included by tools/macos/metal-bridge.sh before present().
#pragma once
#include "fg-triple-clock.h"
#include "command-errors.h"

enum { FG3_SETS = 2 };
// The GPU's writes to a set for one frame. The display's event cannot say that they were made: the recovery of a queue
// raises it too, for a frame that is given up. So each command buffer tells here that it is done.
@interface WinMacFG3Writes : NSObject {
@public
    os_unfair_lock lock;
    int left; // command buffers not done, and one for the frame itself until it is handed over
    BOOL failed;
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
    if (last) { old = w->old; w->old = nil; }
    os_unfair_lock_unlock(&w->lock);
    for (id<MTLTexture> t in old) unresident(t);
    if (last) dispatch_semaphore_signal(w->done);
}

typedef struct {
    __strong WinMacFG3Writes *writes;
    __strong id<MTLTexture> tex[4]; // made frames [0..2], the real one in [3]
    int busy;
} FG3Set;
static FG3Set fg3_sets[FG3_SETS];
static os_unfair_lock fg3_lock = OS_UNFAIR_LOCK_INIT;
static dispatch_semaphore_t fg3_free;
static dispatch_queue_t fg3_line;
static id<MTLCommandQueue> fg3_queue;
static id<MTLRenderPipelineState> fg3_copy;
static id<MTLRenderPipelineState> fg3_copy_sharp;
static MTLPixelFormat fg3_copy_format;
static FG3Clock fg3_clock;    // the line's
static int fg3_used;          // the presenting thread's
static _Atomic int fg3_bad;   // the ordinary way from now on
static _Atomic int fg3_turn;    // goes up when the ordinary way does not wait any longer: older frames are not shown
static os_unfair_lock fg3_hand = OS_UNFAIR_LOCK_INIT; // held to change it, and from its check to the present
static _Atomic int fg3_showing; // drawables given to the display and not shown yet
static int fg3_now = -1;      // the set of the frame being presented, under submit_lock; -1: the ordinary way
static BOOL fg3_sent;         // with it: the set is the line's now

static int fg3_factor(void)
{
    static dispatch_once_t once;
    static int factor;
    dispatch_once(&once, ^{
        const char *e = getenv("WINMAC_METALFX_FG_FACTOR");
        factor = !e ? 2 : !strcmp(e, "4") ? 4 : !strcmp(e, "3") ? 3 : 2;
        if (e && e[0] && strcmp(e, "4") && strcmp(e, "3") && strcmp(e, "2"))
            fprintf(stderr, "winmac_metal: WINMAC_METALFX_FG_FACTOR=%s is not 2, 3 or 4: 2\n", e);
    });
    return fg3_bad ? 2 : factor;
}

static int fg3_on(void)
{
    return fg3_factor() >= 3;
}

// Smooth auto-downshift (4x <-> 3x) when base frame times spike on heavy scenes.
// Enabled by default when FG_FACTOR=4; set WINMAC_METALFX_FG_AUTO=0 to lock 4x.
static int fg_auto_enabled(void)
{
    static int v = -1;
    if (v < 0) {
        const char *e = getenv("WINMAC_METALFX_FG_AUTO");
        v = (e && strcmp(e, "0") == 0) ? 0 : 1;
    }
    return v;
}

static void fg_auto_write_event(int from_f, int to_f, double ema_ms, const char *reason)
{
    const char *home = getenv("HOME");
    if (!home || !home[0]) return;
    char path[512];
    snprintf(path, sizeof(path), "%s/Library/Application Support/WinMac/fg_auto_state.json", home);
    FILE *fp = fopen(path, "w");
    if (!fp) return;
    fprintf(fp, "{\"from\":%d,\"to\":%d,\"ema_ms\":%.1f,\"reason\":\"%s\"}\n",
            from_f, to_f, ema_ms, reason ? reason : "frame time spike");
    fclose(fp);
}

static int fg_effective_factor(double ema_dt)
{
    int req = fg3_factor();
    if (req < 4 || !fg_auto_enabled()) return req;
    static int active = 4;
    static int bad_run = 0;
    static int good_run = 0;
    if (active == 4) {
        if (ema_dt > 0.068) { // < ~14.7 fps base
            good_run = 0;
            if (++bad_run >= 8) {
                active = 3;
                bad_run = 0;
                const double ms = ema_dt * 1000.0;
                const char *reason = (ms >= 85.0) ? "heavy lag spike" : "frame time spike";
                fprintf(stderr, "winmac_metal: fg auto: 4x -> 3x (ema_ms=%.1f)\n", ms);
                fg_auto_write_event(4, 3, ms, reason);
            }
        } else {
            bad_run = 0;
        }
    } else {
        if (ema_dt < 0.048) { // > ~20.8 fps base
            bad_run = 0;
            if (++good_run >= 20) {
                active = 4;
                good_run = 0;
                const double ms = ema_dt * 1000.0;
                fprintf(stderr, "winmac_metal: fg auto: 3x -> 4x (ema_ms=%.1f)\n", ms);
                fg_auto_write_event(3, 4, ms, "steady frame times");
            }
        } else {
            good_run = 0;
        }
    }
    return active;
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
        for (int i = 0; i < 4; i++) { if (s->tex[i]) [old addObject:s->tex[i]]; s->tex[i] = nil; }
        w->old = old;
    }
    os_unfair_lock_unlock(&w->lock);
    fg3_give_back(set);
}

// A copy to the display failed. Its queue is this file's, so nothing else looks after it: a new queue twice, then the
// ordinary way with one made picture.
static void fg3_copy_failed(NSError *error)
{
    static _Atomic int times;
    const int n = atomic_fetch_add(&times, 1) + 1;
    if (error_word) atomic_fetch_add(error_word, 1);
    note_present_error(error);
    if (n >= 3 || access_revoked(error)) atomic_store(&fg3_bad, 1);
    if (n <= 3) fprintf(stderr, "winmac_metal: FG factor 3: a copy to the display failed (code %ld): %s\n",
                        (long)error.code, atomic_load(&fg3_bad) ? "going on with 2" : "a new queue");
    dispatch_async(fg3_line, ^{
        id<MTLCommandQueue> fresh = [device newCommandQueue];
        if (fresh) fg3_queue = fresh; else atomic_store(&fg3_bad, 1);
    });
}

static BOOL fg3_init(MTLPixelFormat format)
{
    if (!fg3_line) {
        fg3_free = dispatch_semaphore_create(FG3_SETS);
        fg3_line = dispatch_queue_create("winmac.present3", dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        fg3_queue = [device newCommandQueue];
    }
    if (fg3_copy && fg3_copy_format == format) return YES;
    NSError *e = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        @"vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3.0f : -1.0f, i == 2 ? 3.0f : -1.0f, 0, 1); }\n"
        @"fragment float4 f(float4 at [[position]], texture2d<float, access::read> t [[texture(0)]]) {\n"
        @"    return t.read(min(uint2(at.xy), uint2(t.get_width(), t.get_height()) - 1u));\n}\n"
        @"fragment float4 f_sharp(float4 at [[position]], texture2d<float, access::read> t [[texture(0)]], constant float &strength [[buffer(0)]]) {\n"
        @"    int2 sz = int2(t.get_width(), t.get_height()) - 1;\n"
        @"    int2 p = clamp(int2(at.xy), int2(0), sz);\n"
        @"    float4 c = t.read(uint2(p));\n"
        @"    const float3 lumaW = float3(0.2126f, 0.7152f, 0.0722f);\n"
        @"    int x0 = max(p.x - 1, 0), x1 = min(p.x + 1, sz.x);\n"
        @"    int y0 = max(p.y - 1, 0), y1 = min(p.y + 1, sz.y);\n"
        @"    float lC = dot(c.rgb, lumaW);\n"
        @"    float lN = dot(t.read(uint2(p.x, y0)).rgb, lumaW);\n"
        @"    float lS = dot(t.read(uint2(p.x, y1)).rgb, lumaW);\n"
        @"    float lW = dot(t.read(uint2(x0, p.y)).rgb, lumaW);\n"
        @"    float lE = dot(t.read(uint2(x1, p.y)).rgb, lumaW);\n"
        @"    float lNW = dot(t.read(uint2(x0, y0)).rgb, lumaW);\n"
        @"    float lNE = dot(t.read(uint2(x1, y0)).rgb, lumaW);\n"
        @"    float lSW = dot(t.read(uint2(x0, y1)).rgb, lumaW);\n"
        @"    float lSE = dot(t.read(uint2(x1, y1)).rgb, lumaW);\n"
        @"    float mn = min(lC, min(min(min(lN, lS), min(lW, lE)), min(min(lNW, lNE), min(lSW, lSE))));\n"
        @"    float mx = max(lC, max(max(max(lN, lS), max(lW, lE)), max(max(lNW, lNE), max(lSW, lSE))));\n"
        @"    float avg = 0.15f * (lN + lS + lW + lE) + 0.10f * (lNW + lNE + lSW + lSE);\n"
        @"    float contrast = mx - mn;\n"
        @"    float gate = smoothstep(0.008f, 0.030f, contrast);\n"
        @"    float hdrRoll = 1.0f / (1.0f + max(0.0f, lC - 0.85f) * 2.0f);\n"
        @"    float rawDelta = (strength * gate * hdrRoll) * (lC - avg);\n"
        @"    if (rawDelta < 0.0f && contrast > 0.18f) rawDelta *= 0.70f;\n"
        @"    float maxDelta = lC * 0.25f + 0.02f;\n"
        @"    rawDelta = clamp(rawDelta, -maxDelta, maxDelta);\n"
        @"    float targetL = clamp(lC + rawDelta, mn, mx);\n"
        @"    float delta = targetL - lC;\n"
        @"    return float4(max(c.rgb + delta, float3(0.0f)), c.a);\n}\n" options:nil error:&e];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"v"];
    d.fragmentFunction = [lib newFunctionWithName:@"f"];
    d.colorAttachments[0].pixelFormat = format;
    id<MTLRenderPipelineState> made = lib ? [device newRenderPipelineStateWithDescriptor:d error:&e] : nil;
    id<MTLFunction> sharpFn = lib ? [lib newFunctionWithName:@"f_sharp"] : nil;
    id<MTLRenderPipelineState> madeSharp = nil;
    if (sharpFn) {
        MTLRenderPipelineDescriptor *ds = [MTLRenderPipelineDescriptor new];
        ds.vertexFunction = d.vertexFunction;
        ds.fragmentFunction = sharpFn;
        ds.colorAttachments[0].pixelFormat = format;
        madeSharp = [device newRenderPipelineStateWithDescriptor:ds error:nil];
    }
    if (!made || !fg3_queue) {
        fprintf(stderr, "winmac_metal: FG factor 3 unavailable, going on with 2: %s\n", e.localizedDescription.UTF8String ?: "no queue");
        fg3_bad = 1;
        return NO;
    }
    fg3_copy = made;
    fg3_copy_sharp = madeSharp ?: made;
    fg3_copy_format = format;
    return YES;
}

// A set of three textures of the layer's size, or -1. Waits for one as the ordinary way waits for a drawable, and holds
// the title back in the same way: two frames are under way at most. Not under submit_lock.
static void fg3_drain(void);
static int fg3_take(void)
{
    CGSize size = layer.drawableSize;
    MTLPixelFormat format = layer.pixelFormat;
    if (size.width < 1 || size.height < 1) return -1;
    if (fg3_copy_format != format) fg3_drain();
    if (!fg3_init(format)) return -1;
    if (dispatch_semaphore_wait(fg3_free, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC))) return -1;
    int set = 0;
    os_unfair_lock_lock(&fg3_lock);
    while (set < FG3_SETS - 1 && fg3_sets[set].busy) set++;
    fg3_sets[set].busy = 1;
    os_unfair_lock_unlock(&fg3_lock);
    FG3Set *s = &fg3_sets[set];
    s->writes = [WinMacFG3Writes new];
    for (int i = 0; i < 4; i++) {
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
    dispatch_async(fg3_line, ^{ fg3_clock = (FG3Clock){0}; dispatch_semaphore_signal(idle); });
    if (dispatch_semaphore_wait(idle, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC))) {
        os_unfair_lock_lock(&fg3_hand);
        atomic_fetch_add(&fg3_turn, 1);
        os_unfair_lock_unlock(&fg3_hand);
    }
    while (atomic_load(&fg3_showing) > 0 && CACurrentMediaTime() < until) usleep(1000);
}

// The set's pictures are drawn once `ev` reaches `value`. `made`: 0 to 3 of them were made. Never waits.
static void fg3_submit(int set, int made, id<MTLSharedEvent> ev, u64 value, int limit_s, double dt, u64 frame, BOOL fresh)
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
                fg3_give_up(set);
                return;
            }
            if (writes->failed) { // (the queue's own recovery has been told)
                fg3_clock = (FG3Clock){0};
                fg3_give_back(set);
                return;
            }
            const int count = made + 1;
            double ready = CACurrentMediaTime();
            atomic_store_explicit(&fg_hud_active_factor, count, memory_order_relaxed);
            static u64 fg4_stat_frames = 0, fg4_stat_made = 0, fg4_stat_stale = 0;
            static double fg4_stat_last_t = 0.0;
            fg4_stat_frames++;
            fg4_stat_made += (u64)made;
            if (fg4_stat_last_t <= 0.0) fg4_stat_last_t = ready;
            else if (ready - fg4_stat_last_t >= 5.0) {
                fprintf(stderr, "winmac_metal: fg%d telemetry: frames=%llu avg_made=%.2f stale=%llu lead_ms=%.1f\n",
                        fg3_factor(), fg4_stat_frames,
                        fg4_stat_frames ? (double)fg4_stat_made / (double)fg4_stat_frames : 0.0,
                        fg4_stat_stale, FG3_LEAD * 1000.0);
                fg4_stat_frames = 0; fg4_stat_made = 0; fg4_stat_stale = 0;
                fg4_stat_last_t = ready;
            }
            double due[4];
            static int fg4_trace;
            const BOOL log4 = (count >= 4 && fg4_trace < 3);
            if (log4) {
                fg4_trace++;
                fprintf(stderr, "winmac_metal: FG4 trace frame=%llu count=%d ready=%.3f dt=%.4f\n", frame, count, ready, dt);
            }
            if (fresh) fg3_clock = (FG3Clock){0};
            fg3_plan(&fg3_clock, ready, dt, count, due);
            if (trace) fprintf(stderr, "pace32 triple frame=%llu made=%d ready_ns=%llu due_ns=%llu dt_us=%.0f\n",
                               frame, made, (u64)(ready * 1e9), (u64)(due[count - 1] * 1e9), dt * 1e6);
            BOOL handed = NO;
            for (int i = 0; i < count; i++) @autoreleasepool {
                BOOL real = i == count - 1;
                if (!real && fg3_stale(CACurrentMediaTime(), due[i], dt, count)) {
                    fg4_stat_stale++;
                    if (log4) fprintf(stderr, "winmac_metal: FG4 trace frame=%llu skip stale i=%d\n", frame, i);
                    continue;
                }
                if (log4) fprintf(stderr, "winmac_metal: FG4 trace frame=%llu nextDrawable i=%d real=%d\n", frame, i, real);
                id<CAMetalDrawable> d = [layer nextDrawable];
                if (!d) {
                    if (log4) fprintf(stderr, "winmac_metal: FG4 trace frame=%llu nextDrawable nil i=%d\n", frame, i);
                    break; // hidden or minimised: a second has gone by
                }
                os_unfair_lock_lock(&fg3_hand);
                if (atomic_load(&fg3_turn) != turn) { os_unfair_lock_unlock(&fg3_hand); break; } // the ordinary way has taken over
                if (!real && fg3_stale(CACurrentMediaTime(), due[i], dt, count)) { os_unfair_lock_unlock(&fg3_hand); continue; } // (the wait for it was too long)
                MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                pass.colorAttachments[0].texture = d.texture;
                pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                pass.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLCommandBuffer> cb = [fg3_queue commandBuffer];
                id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass];
                const BOOL useSharp = !real && fg3_copy_sharp;
                [e setRenderPipelineState:useSharp ? fg3_copy_sharp : fg3_copy];
                [e setFragmentTexture:fg3_sets[set].tex[real ? 3 : i] atIndex:0];
                if (useSharp) {
                    // Per-factor adaptive sharpen: strongest at midpoint (1/2), lighter at 1/4, 3/4, 1/3, 2/3.
                    // Slightly softer base on HDR10 formats (PQ) to keep bright lights clean.
                    const BOOL isHDR = (fg3_copy_format == MTLPixelFormatBGR10A2Unorm ||
                                        fg3_copy_format == MTLPixelFormatRGB10A2Unorm ||
                                        fg3_copy_format == MTLPixelFormatRGBA16Float);
                    float base = (count == 4) ? ((i == 1) ? 0.20f : 0.12f) : 0.15f;
                    float strength = isHDR ? (base * 0.85f) : base;
                    [e setFragmentBytes:&strength length:sizeof(strength) atIndex:0];
                }
                [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [e endEncoding];
                if (trace) pace_display(d, frame, real ? 0 : i + 1);
                fg3_writes(writes); // (a copy holds the textures as a write does)
                [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
                    fg3_written(writes, NO);
                    if (done.error) fg3_copy_failed(done.error);
                    if (real) fg3_give_back(set);
                }];
                atomic_fetch_add(&fg3_showing, 1);
                [d addPresentedHandler:^(id<MTLDrawable> shown) { (void)shown; atomic_fetch_sub(&fg3_showing, 1); }];
                [cb presentDrawable:d atTime:due[i]];
                [cb commit];
                if (log4) fprintf(stderr, "winmac_metal: FG4 trace frame=%llu committed i=%d due=%.3f\n", frame, i, due[i]);
                os_unfair_lock_unlock(&fg3_hand);
                handed = real;
            }
            if (!handed) {
                fg3_clock = (FG3Clock){0};
                fg3_give_up(set);
            }
        }
    });
}
