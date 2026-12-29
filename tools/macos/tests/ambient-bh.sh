#!/bin/sh
# Verifies and benchmarks:
# 1. WINMAC_METAL_AMBIENT_BH (AMBIENT_BH=1/2 vs 0): exact-centroid Barnes-Hut multipole in ambient_place/ambient_gather.
# 2. WINMAC_METAL_AMBIENT_HOLD_EARLY (AMBIENT_HOLD_EARLY=1 vs 0): bit-exact early-exit in ambient_hold (cloth) and ambient_hold_f.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ambient-bh.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/test.m" <<'OBJC'
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "ambient-source.h"

enum { W = 1040, H = 656, PX = 160, PY = 90, CELLS = 64 * 36, CCELLS = 144 };

static int cmp_double(const void *a, const void *b) {
    double da = *(const double *)a, db = *(const double *)b;
    return (da > db) - (da < db);
}

static void sync_cb(id<MTLCommandBuffer> cb) {
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        NSLog(@"GPU error: %@", cb.error);
        exit(1);
    }
}

static double bench_gpu(id<MTLCommandQueue> q, int warmup, int iters, void (^encode)(id<MTLCommandBuffer>)) {
    for (int i = 0; i < warmup; i++) @autoreleasepool {
        id<MTLCommandBuffer> cb = [q commandBuffer];
        encode(cb);
        sync_cb(cb);
    }
    double times[64];
    int n = iters > 64 ? 64 : iters;
    for (int i = 0; i < n; i++) @autoreleasepool {
        id<MTLCommandBuffer> cb = [q commandBuffer];
        encode(cb);
        sync_cb(cb);
        times[i] = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
    }
    qsort(times, n, sizeof(double), cmp_double);
    return times[n / 2];
}

static id<MTLBuffer> make_priv_buf(id<MTLDevice> d, id<MTLCommandQueue> q, const void *src, size_t len) {
    id<MTLBuffer> priv = [d newBufferWithLength:len options:MTLResourceStorageModePrivate];
    if (src) {
        id<MTLBuffer> stg = [d newBufferWithBytes:src length:len options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        [b copyFromBuffer:stg sourceOffset:0 toBuffer:priv destinationOffset:0 size:len];
        [b endEncoding];
        sync_cb(cb);
    }
    return priv;
}

static void readback_buf(id<MTLDevice> d, id<MTLCommandQueue> q, id<MTLBuffer> priv, void *dst, size_t len) {
    id<MTLBuffer> stg = [d newBufferWithLength:len options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromBuffer:priv sourceOffset:0 toBuffer:stg destinationOffset:0 size:len];
    [b endEncoding];
    sync_cb(cb);
    memcpy(dst, stg.contents, len);
}

static id<MTLTexture> make_priv_tex(id<MTLDevice> d, id<MTLCommandQueue> q, int w, int h, MTLPixelFormat fmt, const void *src, size_t bpp) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> priv = [d newTextureWithDescriptor:td];
    if (src) {
        id<MTLBuffer> stg = [d newBufferWithBytes:src length:(size_t)w * h * bpp options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        [b copyFromBuffer:stg sourceOffset:0 sourceBytesPerRow:(size_t)w * bpp sourceBytesPerImage:(size_t)w * h * bpp
               sourceSize:MTLSizeMake(w, h, 1) toTexture:priv destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [b endEncoding];
        sync_cb(cb);
    }
    return priv;
}

static void readback_tex(id<MTLDevice> d, id<MTLCommandQueue> q, id<MTLTexture> priv, void *dst, size_t bpp) {
    size_t len = priv.width * priv.height * bpp;
    id<MTLBuffer> stg = [d newBufferWithLength:len options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromTexture:priv sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
            sourceSize:MTLSizeMake(priv.width, priv.height, 1) toBuffer:stg destinationOffset:0
     destinationBytesPerRow:priv.width * bpp destinationBytesPerImage:len];
    [b endEncoding];
    sync_cb(cb);
    memcpy(dst, stg.contents, len);
}

static uint16_t f32_to_f16(float f) {
    __fp16 h = (__fp16)f;
    uint16_t u;
    memcpy(&u, &h, 2);
    return u;
}

int main(void) { @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) { fprintf(stderr, "No Metal device\n"); return 1; }
    id<MTLCommandQueue> q = [dev newCommandQueue];
    NSError *e = nil;

    id<MTLComputePipelineState> (^mkpso)(id<MTLLibrary>, NSString *) = ^(id<MTLLibrary> l, NSString *name) {
        NSError *err = nil;
        id<MTLFunction> f = [l newFunctionWithName:name];
        id<MTLComputePipelineState> p = f ? [dev newComputePipelineStateWithFunction:f error:&err] : nil;
        if (!p) { NSLog(@"PSO %@: %@", name, err); exit(1); }
        return p;
    };

    // Compile 3 variants:
    // 0: baseline (BH=0, HOLD_EARLY=0)
    // 1: default family-9 (BH=1 inv_theta2=9, HOLD_EARLY=1)
    // 2: strict BH (BH=1 inv_theta2=16, HOLD_EARLY=1)
    id<MTLLibrary> libs[3];
    int bhVals[3] = { 0, 1, 1 }, thVals[3] = { 9, 9, 16 }, optVals[3] = { 0, 1, 1 };
    for (int m = 0; m < 3; m++) {
        MTLCompileOptions *co = [MTLCompileOptions new];
        co.mathMode = MTLMathModeSafe;
        co.preprocessorMacros = @{
            @"AMBIENT_RECIP": @1, @"AMBIENT_SHADE": @1, @"AMBIENT_UNROLL": @1,
            @"AMBIENT_UNROLL_AO": @0, @"AMBIENT_DEPTH_CACHE": @1, @"AMBIENT_SMOOTH": @1,
            @"AMBIENT_OCCLUSION_UNROLL": @0,
            @"AMBIENT_BH": @(bhVals[m]), @"AMBIENT_BH_INV_THETA2": @(thVals[m]),
            @"AMBIENT_HOLD_EARLY": @(optVals[m])
        };
        libs[m] = [dev newLibraryWithSource:@(AMBIENT_SOURCE) options:co error:&e];
        if (!libs[m]) { NSLog(@"AMBIENT_SOURCE mode %d failed: %@", m, e); return 1; }
    }

    // Two scenes: (0) typical outdoor road/buildings/cars/HDR lights, (1) dense foliage depth-cliff stress scene.
    static float zbuf[2][W * H];
    static uint32_t refl_init[W * H], cloth_init[W * H];
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        float zv;
        if (y < H / 4) zv = 999.0f;
        else if (y > (H * 5) / 8) {
            zv = 2.0f + (float)(H - y) * 0.16f;
            if (x > 260 && x < 430 && y > 430 && y < 560) zv = 5.4f + 0.01f * (x - 260);
            if (x > 640 && x < 790 && y > 460 && y < 580) zv = 8.1f + 0.01f * (y - 460);
        } else {
            int blk = x / 130;
            zv = (blk % 3 == 1 && y < (H * 45) / 100) ? 85.0f + 0.1f * x : 14.0f + (blk % 4) * 7.5f + 0.02f * (x % 130);
        }
        zbuf[0][y * W + x] = zv > 900.0f ? 0.0f : 0.1f / zv;
        float zvf = zv;
        if (y >= H / 4 && y < (H * 7) / 8 && ((x / 11 + y / 13) % 4 == 0)) zvf = 4.0f + ((x * 7 + y * 3) % 10);
        zbuf[1][y * W + x] = zvf > 900.0f ? 0.0f : 0.1f / zvf;
        int h = (x * 73 + y * 139) % 100;
        uint32_t eb = (h < 10) ? 20u : (h < 20) ? 12u : 15u;
        refl_init[y * W + x] = (eb << 27) | (140u << 18) | (160u << 9) | 150u;
        int hc = (x * 31 + y * 97) % 100;
        // Include zero, dark, mid, bright, and saturated neon pixels for cloth hold coverage.
        cloth_init[y * W + x] = (hc < 85) ? 0u
            : (hc < 94) ? ((11u << 27) | (120u << 18) | (120u << 9) | 120u)
            : (hc < 97) ? ((15u << 27) | (150u << 18) | (150u << 9) | 150u)
                        : ((20u << 27) | (280u << 18) | (20u << 9) | 10u);
    }

    size_t cells_bytes = (2 * CELLS + 2 + 4 * CCELLS) * 16;
    float *cd = calloc(1, cells_bytes);
    for (int i = 0; i < CELLS; i++) {
        int cx = i % 64, cy = i / 64;
        float base = (cy < 9) ? 2.5f : (cx > 20 && cx < 35) ? 0.08f : 0.7f;
        if ((cx == 12 && cy == 18) || (cx == 48 && cy == 22)) base = 12.0f;
        cd[i * 4 + 0] = base * (0.7f + 0.6f * ((i * 7919) % 101) / 100.0f);
        cd[i * 4 + 1] = base * (0.6f + 0.6f * ((i * 3571) % 101) / 100.0f);
        cd[i * 4 + 2] = base * (0.5f + 0.7f * ((i * 1993) % 101) / 100.0f);
        cd[i * 4 + 3] = 1.0f;
    }
    cd[CELLS * 4 + 0] = 0.7f; cd[CELLS * 4 + 1] = 0.65f; cd[CELLS * 4 + 2] = 0.6f; cd[CELLS * 4 + 3] = 1.0f;
    cd[(2 * CELLS + 1) * 4 + 0] = 0.14f; cd[(2 * CELLS + 1) * 4 + 1] = 0.14f; cd[(2 * CELLS + 1) * 4 + 2] = 0.16f; cd[(2 * CELLS + 1) * 4 + 3] = 1.0f;

    id<MTLBuffer> cells[3], pts[3], pz[3];
    for (int m = 0; m < 3; m++) {
        cells[m] = make_priv_buf(dev, q, cd, cells_bytes);
        pts[m]   = make_priv_buf(dev, q, NULL, PX * PY * 48);
        pz[m]    = make_priv_buf(dev, q, NULL, PX * PY * 16);
    }
    id<MTLTexture> depths[2] = {
        make_priv_tex(dev, q, W, H, MTLPixelFormatR32Float, zbuf[0], 4),
        make_priv_tex(dev, q, W, H, MTLPixelFormatR32Float, zbuf[1], 4)
    };
    id<MTLTexture> depth = depths[1];
    id<MTLTexture> small = make_priv_tex(dev, q, (W + 1) / 2, (H + 1) / 2, MTLPixelFormatR16Float, NULL, 2);
    id<MTLTexture> open0 = make_priv_tex(dev, q, W, H, MTLPixelFormatRG16Float, NULL, 4);
    id<MTLTexture> reflSrc = make_priv_tex(dev, q, W, H, MTLPixelFormatR32Uint, refl_init, 4);
    id<MTLTexture> clothSrc = make_priv_tex(dev, q, W, H, MTLPixelFormatR32Uint, cloth_init, 4);
    id<MTLTexture> lightOut[3];
    for (int m = 0; m < 3; m++) lightOut[m] = make_priv_tex(dev, q, W, H, MTLPixelFormatR32Uint, refl_init, 4);

    static uint16_t finit[(W / 2) * (H / 2) * 4];
    for (int i = 0; i < (W / 2) * (H / 2); i++) {
        uint16_t v = (i % 103 == 0) ? 0x7e00 /* NaN */
            : (i % 97 == 0) ? 0xbc00 /* -1.0 */
            : (i % 7 == 0) ? f32_to_f16(2.5f)
            : f32_to_f16(0.05f);
        finit[i * 4 + 0] = v; finit[i * 4 + 1] = v; finit[i * 4 + 2] = v; finit[i * 4 + 3] = f32_to_f16(1.0f);
    }
    id<MTLTexture> hfSrc = make_priv_tex(dev, q, W / 2, H / 2, MTLPixelFormatRGBA16Float, finit, 8);
    id<MTLTexture> hfOut[2];
    hfOut[0] = make_priv_tex(dev, q, W / 2, H / 2, MTLPixelFormatRGBA16Float, finit, 8);
    hfOut[1] = make_priv_tex(dev, q, W / 2, H / 2, MTLPixelFormatRGBA16Float, finit, 8);

    static float s[30] = {1.0f, 0.8f, 0.6f, 0.1f, 0.45f, 1.0f, 1.0f, 0, 0, 0, 0, 0, 0, 0, 0, 0.5f, 0.2f, 1.2f, 0.2f, 2.5f, 0, 0, 0, 0, 0, 0, 0, 0, 0.15f, 0};
    uint32_t *su = (uint32_t *)s; su[7] = W; su[8] = H; su[29] = 5;
    static float sc[30]; memcpy(sc, s, sizeof s); sc[15] = 0.15f; sc[28] = -1.0f;
    static float sf[30]; memcpy(sf, s, sizeof s); uint32_t *sfu = (uint32_t *)sf; sfu[7] = W / 2; sfu[8] = H / 2; sfu[26] = W; sfu[27] = H;

    // Warm up GPU clocks so BH=0 is timed at steady frequency.
    {
        id<MTLComputePipelineState> p_warm = mkpso(libs[0], @"ambient_gather");
        id<MTLBuffer> cw = cells[0], pw = pts[0], zw = pz[0];
        id<MTLTexture> dw = depths[0];
        bench_gpu(q, 5, 5, ^(id<MTLCommandBuffer> cb) {
            id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
            [en setComputePipelineState:p_warm];
            [en setBuffer:cw offset:0 atIndex:0]; [en setBuffer:pw offset:0 atIndex:1];
            [en setBytes:s length:sizeof s atIndex:2]; [en setBuffer:zw offset:0 atIndex:3];
            [en setTexture:dw atIndex:1];
            [en dispatchThreadgroups:MTLSizeMake(20, 45, 1) threadsPerThreadgroup:MTLSizeMake(8, 2, 1)];
            [en endEncoding];
        });
    }
    // 1. Barnes-Hut place + gather + raise accuracy and timing across both scenes
    static float pz_host[3][PX * PY * 4];
    static uint32_t raise_host[3][W * H];
    double ms_place[3], ms_gather[3];
    const char *mnames[3] = { "BH=0 (baseline)", "BH=1 (inv_th2=9)", "BH=2 (inv_th2=16)" };
    const char *snames[2] = { "outdoor HDR", "foliage stress" };
    printf("ambient-bh (%s, %dx%d):\n", dev.name.UTF8String, W, H);
    for (int sc_idx = 0; sc_idx < 2; sc_idx++) {
        id<MTLTexture> dtex = depths[sc_idx];
        printf("  [scene: %s]\n", snames[sc_idx]);
        for (int m = 0; m < 3; m++) {
            id<MTLComputePipelineState> p_place  = mkpso(libs[m], @"ambient_place");
            id<MTLComputePipelineState> p_gather = mkpso(libs[m], @"ambient_gather");
            id<MTLComputePipelineState> p_small  = mkpso(libs[m], @"ambient_small");
            id<MTLComputePipelineState> p_open   = mkpso(libs[m], @"ambient_open");
            id<MTLComputePipelineState> p_raise  = mkpso(libs[m], @"ambient_raise");
            id<MTLBuffer> cbuf = cells[m], pbuf = pts[m], zbuf_m = pz[m];
            id<MTLTexture> lout = lightOut[m];
            int is_bh = bhVals[m];

            ms_place[m] = bench_gpu(q, 5, 25, ^(id<MTLCommandBuffer> cb) {
                id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
                [en setComputePipelineState:p_place];
                [en setBuffer:cbuf offset:0 atIndex:0]; [en setBytes:s length:sizeof s atIndex:2];
                [en setTexture:dtex atIndex:1]; [en setTexture:dtex atIndex:2];
                [en dispatchThreadgroups:MTLSizeMake(8, 9, 1) threadsPerThreadgroup:MTLSizeMake(8, 4, 1)];
                [en endEncoding];
            });
            ms_gather[m] = bench_gpu(q, 5, 25, ^(id<MTLCommandBuffer> cb) {
                id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
                [en setComputePipelineState:p_gather];
                [en setBuffer:cbuf offset:0 atIndex:0]; [en setBuffer:pbuf offset:0 atIndex:1];
                [en setBytes:s length:sizeof s atIndex:2]; [en setBuffer:zbuf_m offset:0 atIndex:3];
                [en setTexture:dtex atIndex:1];
                if (is_bh) [en dispatchThreadgroups:MTLSizeMake(20, 12, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                else       [en dispatchThreadgroups:MTLSizeMake(20, 45, 1) threadsPerThreadgroup:MTLSizeMake(8, 2, 1)];
                [en endEncoding];
            });
            readback_buf(dev, q, zbuf_m, pz_host[m], sizeof(pz_host[0]));

            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
            [b copyFromTexture:reflSrc toTexture:lout];
            [b endEncoding];
            id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
            [en setComputePipelineState:p_small];
            [en setBytes:s length:sizeof s atIndex:2]; [en setTexture:dtex atIndex:1]; [en setTexture:small atIndex:4];
            [en dispatchThreadgroups:MTLSizeMake((small.width + 7) / 8, (small.height + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [en memoryBarrierWithScope:MTLBarrierScopeTextures];
            [en setComputePipelineState:p_open];
            [en setBuffer:cbuf offset:0 atIndex:0]; [en setBytes:s length:sizeof s atIndex:2];
            [en setTexture:lout atIndex:0]; [en setTexture:dtex atIndex:1]; [en setTexture:open0 atIndex:3]; [en setTexture:small atIndex:4];
            [en dispatchThreadgroups:MTLSizeMake((W + 15) / 16, (H + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [en memoryBarrierWithScope:MTLBarrierScopeTextures];
            [en setComputePipelineState:p_raise];
            [en setBuffer:cbuf offset:0 atIndex:0]; [en setBuffer:pbuf offset:0 atIndex:1];
            [en setBytes:s length:sizeof s atIndex:2]; [en setBuffer:zbuf_m offset:0 atIndex:3];
            [en setTexture:lout atIndex:0]; [en setTexture:dtex atIndex:1]; [en setTexture:open0 atIndex:3];
            [en dispatchThreadgroups:MTLSizeMake((W + 15) / 16, (H + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [en endEncoding];
            sync_cb(cb);
            readback_tex(dev, q, lout, raise_host[m], 4);

            printf("    %-18s | place %.3f ms | gather %.3f ms (%.2fx)\n",
                   mnames[m], ms_place[m], ms_gather[m], ms_gather[0] / ms_gather[m]);
            if (m > 0) {
                double max_l = 0, mean_l = 0;
                for (int k = 0; k < PX * PY; k++) for (int c = 0; c < 3; c++) {
                    double err = fabs(pz_host[0][k * 4 + c] - pz_host[m][k * 4 + c]) / fmax(fabs(pz_host[0][k * 4 + c]), 0.1);
                    if (err > max_l) max_l = err;
                    mean_l += err;
                }
                mean_l /= (PX * PY * 3);
                double max_step = 0; int gt4 = 0;
                for (int i = 0; i < W * H; i++) {
                    uint32_t a = raise_host[0][i], b = raise_host[m][i];
                    if (a == b) continue;
                    int ea = a >> 27, eb = b >> 27, ex = ea > eb ? ea : eb;
                    double s_ = 0;
                    for (int sh = 0; sh < 27; sh += 9)
                        s_ = fmax(s_, fabs(ldexp((a >> sh) & 511, ea - ex) - ldexp((b >> sh) & 511, eb - ex)));
                    if (s_ > max_step) max_step = s_;
                    if (s_ > 4.0) gt4++;
                }
                printf("      accuracy vs BH=0: gather mean=%.4f%% max=%.3f%% | raise RGB9E5 max_step=%.1f/511 (>4 LSB: %d/%d)\n",
                       mean_l * 100.0, max_l * 100.0, max_step, gt4, W * H);
                assert(max_l < 0.01 && mean_l < 0.002 && max_step <= 5.0 && gt4 == 0);
            }
        }
    }

    // 2. Exactness + speed of AMBIENT_HOLD_EARLY (using identical cells[0]/pts[0]/pz[0] inputs!)
    id<MTLComputePipelineState> p_hold0  = mkpso(libs[0], @"ambient_hold");
    id<MTLComputePipelineState> p_hold1  = mkpso(libs[1], @"ambient_hold");
    id<MTLComputePipelineState> p_holdf0 = mkpso(libs[0], @"ambient_hold_f");
    id<MTLComputePipelineState> p_holdf1 = mkpso(libs[1], @"ambient_hold_f");
    id<MTLBuffer> c0 = cells[0], p0 = pts[0], z0 = pz[0];
    id<MTLTexture> l0 = lightOut[0], l1 = lightOut[1], f0 = hfOut[0], f1 = hfOut[1];

    double ms_cp_r = bench_gpu(q, 3, 15, ^(id<MTLCommandBuffer> cb) { id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder]; [b copyFromTexture:reflSrc toTexture:l0]; [b endEncoding]; });
    double ms_cp_f = bench_gpu(q, 3, 15, ^(id<MTLCommandBuffer> cb) { id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder]; [b copyFromTexture:hfSrc toTexture:f0]; [b endEncoding]; });

    // 2a. Reflections mode (reflect_least >= 0): must be bit-exact diff == 0
    double ms_hr0 = bench_gpu(q, 5, 25, ^(id<MTLCommandBuffer> cb) {
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder]; [b copyFromTexture:reflSrc toTexture:l0]; [b endEncoding];
        id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder]; [en setComputePipelineState:p_hold0];
        [en setBuffer:c0 offset:0 atIndex:0]; [en setBuffer:p0 offset:0 atIndex:1]; [en setBytes:s length:sizeof s atIndex:2]; [en setBuffer:z0 offset:0 atIndex:3];
        [en setTexture:l0 atIndex:0]; [en setTexture:depth atIndex:1];
        [en dispatchThreadgroups:MTLSizeMake((W + 7) / 8, (H + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)]; [en endEncoding];
    }) - ms_cp_r;
    double ms_hr1 = bench_gpu(q, 5, 25, ^(id<MTLCommandBuffer> cb) {
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder]; [b copyFromTexture:reflSrc toTexture:l1]; [b endEncoding];
        id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder]; [en setComputePipelineState:p_hold1];
        [en setBuffer:c0 offset:0 atIndex:0]; [en setBuffer:p0 offset:0 atIndex:1]; [en setBytes:s length:sizeof s atIndex:2]; [en setBuffer:z0 offset:0 atIndex:3];
        [en setTexture:l1 atIndex:0]; [en setTexture:depth atIndex:1];
        [en dispatchThreadgroups:MTLSizeMake((W + 7) / 8, (H + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)]; [en endEncoding];
    }) - ms_cp_r;
    static uint32_t ho0[W * H], ho1[W * H];
    readback_tex(dev, q, l0, ho0, 4); readback_tex(dev, q, l1, ho1, 4);
    int diff_hr = 0; for (int i = 0; i < W * H; i++) diff_hr += (ho0[i] != ho1[i]);
    printf("  ambient_hold (refl):  base %.3f ms -> early %.3f ms (%.2fx) diff=%d\n", ms_hr0, ms_hr1, ms_hr0 / ms_hr1, diff_hr);
    assert(diff_hr == 0);

    // 2b. Cloth mode (reflect_least < 0): must be bit-exact diff == 0
    double ms_hc0 = bench_gpu(q, 5, 25, ^(id<MTLCommandBuffer> cb) {
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder]; [b copyFromTexture:clothSrc toTexture:l0]; [b endEncoding];
        id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder]; [en setComputePipelineState:p_hold0];
        [en setBuffer:c0 offset:0 atIndex:0]; [en setBuffer:p0 offset:0 atIndex:1]; [en setBytes:sc length:sizeof sc atIndex:2]; [en setBuffer:z0 offset:0 atIndex:3];
        [en setTexture:l0 atIndex:0]; [en setTexture:depth atIndex:1];
        [en dispatchThreadgroups:MTLSizeMake((W + 7) / 8, (H + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)]; [en endEncoding];
    }) - ms_cp_r;
    double ms_hc1 = bench_gpu(q, 5, 25, ^(id<MTLCommandBuffer> cb) {
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder]; [b copyFromTexture:clothSrc toTexture:l1]; [b endEncoding];
        id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder]; [en setComputePipelineState:p_hold1];
        [en setBuffer:c0 offset:0 atIndex:0]; [en setBuffer:p0 offset:0 atIndex:1]; [en setBytes:sc length:sizeof sc atIndex:2]; [en setBuffer:z0 offset:0 atIndex:3];
        [en setTexture:l1 atIndex:0]; [en setTexture:depth atIndex:1];
        [en dispatchThreadgroups:MTLSizeMake((W + 7) / 8, (H + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)]; [en endEncoding];
    }) - ms_cp_r;
    readback_tex(dev, q, l0, ho0, 4); readback_tex(dev, q, l1, ho1, 4);
    int diff_hc = 0; for (int i = 0; i < W * H; i++) diff_hc += (ho0[i] != ho1[i]);
    printf("  ambient_hold (cloth): base %.3f ms -> early %.3f ms (%.2fx) diff=%d\n", ms_hc0, ms_hc1, ms_hc0 / ms_hc1, diff_hc);
    assert(diff_hc == 0);

    // 2c. Half-res float hold_f (including NaN and negative pixels): must be bit-exact diff == 0
    double ms_hf0 = bench_gpu(q, 5, 25, ^(id<MTLCommandBuffer> cb) {
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder]; [b copyFromTexture:hfSrc toTexture:f0]; [b endEncoding];
        id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder]; [en setComputePipelineState:p_holdf0];
        [en setBuffer:c0 offset:0 atIndex:0]; [en setBuffer:p0 offset:0 atIndex:1]; [en setBytes:sf length:sizeof sf atIndex:2]; [en setBuffer:z0 offset:0 atIndex:3];
        [en setTexture:f0 atIndex:0]; [en setTexture:depth atIndex:1];
        [en dispatchThreadgroups:MTLSizeMake((W / 2 + 7) / 8, (H / 2 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)]; [en endEncoding];
    }) - ms_cp_f;
    double ms_hf1 = bench_gpu(q, 5, 25, ^(id<MTLCommandBuffer> cb) {
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder]; [b copyFromTexture:hfSrc toTexture:f1]; [b endEncoding];
        id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder]; [en setComputePipelineState:p_holdf1];
        [en setBuffer:c0 offset:0 atIndex:0]; [en setBuffer:p0 offset:0 atIndex:1]; [en setBytes:sf length:sizeof sf atIndex:2]; [en setBuffer:z0 offset:0 atIndex:3];
        [en setTexture:f1 atIndex:0]; [en setTexture:depth atIndex:1];
        [en dispatchThreadgroups:MTLSizeMake((W / 2 + 7) / 8, (H / 2 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)]; [en endEncoding];
    }) - ms_cp_f;
    static uint16_t hfo0[(W / 2) * (H / 2) * 4], hfo1[(W / 2) * (H / 2) * 4];
    readback_tex(dev, q, f0, hfo0, 8); readback_tex(dev, q, f1, hfo1, 8);
    int diff_hf = 0; for (int i = 0; i < (W / 2) * (H / 2) * 4; i++) diff_hf += (hfo0[i] != hfo1[i]);
    printf("  ambient_hold_f:       base %.3f ms -> early %.3f ms (%.2fx) diff=%d\n", ms_hf0, ms_hf1, ms_hf0 / ms_hf1, diff_hf);
    assert(diff_hf == 0);

    puts("ambient-bh: PASS");
    free(cd);
    return 0;
} }
OBJC
/usr/bin/clang -mmacosx-version-min=15.0 -O2 -fobjc-arc -iquote "$ROOT/tools/metal/bridge" "$TMP/test.m" -framework Foundation -framework Metal -o "$TMP/test"
"$TMP/test"
