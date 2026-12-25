#!/bin/sh
# The steps after MetalFX's temporal scaler (tools/metal/bridge/mfx-calm.h) on the GPU, with made-up pictures:
# - a spot that blinks is held, one that grows brighter step by step is not;
# - strong blinking at a strong edge is held only with WINMAC_METALFX_CALM_EDGES;
# - the slanted outline of what moves loses its steps (WINMAC_METALFX_RIM), one that stands still stays as it was.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/mfx-calm.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/test.m" <<'OBJC'
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <math.h>
typedef uint64_t u64;
static id<MTLDevice> device;
static int mfx_ensure_private_tex(__strong id<MTLTexture> *t, u64 *w, u64 *h, u64 *f, u64 *u, NSUInteger tw, NSUInteger th,
                                  MTLPixelFormat pf, MTLTextureUsage us, NSMutableArray *r)
{
    (void)w; (void)h; (void)f; (void)u; (void)r;
    if (*t) return 1;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:tw height:th mipmapped:NO];
    d.usage = us; d.storageMode = MTLStorageModePrivate;
    return (*t = [device newTextureWithDescriptor:d]) != nil;
}
#include "mfx-calm.h"
enum { IW = 96, IH = 60, W = 256, H = 160 }; // 2.67 times, as 864x540 to 2304x1440
static id<MTLCommandQueue> q;
static id<MTLTexture> tex(MTLPixelFormat f, int w, int h)
{
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | (f == MTLPixelFormatDepth32Float ? 0 : MTLTextureUsageShaderWrite);
    d.storageMode = MTLStorageModePrivate;
    return [device newTextureWithDescriptor:d];
}
static void put(id<MTLCommandBuffer> cb, id<MTLTexture> t, const void *p, size_t px)
{
    id<MTLBuffer> b = [device newBufferWithBytes:p length:t.width * t.height * px options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
    [e copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:t.width * px sourceBytesPerImage:t.width * t.height * px
           sourceSize:MTLSizeMake(t.width, t.height, 1) toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [e endEncoding];
}
static __fp16 pic[H][W][4], shown[H][W][4], mv[IH][IW][2];
static float z[IH][IW];
// One frame: search, hold and, for `rim` >= 0, the finish. `shown` is what comes out.
static void frame(int fresh, uint32_t edges, float rim, float sharp)
{
    @autoreleasepool {
        static id<MTLTexture> cur, dep, mot, out;
        if (!cur) { cur = tex(MTLPixelFormatRGBA16Float, W, H); dep = tex(MTLPixelFormatDepth32Float, IW, IH);
                    mot = tex(MTLPixelFormatRG16Float, IW, IH); out = tex(MTLPixelFormatRGBA16Float, W, H); }
        struct mfx_calm_tex t; int f = fresh;
        assert(mfx_calm_textures(W, H, nil, &t, &f));
        struct mfx_calm_args a = { { W, H }, { IW, IH }, { 1, 1 }, 0.8f, 0.85f, (uint32_t)f, edges };
        id<MTLCommandBuffer> cb = [q commandBuffer];
        put(cb, cur, pic, 8); put(cb, dep, z, 4); put(cb, mot, mv, 4);
        id<MTLTexture> use[3][7] = { { cur, dep, mot, t.state, t.state_dst, t.guide, t.rim }, { cur, t.guide, t.hist, t.dst }, { t.dst, out, t.rim } };
        struct { uint32_t w, h; float sharpness, rim; } fa = { W, H, sharp, rim };
        for (int k = 0; k < 3; k++) {
            id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            id<MTLComputePipelineState> p = mfx_calm_pipeline(k == 2 ? 3 : k);
            assert(p);
            [e setComputePipelineState:p];
            for (int i = 0; i < 7; i++) if (use[k][i]) [e setTexture:use[k][i] atIndex:(NSUInteger)i];
            if (k == 2) [e setBytes:&fa length:sizeof fa atIndex:0]; else [e setBytes:&a length:sizeof a atIndex:0];
            [e dispatchThreadgroups:MTLSizeMake((k ? W : t.guide.width) / 8 + 1, (k ? H : t.guide.height) / 8 + 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [e endEncoding];
        }
        id<MTLBuffer> back = [device newBufferWithLength:sizeof shown options:MTLResourceStorageModeShared];
        id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
        [e copyFromTexture:out sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1)
                  toBuffer:back destinationOffset:0 destinationBytesPerRow:W * 8 destinationBytesPerImage:sizeof shown];
        [e endEncoding]; [cb commit]; [cb waitUntilCompleted];
        assert(cb.status == MTLCommandBufferStatusCompleted);
        memcpy(shown, back.contents, sizeof shown);
    }
}
static void fill(int x0, int x1, float v) { for (int y = 0; y < H; y++) for (int x = x0; x < x1; x++) for (int c = 0; c < 4; c++) pic[y][x][c] = c == 3 ? 1 : v; }
// How far the middle of the picture swings from frame to frame once the sums have settled, for a bar three pixels wide that
// is `a` and `b` in turn before `ground`.
static float swing(float ground, float a, float b, uint32_t edges)
{
    float last = 0, sum = 0;
    for (int f = 0; f < 60; f++) {
        fill(0, W, ground); fill(127, 130, f & 1 ? a : b);
        frame(f == 0, edges, 0, 0);
        float v = shown[80][128][0];
        if (f >= 40) sum += fabsf(v - last);
        last = v;
    }
    return sum / 20;
}
// Pixels between dark and bright along a slanted edge that is drawn in steps of a rendered pixel, `apart` pixels a frame
// against its background; and the largest change away from the edge.
static int between(float apart, float rim, float *away)
{
    for (int y = 0; y < IH; y++) for (int x = 0; x < IW; x++) { int on = x < 30 + y / 2; z[y][x] = on ? 0.05f : 0.002f; mv[y][x][0] = on ? -apart : 0; mv[y][x][1] = 0; }
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) for (int c = 0; c < 4; c++) pic[y][x][c] = c == 3 ? 1 : (x * IW / W < 30 + (y * IH / H) / 2) ? 0.05f : 0.6f;
    frame(1, 0, rim, 0);
    int n = 0; *away = 0;
    for (int y = 16; y < H - 16; y++) for (int x = 0; x < W; x++) {
        float v = shown[y][x][0], d = x * IW / (float)W - (30 + (y * IH / H) / 2);
        if (v > 0.1f && v < 0.5f) n++;
        if (fabsf(d) > 6) *away = fmaxf(*away, fabsf(v - (float)pic[y][x][0]));
    }
    return n;
}
int main(void)
{
    device = MTLCreateSystemDefaultDevice(); q = [device newCommandQueue];
    for (int y = 0; y < IH; y++) for (int x = 0; x < IW; x++) z[y][x] = 0.01f;
    float weak = swing(0.5f, 0.45f, 0.55f, 0);
    printf("blinks by 0.10: shown %.3f\n", weak); assert(weak < 0.06f);
    float strong = swing(6.0f, 1.0f, 4.0f, 0), held = swing(6.0f, 1.0f, 4.0f, 1);
    printf("blinks by 3 before a bright ground: shown %.2f, with CALM_EDGES %.2f\n", strong, held); assert(strong > 2.7f && held < 2.1f);
    float worst = 0;
    for (int f = 0; f < 60; f++) { float v = 0.2f * powf(1.03f, f); fill(0, W, v); frame(f == 0, 1, 0, 0); worst = fmaxf(worst, fabsf(shown[80][128][0] / v - 1)); }
    printf("grows brighter by 3 %% a frame: off by %.1f %% at most\n", 100 * worst); assert(worst < 0.01f);
    float away, a2, a3;
    int off = between(4, 0, &away), on = between(4, 1, &a2), still = between(0, 1, &a3);
    printf("slanted outline: %d pixels between dark and bright before, %d smoothed, %d where it stands still; elsewhere off by %.4f\n", off, on, still, fmaxf(away, fmaxf(a2, a3)));
    assert(off == 0 && on > 150 && still == 0 && away < 0.01f && a2 < 0.01f && a3 < 0.01f);
    puts("mfx-calm: PASS");
    return 0;
}
OBJC
/usr/bin/clang -mmacosx-version-min=14.0 -O1 -fobjc-arc -Wall -Wno-unused-function -iquote "$ROOT/tools/metal/bridge" "$TMP/test.m" \
    -framework Foundation -framework Metal -o "$TMP/test"
WINMAC_METALFX_RIM=1 "$TMP/test"
