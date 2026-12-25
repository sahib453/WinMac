#pragma once
// Apple family 9, measured on M3 Max only. On HDR10 the single-quad pass into the
// presented texture encodes PQ. Look one pass earlier for the HUD.
// Under submit_lock. Never write to a title texture.
static struct {
    NSUInteger width, height;
    MTLPixelFormat fmt;
    const void *scene;
    BOOL layer, saved, final;
} hdr_ui;
static id<MTLComputePipelineState> hdr_ui_encode;

static void hdr_ui_reset(void)
{
    if (hdr_ui.final) fg_composite_target = nil;
    memset(&hdr_ui, 0, sizeof hdr_ui);
}

// On M3 Max, 32 by 8 covers 1080p with a quarter as many groups as 8 by 8.
// dispatchThreads also handles partial groups at other output sizes.
static inline MTLSize hdr_ui_group_size(void)
{
    return MTLSizeMake(32, 8, 1);
}

// Convert the uncomposited scene (nits) into the same ST 2084 space as
// the final picture. MetalFX receives the latter as its composited UI.
static BOOL hdr_ui_prepare(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *source =
            @"#include <metal_stdlib>\nusing namespace metal;\n"
            @"kernel void encodeScene(texture2d<float,access::read> src [[texture(0)]],"
            @" texture2d<float,access::write> dst [[texture(1)]], uint2 p [[thread_position_in_grid]]) {"
            @" float3 v = pow(saturate(src.read(p).rgb * 0.0001f), 2610.0f / 16384.0f);"
            @" float3 pq = pow((0.8359375f + 18.8515625f*v) / (1.0f + 18.6875f*v), 2523.0f / 32.0f);"
            @" dst.write(float4(pq,1),p); }";
        NSError *e = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:source options:nil error:&e];
        id<MTLFunction> fn = [lib newFunctionWithName:@"encodeScene"];
        if (fn) hdr_ui_encode = [device newComputePipelineStateWithFunction:fn error:&e];
        if (!hdr_ui_encode) fprintf(stderr, "winmac_metal: HDR UI scene conversion unavailable: %s\n",
                                    e.localizedDescription.UTF8String ?: "no kernel");
    });
    return hdr_ui_encode != nil;
}

static BOOL hdr_ui_one_draw(const u64 *w, u64 at, u64 count)
{
    BOOL drew = NO;
    while (at < count) {
        u64 op = w[at] & 65535, len = (w[at] >> 16) & 65535;
        if (!len || len > count - at || op == K_PASS) return NO;
        if (op == K_END_PASS) return len == 1 && drew;
        if (op == K_DRAW || op == K_DRAW_INDEXED) {
            if (drew || len != (op == K_DRAW ? 6 : 9)) return NO;
            drew = YES;
        }
        if (op == K_DRAW_MESH || op == K_DRAW_GEOMETRY) return NO;
        at += len;
    }
    return NO;
}

// Match a full-size scene, a cleared UI layer, one draw back into that
// same scene, and a final PQ draw. Only the third step needs a snapshot.
static BOOL hdr_ui_pass(id<MTLTexture> t, const u64 *o, const u64 *w, u64 at, u64 count)
{
    if (t.width != hdr_ui.width || t.height != hdr_ui.height || o[1]) return NO;
    MTLPixelFormat f = t.pixelFormat;
    if (f == MTLPixelFormatRG11B10Float) {
        const void *base = (__bridge const void *)(t.parentTexture ?: t);
        BOOL over = hdr_ui.layer && base == hdr_ui.scene && !(o[2] & 65535)
            && t.sampleCount == 1 && t.textureType == MTLTextureType2D
            && (t.usage & MTLTextureUsageShaderRead) && hdr_ui_one_draw(w, at, count);
        hdr_ui.scene = base;
        hdr_ui.layer = hdr_ui.saved = NO;
        return over;
    }
    if ((f == MTLPixelFormatRGBA8Unorm || f == MTLPixelFormatRGBA8Unorm_sRGB) && (o[2] & 255) == 1) {
        hdr_ui.layer = hdr_ui.scene && !hdr_ui.saved;
    }
    if (f == hdr_ui.fmt && hdr_ui.saved && fg_composite_pipeline(o, w, at, count)) {
        fg_composite_target = t;
        hdr_ui.final = YES;
    }
    return NO;
}

// Use the last single-plane HDR present to size the next snapshot.
// Present still checks the actual target and colour space on every frame.
static void hdr_ui_next(id<MTLTexture> src, BOOL pq)
{
    hdr_ui_reset();
    if (fg_ui_split_enabled && gpu_family == 1009 && pq && src && src.pixelFormat == MTLPixelFormatRGB10A2Unorm) {
        hdr_ui.width = src.width;
        hdr_ui.height = src.height;
        hdr_ui.fmt = src.pixelFormat;
    }
}
