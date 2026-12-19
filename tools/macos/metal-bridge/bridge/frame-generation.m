// MetalFX frame interpolation: its state, its interpolators and the snapshot of depth and motion they read.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// `WINMAC_METALFX_FG=1`: a frame between every two the title presents, made by
// MTLFXFrameInterpolator from the depth and motion vectors of the temporal upscale.
// MetalFX Frame Interpolation (`MTLFXFrameInterpolator`, macOS 26+).
// Live presentation FG (`WINMAC_METALFX_FG=1`) consumes the exact depth and
// motion-vector snapshots captured by `K_TEMPORAL_UPSCALE`, generates an
// intermediate frame with `MTLFXFrameInterpolator`, composites the crisp UI
// overlay onto both frames independently, and paces the real frame via
// non-blocking `presentDrawable:afterMinimumDuration:`.
static int mfx_fg_ok;
// The environment asks for it, whether or not this Mac has it (the settings menu's "default", entry 18).
static int mfx_fg_env;
static int mfx_fg_mtl4_ok;
static int fg_mv_scale_custom;
static float fg_mv_sx = 1.0f, fg_mv_sy = 1.0f;

#if WINMAC_HAVE_MFX_FG
struct mfx_fg_entry {
    int used;
    int failed;
    u64 color_fmt, depth_fmt, motion_fmt, ui_fmt, output_fmt;
    u64 in_w, in_h, out_w, out_h;
    u64 last_use;
    __strong id interp; // id<MTLFXFrameInterpolator> on macOS 26+
};
#define MFX_FG_CACHE_CAP 4
static struct mfx_fg_entry mfx_fg_cache[MFX_FG_CACHE_CAP];
static u64 mfx_fg_use_clock;
#endif

// Guarded by `submit_lock`; `fg_snap_valid` and `fg_prev_ready` are atomic for
// lock-free pre-checks before `[layer nextDrawable]`.
static _Atomic int fg_snap_valid;
static _Atomic int fg_prev_ready;
static id<MTLTexture> fg_depth_r32f;
static u64 fg_depth_w, fg_depth_h, fg_depth_fmt, fg_depth_usage;
static id<MTLTexture> fg_motion_snap;
static u64 fg_mv_w, fg_mv_h, fg_mv_fmt, fg_mv_usage;
static id<MTLTexture> fg_prev_color;
static u64 fg_prev_w, fg_prev_h, fg_prev_fmt, fg_prev_usage;
static id<MTLTexture> fg_curr_color;
static u64 fg_curr_w, fg_curr_h, fg_curr_fmt, fg_curr_usage;
static id<MTLTexture> fg_interp_out;
static u64 fg_out_w, fg_out_h, fg_out_fmt, fg_out_usage;
static NSUInteger fg_snap_w, fg_snap_h;
static float fg_snap_mv_sx = 1.0f, fg_snap_mv_sy = 1.0f;
static float fg_snap_near = 0.1f, fg_snap_far = 1000.0f, fg_snap_fov = 60.0f, fg_snap_dt = 0.0f;
static int fg_snap_depth_rev = 1;
static int fg_snap_reset = 0;
// With UI split on, fg_curr_color is filled just before a final UI draw.
// Keep the target alive until present verifies that it really was displayed.
static id<MTLTexture> fg_composite_target;
static MTLTextureUsage fg_ui_color_extra_usage;
static BOOL fg_prev_split, fg_was_projected;
// Start on MetalFX and require six quiet snapshots before returning to
// projection. Both paths keep the scene colour pair up to date.
static _Atomic unsigned fg_motion_hold = 6;
static void fg_motion_result(BOOL fast)
{
    if (fast) {
        atomic_store(&fg_motion_hold, 6);
    } else {
        unsigned left = atomic_load(&fg_motion_hold);
        if (left) atomic_compare_exchange_strong(&fg_motion_hold, &left, left - 1);
    }
}
static void fg_drop_projection(void)
{
    fg_composite_target = nil;
    fg_project_ready = fg_prev_split = fg_was_projected = NO;
}
static u64 fg_prev_time_ns;
static double fg_ema_dt = 1.0 / 30.0;
static int fg_need_reset = 1;
static u64 fg_interp_count;
static id<MTLComputePipelineState> fg_snap_pso[2]; // 0 = depth2d, 1 = r32f
static int fg_snap_pso_failed;

static int mfx_is_depth_format(MTLPixelFormat f)
{
    return f == MTLPixelFormatDepth32Float
        || f == MTLPixelFormatDepth32Float_Stencil8
        || f == MTLPixelFormatDepth16Unorm
        || f == MTLPixelFormatDepth24Unorm_Stencil8;
}

static void mfx_fg_init_once(void)
{
#if WINMAC_HAVE_MFX_FG
    if (@available(macOS 26.0, *)) {
        if ([MTLFXFrameInterpolatorDescriptor class]) {
            mfx_fg_ok = [MTLFXFrameInterpolatorDescriptor supportsDevice:device] ? 1 : 0;
            mfx_fg_mtl4_ok = [MTLFXFrameInterpolatorDescriptor supportsMetal4FX:device] ? 1 : 0;
        }
    }
#endif
    // F10 can enable interpolation after an FG-off launch. The motion guard
    // needs its kernel before it can release the initial six-frame hold.
    if (mfx_fg_ok && fg_project_enabled) fg_project_compile(device);
    const char *fg = getenv("WINMAC_METALFX_FG");
    if (fg && fg[0] && strcmp(fg, "0") != 0 && strcasecmp(fg, "false") != 0 && strcasecmp(fg, "off") != 0) {
        mfx_fg_env = 1;
        if (mfx_fg_ok) {
            mfx_fg_enabled = 1;
            const char *mvs = getenv("WINMAC_METALFX_FG_MV_SCALE");
            if (mvs && mvs[0]) {
                float sx = 0.0f, sy = 0.0f;
                if (sscanf(mvs, "%f,%f", &sx, &sy) == 2) {
                    fg_mv_scale_custom = 1;
                    fg_mv_sx = sx;
                    fg_mv_sy = sy;
                }
            }
            fprintf(stderr, "winmac_metal: MetalFX Frame Interpolation enabled (fg=1, metal4fx=%d, mv_scale=%s)\n",
                    mfx_fg_mtl4_ok, fg_mv_scale_custom ? mvs : "temporal-input-px");
        } else {
            fprintf(stderr, "winmac_metal: WINMAC_METALFX_FG=1 requested but MTLFXFrameInterpolator is unavailable on this OS/GPU; falling back\n");
        }
    } else {
        fprintf(stderr, "winmac_metal: frame generation not asked for (WINMAC_METALFX_FG is %s; tools/macos/repro-native.sh and play-logged.sh set it to 1)\n",
                fg && fg[0] ? fg : "unset");
    }
}

// Read once, at the first present or temporal upscale.
static void mfx_fg_init(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mfx_fg_init_once(); });
}

// Why frame generation makes no frame, said once for each reason (a log used to show nothing at all for most).
static void fg_idle(unsigned reason, const char *why)
{
    static _Atomic unsigned said;
    if (atomic_fetch_or(&said, 1u << reason) & (1u << reason)) return;
    fprintf(stderr, "winmac_metal: frame generation makes no frame: %s\n", why);
}

struct fg_snap_args { uint32_t w, h; float mv_sx, mv_sy; uint32_t depth_rev, clean; };

// WINMAC_METALFX_FG_CLEAN (a switch so that the two can be compared; the settings menu changes it while the title
// runs, entry 18): frame interpolation gets the motion
// vectors mended by the pass below and the title's own camera planes, field of view and frame time. Off, it gets the
// motion vectors as the title wrote them and the fixed camera it had before (near 0.1, far 1000, 60 degrees).
static int fg_clean_env(void)
{
    const char *e = getenv("WINMAC_METALFX_FG_CLEAN");
    return e && e[0] && strcmp(e, "0") != 0;
}
static int fg_clean_on = -1;
static int fg_clean(void)
{
    if (fg_clean_on < 0) fg_clean_on = fg_clean_env();
    return fg_clean_on;
}
// WINMAC_METALFX_FG_HITCH_SKIP (default off; "1" enables): bail out of
// `afterMinimumDuration:` hold on moderate frame hitches (>1.35x EMA and >50 ms)
// and skip encoding an interpolated frame on severe hitches (>2.0x EMA and >80 ms).
static int fg_hitch_skip_on(void)
{
    static int v = -1;
    if (v < 0) {
        const char *e = getenv("WINMAC_METALFX_FG_HITCH_SKIP");
        v = (e && strcmp(e, "1") == 0) ? 1 : 0;
    }
    return v;
}

// Gated by `clean`, the switch above. There is no explicit interpolate command; only the interpolation at the
// present.
// Combined single-pass compute pipeline for MetalFX Frame Interpolation:
// converts/copies active-rect depth into R32Float, inpaints non-finite and
// out-of-screen sentinel motion vectors (e.g. -10000.0) from the closest-depth
// valid neighbor (7x7). Mode 2 preserves all valid motion. Mode 1 also
// dilates foreground motion over a 3x3 neighborhood.
static id<MTLComputePipelineState> mfx_fg_snap_pipeline(int depth_is_r32f)
{
    int idx = depth_is_r32f ? 1 : 0;
    if (fg_snap_pso[idx] || fg_snap_pso_failed || !device) return fg_snap_pso[idx];
    static NSString *const src =
        @"#include <metal_stdlib>\n"
        @"using namespace metal;\n"
        @"struct FgSnapArgs { uint w; uint h; float mv_sx; float mv_sy; uint depth_rev; uint clean; };\n"
        @"static inline bool mv_is_bad(float4 mv, FgSnapArgs a) {\n"
        @"    float2 px = mv.xy * float2(a.mv_sx, a.mv_sy);\n"
        @"    return !isfinite(mv.x) || !isfinite(mv.y)\n"
        @"        || fabs(mv.x) > 4096.0f || fabs(mv.y) > 4096.0f\n"
        @"        || fabs(px.x) > float(a.w) || fabs(px.y) > float(a.h);\n"
        @"}\n"
        @"static inline bool depth_is_closer(float cand, float cur, uint depth_rev) {\n"
        @"    return depth_rev != 0u ? (cand > cur) : (cand < cur);\n"
        @"}\n"
        @"static inline float read_depth(depth2d<float, access::read> d, uint2 p) { return d.read(p); }\n"
        @"static inline float read_depth(texture2d<float, access::read> d, uint2 p) { return d.read(p).r; }\n"
        @"#if FG_TILED\n"
        @"// One 16x16 dispatch group plus a three-pixel halo. Repeated edge\n"
        @"// candidates cannot change the first winner of a strict depth test.\n"
        @"constant uint tileCount = 22 * 22;\n"
        @"static inline uint2 tile_pixel(uint2 origin, int i, constant FgSnapArgs &a) {\n"
        @"    int2 p = int2(origin) + int2(i % 22, i / 22) - 3;\n"
        @"    return uint2(clamp(p, int2(0), int2(a.w, a.h) - 1));\n"
        @"}\n"
        @"template<int radius>\n"
        @"static inline int nearest(threadgroup const float *tile, int center, float best, uint rev) {\n"
        @"    int winner = -1;\n"
        @"    #pragma unroll\n"
        @"    for (int y = -radius; y <= radius; y++) {\n"
        @"        #pragma unroll\n"
        @"        for (int x = -radius; x <= radius; x++) {\n"
        @"            int i = center + y * 22 + x;\n"
        @"            float z = tile[i];\n"
        @"            bool closer = depth_is_closer(z, best, rev);\n"
        @"            best = select(best, z, closer);\n"
        @"            winner = select(winner, i, closer);\n"
        @"        }\n"
        @"    }\n"
        @"    return winner;\n"
        @"}\n"
        @"#else\n"
        @"constant uint tileCount = 1;\n"
        @"template<bool motion_first, typename Depth>\n"
        @"static inline float4 repair(Depth src_d, texture2d<float, access::read> src_m,\n"
        @"                           constant FgSnapArgs &a, uint2 gid, bool bad, float best_d, float4 best_m) {\n"
        @"    int rad = bad ? 3 : 1;\n"
        @"    int x0 = max(0, int(gid.x) - rad);\n"
        @"    int x1 = min(int(a.w) - 1, int(gid.x) + rad);\n"
        @"    int y0 = max(0, int(gid.y) - rad);\n"
        @"    int y1 = min(int(a.h) - 1, int(gid.y) + rad);\n"
        @"    for (int ny = y0; ny <= y1; ny++) {\n"
        @"        for (int nx = x0; nx <= x1; nx++) {\n"
        @"            uint2 np = uint2(uint(nx), uint(ny));\n"
        @"            float4 nm;\n"
        @"            if (motion_first) {\n"
        @"                nm = src_m.read(np);\n"
        @"                if (mv_is_bad(nm, a)) continue;\n"
        @"            }\n"
        @"            float nd = read_depth(src_d, np);\n"
        @"            if (!isfinite(nd) || !depth_is_closer(nd, best_d, a.depth_rev)) continue;\n"
        @"            if (!motion_first) {\n"
        @"                nm = src_m.read(np);\n"
        @"                if (mv_is_bad(nm, a)) continue;\n"
        @"            }\n"
        @"            best_d = nd;\n"
        @"            best_m = nm;\n"
        @"        }\n"
        @"    }\n"
        @"    return best_m;\n"
        @"}\n"
        @"#endif\n"
        @"template<typename Depth>\n"
        @"static inline void snapshot(Depth src_d, texture2d<float, access::read> src_m,\n"
        @"                            texture2d<float, access::write> dst_d, texture2d<float, access::write> dst_m,\n"
        @"                            constant FgSnapArgs &a, uint2 gid, threadgroup float *tile) {\n"
        @"#if FG_TILED\n"
        @"    uint2 local = gid % 16u, origin = gid - local;\n"
        @"    if (a.clean != 0u) {\n"
        @"        // All lanes, including padding on the last group, must reach the barrier.\n"
        @"        for (uint i = local.y * 16 + local.x; i < tileCount; i += 256) {\n"
        @"            uint2 p = tile_pixel(origin, i, a);\n"
        @"            float z = read_depth(src_d, p);\n"
        @"            bool skip = !isfinite(z) || mv_is_bad(src_m.read(p), a);\n"
        @"            tile[i] = skip ? (a.depth_rev != 0u ? -FLT_MAX : FLT_MAX) : z;\n"
        @"        }\n"
        @"        threadgroup_barrier(mem_flags::mem_threadgroup);\n"
        @"    }\n"
        @"#endif\n"
        @"    if (gid.x >= a.w || gid.y >= a.h) return;\n"
        @"    float d0 = read_depth(src_d, gid);\n"
        @"    float d_clean = isfinite(d0) ? d0 : (a.depth_rev != 0u ? 0.0f : 1.0f);\n"
        @"    dst_d.write(float4(d_clean, 0.0f, 0.0f, 1.0f), gid);\n"
        @"    float4 m0 = src_m.read(gid);\n"
        @"    if (a.clean == 0u) { dst_m.write(m0, gid); return; }\n"
        @"    bool bad = mv_is_bad(m0, a);\n"
        // Vote before valid lanes return. In a solid patch of invalid motion,
        // reject sentinels before fetching depth. Else skip motion reads for
        // neighbors that cannot win. Both paths keep the same tie order.
        @"#if !FG_TILED\n"
        @"    bool motion_first = simd_all(bad);\n"
        @"#endif\n"
        @"    if (a.clean == 2u && !bad) { dst_m.write(m0, gid); return; }\n"
        @"    float4 best_m = bad ? float4(0.0f) : m0;\n"
        @"    float best_d = bad ? (a.depth_rev != 0u ? -1.0f : 2.0f) : d_clean;\n"
        @"#if FG_TILED\n"
        @"    int center = (local.y + 3) * 22 + local.x + 3;\n"
        @"    int winner = bad ? nearest<3>(tile, center, best_d, a.depth_rev)\n"
        @"                     : nearest<1>(tile, center, best_d, a.depth_rev);\n"
        @"    if (winner >= 0) best_m = src_m.read(tile_pixel(origin, winner, a));\n"
        @"#else\n"
        @"    if (motion_first) best_m = repair<true>(src_d, src_m, a, gid, bad, best_d, best_m);\n"
        @"    else best_m = repair<false>(src_d, src_m, a, gid, bad, best_d, best_m);\n"
        @"#endif\n"
        @"    dst_m.write(best_m, gid);\n"
        @"}\n"
        @"kernel void fg_snap_depth_mv(\n"
        @"    depth2d<float, access::read> src_d [[texture(0)]],\n"
        @"    texture2d<float, access::read> src_m [[texture(1)]],\n"
        @"    texture2d<float, access::write> dst_d [[texture(2)]],\n"
        @"    texture2d<float, access::write> dst_m [[texture(3)]],\n"
        @"    constant FgSnapArgs &a [[buffer(0)]],\n"
        @"    uint2 gid [[thread_position_in_grid]])\n"
        @"{\n"
        @"    threadgroup float tile[tileCount];\n"
        @"    snapshot(src_d, src_m, dst_d, dst_m, a, gid, tile);\n"
        @"}\n"
        @"kernel void fg_snap_r32f_mv(\n"
        @"    texture2d<float, access::read> src_d [[texture(0)]],\n"
        @"    texture2d<float, access::read> src_m [[texture(1)]],\n"
        @"    texture2d<float, access::write> dst_d [[texture(2)]],\n"
        @"    texture2d<float, access::write> dst_m [[texture(3)]],\n"
        @"    constant FgSnapArgs &a [[buffer(0)]],\n"
        @"    uint2 gid [[thread_position_in_grid]])\n"
        @"{\n"
        @"    threadgroup float tile[tileCount];\n"
        @"    snapshot(src_d, src_m, dst_d, dst_m, a, gid, tile);\n"
        @"}\n";
    NSError *err = nil;
    // The snapshot shader relies on isfinite() for both depth and motion.
    MTLCompileOptions *options = nil;
    const char *safe = getenv("WINMAC_METALFX_FG_SAFE_MATH");
    if (safe && !strcmp(safe, "1")) {
        options = [MTLCompileOptions new];
        options.mathMode = MTLMathModeSafe;
    }
    const char *tiled = getenv("WINMAC_METALFX_FG_TILED");
    if (tiled && !strcmp(tiled, "1")) {
        if (!options) options = [MTLCompileOptions new];
        options.preprocessorMacros = @{@"FG_TILED": @1};
    }
    id<MTLLibrary> lib = [device newLibraryWithSource:src options:options error:&err];
    NSString *names[2] = { @"fg_snap_depth_mv", @"fg_snap_r32f_mv" };
    for (int i = 0; i < 2; i++) {
        id<MTLFunction> fn = lib ? [lib newFunctionWithName:names[i]] : nil;
        fg_snap_pso[i] = fn ? [device newComputePipelineStateWithFunction:fn error:&err] : nil;
    }
    if (!fg_snap_pso[0] || !fg_snap_pso[1]) {
        fg_snap_pso_failed = 1;
        fprintf(stderr, "winmac_metal: fg_snap pipeline failed: %s\n",
                err.localizedDescription.UTF8String ?: "?");
    }
    return fg_snap_pso[idx];
}

static id<MTLTexture> mfx_ensure_private_tex(
    __strong id<MTLTexture> *slot, u64 *sw, u64 *sh, u64 *sfmt, u64 *susage,
    NSUInteger w, NSUInteger h, MTLPixelFormat fmt, MTLTextureUsage usage,
    NSMutableArray *cb_retain)
{
    if (*slot && *sw == (u64)w && *sh == (u64)h && *sfmt == (u64)fmt
        && ((*susage & (u64)usage) == (u64)usage)) {
        return *slot;
    }
    if (*slot) {
        if (cb_retain) [cb_retain addObject:*slot];
        os_unfair_lock_lock(&residency_lock);
        [residency removeAllocation:*slot];
        os_unfair_lock_unlock(&residency_lock);
        *slot = nil;
    }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                  width:w
                                                                                 height:h
                                                                              mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    td.usage = usage;
    id<MTLTexture> t = [device newTextureWithDescriptor:td];
    if (!t) return nil;
    make_resident(t);
    *slot = t;
    *sw = (u64)w;
    *sh = (u64)h;
    *sfmt = (u64)fmt;
    *susage = (u64)usage;
    return t;
}

#include "fg-pass-capture.h"

#if WINMAC_HAVE_MFX_FG
API_AVAILABLE(macos(26.0))
static id<MTLFXFrameInterpolator> mfx_get_frame_interpolator(
    MTLPixelFormat color_fmt, MTLPixelFormat depth_fmt, MTLPixelFormat motion_fmt,
    MTLPixelFormat ui_fmt, MTLPixelFormat output_fmt,
    NSUInteger in_w, NSUInteger in_h, NSUInteger out_w, NSUInteger out_h)
{
    if (!mfx_fg_ok || !in_w || !in_h || !out_w || !out_h) return nil;
    int victim = 0;
    u64 oldest = ~0ull;
    for (int i = 0; i < MFX_FG_CACHE_CAP; i++) {
        struct mfx_fg_entry *e = &mfx_fg_cache[i];
        if (e->used && e->color_fmt == (u64)color_fmt && e->depth_fmt == (u64)depth_fmt
            && e->motion_fmt == (u64)motion_fmt && e->ui_fmt == (u64)ui_fmt
            && e->output_fmt == (u64)output_fmt
            && e->in_w == (u64)in_w && e->in_h == (u64)in_h
            && e->out_w == (u64)out_w && e->out_h == (u64)out_h) {
            e->last_use = ++mfx_fg_use_clock;
            return e->failed ? nil : (id<MTLFXFrameInterpolator>)e->interp;
        }
        if (!e->used) { victim = i; oldest = 0; }
        else if (e->last_use < oldest) { oldest = e->last_use; victim = i; }
    }
    MTLFXFrameInterpolatorDescriptor *d = [MTLFXFrameInterpolatorDescriptor new];
    d.colorTextureFormat = color_fmt;
    d.outputTextureFormat = output_fmt;
    d.depthTextureFormat = depth_fmt;
    d.motionTextureFormat = motion_fmt;
    if (ui_fmt != MTLPixelFormatInvalid) d.uiTextureFormat = ui_fmt;
    d.inputWidth = in_w;
    d.inputHeight = in_h;
    d.outputWidth = out_w;
    d.outputHeight = out_h;
    id<MTLFXFrameInterpolator> fg = [d newFrameInterpolatorWithDevice:device];
    struct mfx_fg_entry *slot = &mfx_fg_cache[victim];
    slot->used = 1;
    slot->failed = (fg == nil) ? 1 : 0;
    slot->color_fmt = (u64)color_fmt;
    slot->depth_fmt = (u64)depth_fmt;
    slot->motion_fmt = (u64)motion_fmt;
    slot->ui_fmt = (u64)ui_fmt;
    slot->output_fmt = (u64)output_fmt;
    slot->in_w = (u64)in_w;
    slot->in_h = (u64)in_h;
    slot->out_w = (u64)out_w;
    slot->out_h = (u64)out_h;
    slot->last_use = ++mfx_fg_use_clock;
    slot->interp = fg;
    if (!fg) {
        static _Atomic u64 fg_fail;
        if (atomic_fetch_add(&fg_fail, 1) < 4)
            fprintf(stderr, "winmac_metal: MTLFXFrameInterpolator creation failed (%lux%lu c=%lu d=%lu mv=%lu ui=%lu -> %lux%lu o=%lu)\n",
                    (unsigned long)in_w, (unsigned long)in_h, (unsigned long)color_fmt,
                    (unsigned long)depth_fmt, (unsigned long)motion_fmt, (unsigned long)ui_fmt,
                    (unsigned long)out_w, (unsigned long)out_h, (unsigned long)output_fmt);
        return nil;
    }
    return fg;
}
#endif

// The frame-rate overlay of the last real frame, for the interpolated one.
static struct fps_hud_uniform fg_hud_last;
static int fg_hud_saved;
