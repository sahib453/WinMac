#!/bin/sh
# Verifies that AMBIENT_DEPTH_CACHE packed float4(light.xyz, sample_z) produces
# matching output for ambient_gather, ambient_raise, ambient_hold (reflections
# and cloth), and ambient_hold_f (half-res) on a realistic outdoor scene with
# smooth surfaces, ~7% silhouette edges, sky, and populated coarse cells.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ambient-hold-cache.XXXXXX")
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

static void finish_sync(id<MTLCommandBuffer> cb) {
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        NSLog(@"Command failed: %@", cb.error);
        exit(1);
    }
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { fprintf(stderr, "No Metal device\n"); return 1; }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        NSError *e = nil;

        MTLCompileOptions *co = [MTLCompileOptions new];
        co.mathMode = MTLMathModeSafe;
        co.preprocessorMacros = @{
            @"AMBIENT_RECIP": @1, @"AMBIENT_SHADE": @1, @"AMBIENT_UNROLL": @1,
            @"AMBIENT_UNROLL_AO": @0, @"AMBIENT_DEPTH_CACHE": @0
        };
        id<MTLLibrary> lib0 = [dev newLibraryWithSource:@(AMBIENT_SOURCE) options:co error:&e];
        if (!lib0) { NSLog(@"uncached lib: %@", e); return 1; }

        co.preprocessorMacros = @{
            @"AMBIENT_RECIP": @1, @"AMBIENT_SHADE": @1, @"AMBIENT_UNROLL": @1,
            @"AMBIENT_UNROLL_AO": @0, @"AMBIENT_DEPTH_CACHE": @1, @"AMBIENT_OCCLUSION_UNROLL": @0
        };
        id<MTLLibrary> lib1 = [dev newLibraryWithSource:@(AMBIENT_SOURCE) options:co error:&e];
        if (!lib1) { NSLog(@"cached lib: %@", e); return 1; }

        id<MTLComputePipelineState> gather0 = [dev newComputePipelineStateWithFunction:[lib0 newFunctionWithName:@"ambient_gather"] error:&e];
        id<MTLComputePipelineState> gather1 = [dev newComputePipelineStateWithFunction:[lib1 newFunctionWithName:@"ambient_gather"] error:&e];
        id<MTLComputePipelineState> raise0  = [dev newComputePipelineStateWithFunction:[lib0 newFunctionWithName:@"ambient_raise"] error:&e];
        id<MTLComputePipelineState> raise1  = [dev newComputePipelineStateWithFunction:[lib1 newFunctionWithName:@"ambient_raise"] error:&e];
        id<MTLComputePipelineState> hold0   = [dev newComputePipelineStateWithFunction:[lib0 newFunctionWithName:@"ambient_hold"] error:&e];
        id<MTLComputePipelineState> hold1   = [dev newComputePipelineStateWithFunction:[lib1 newFunctionWithName:@"ambient_hold"] error:&e];
        id<MTLComputePipelineState> holdf0  = [dev newComputePipelineStateWithFunction:[lib0 newFunctionWithName:@"ambient_hold_f"] error:&e];
        id<MTLComputePipelineState> holdf1  = [dev newComputePipelineStateWithFunction:[lib1 newFunctionWithName:@"ambient_hold_f"] error:&e];
        assert(gather0 && gather1 && raise0 && raise1 && hold0 && hold1 && holdf0 && holdf1);

        id<MTLBuffer> cells = [dev newBufferWithLength:(2 * CELLS + 2 + 2 * CCELLS) * 16 options:MTLResourceStorageModeShared];
        id<MTLBuffer> pts0  = [dev newBufferWithLength:PX * PY * 48 options:MTLResourceStorageModeShared];
        id<MTLBuffer> pts1  = [dev newBufferWithLength:PX * PY * 48 options:MTLResourceStorageModeShared];
        id<MTLBuffer> pz    = [dev newBufferWithLength:PX * PY * 16 options:MTLResourceStorageModeShared];

        id<MTLTexture> (^mktex)(int, int, MTLPixelFormat) = ^(int w, int h, MTLPixelFormat fmt) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
            td.storageMode = MTLStorageModeShared;
            td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            return [dev newTextureWithDescriptor:td];
        };
        id<MTLTexture> depth = mktex(W, H, MTLPixelFormatR32Float);
        id<MTLTexture> l0 = mktex(W, H, MTLPixelFormatR32Uint);
        id<MTLTexture> l1 = mktex(W, H, MTLPixelFormatR32Uint);
        id<MTLTexture> lf0 = mktex(W / 2, H / 2, MTLPixelFormatRGBA16Float);
        id<MTLTexture> lf1 = mktex(W / 2, H / 2, MTLPixelFormatRGBA16Float);

        // Realistic outdoor scene: sky top 25%, buildings mid, smooth road + foreground objects bottom.
        static float zbuf[W * H];
        static uint32_t uinit[W * H], cinit[W * H];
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
            zbuf[y * W + x] = zv > 900.0f ? 0.0f : 0.1f / zv;
            uint32_t eb = ((x + y) % 9 == 0) ? 20u : 15u;
            uinit[y * W + x] = (eb << 27) | (200u << 18) | (150u << 9) | 120u;
            cinit[y * W + x] = ((x > 300 && x < 410 && y > 440 && y < 540) ? ((21u << 27) | (300u << 18) | (20u << 9) | 10u) : 0u);
        }
        [depth replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:zbuf bytesPerRow:W * 4];

        float *cd = (float *)cells.contents;
        memset(cd, 0, cells.length);
        for (int i = 0; i < CELLS; i++) {
            cd[i * 4 + 0] = 0.6f + 0.4f * ((i * 7919) % 101) / 100.0f;
            cd[i * 4 + 1] = 0.5f + 0.4f * ((i * 3571) % 101) / 100.0f;
            cd[i * 4 + 2] = 0.4f + 0.5f * ((i * 1993) % 101) / 100.0f;
            cd[i * 4 + 3] = 1.0f;
            float *p = cd + (CELLS + 1 + i) * 4;
            p[2] = 2.0f + (i % 41) * 1.2f; p[3] = p[2] * p[2];
            p[0] = p[2] * ((i % 64) - 32.0f) / 32.0f; p[1] = p[2] * (18.0f - (i / 64)) / 32.0f;
        }
        cd[CELLS * 4 + 0] = 0.7f; cd[CELLS * 4 + 1] = 0.65f; cd[CELLS * 4 + 2] = 0.6f; cd[CELLS * 4 + 3] = 1.0f;
        cd[(2 * CELLS + 1) * 4 + 0] = 0.14f; cd[(2 * CELLS + 1) * 4 + 1] = 0.14f; cd[(2 * CELLS + 1) * 4 + 2] = 0.16f; cd[(2 * CELLS + 1) * 4 + 3] = 1.0f;
        for (int i = 0; i < CCELLS; i++) {
            float *cl = cd + (2 * CELLS + 2 + i) * 4, *cp = cd + (2 * CELLS + 2 + CCELLS + i) * 4;
            cl[0] = 0.65f; cl[1] = 0.60f; cl[2] = 0.55f; cl[3] = 1.0f;
            cp[2] = 5.0f + (i % 16) * 2.5f; cp[3] = 12.0f * cp[2] * cp[2];
            cp[0] = cp[2] * ((i % 16) - 8.0f) / 8.0f; cp[1] = cp[2] * (4.5f - (i / 16)) / 8.0f;
        }

        float s[29] = {1.0f, 1.0f, 0.6f, 0.1f, 0.45f, 0.2f, 1.0f, 0, 0, 0, 0, 0, 0, 0, 0, 0.5f, 0.2f, 1.2f, 0.2f, 2.5f, 0, 0, 0, 0, 0, 0, 0, 0, 0.15f};
        uint32_t *su = (uint32_t *)s; su[7] = W; su[8] = H;

        // 1. Gather uncached vs cached
        {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
            [en setComputePipelineState:gather0];
            [en setBuffer:cells offset:0 atIndex:0]; [en setBuffer:pts0 offset:0 atIndex:1]; [en setBytes:s length:sizeof s atIndex:2]; [en setTexture:depth atIndex:1];
            [en dispatchThreadgroups:MTLSizeMake(20, 45, 1) threadsPerThreadgroup:MTLSizeMake(8, 2, 1)];
            [en setComputePipelineState:gather1];
            [en setBuffer:cells offset:0 atIndex:0]; [en setBuffer:pts1 offset:0 atIndex:1]; [en setBytes:s length:sizeof s atIndex:2]; [en setBuffer:pz offset:0 atIndex:3]; [en setTexture:depth atIndex:1];
            [en dispatchThreadgroups:MTLSizeMake(20, 45, 1) threadsPerThreadgroup:MTLSizeMake(8, 2, 1)];
            [en endEncoding];
            finish_sync(cb);
            assert(memcmp(pts0.contents, pts1.contents, PX * PY * 48) == 0);
        }

        // 2. Raise uncached vs cached
        {
            [l0 replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:uinit bytesPerRow:W * 4];
            [l1 replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:uinit bytesPerRow:W * 4];
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
            [en setComputePipelineState:raise0];
            [en setBuffer:cells offset:0 atIndex:0]; [en setBuffer:pts0 offset:0 atIndex:1]; [en setBytes:s length:sizeof s atIndex:2]; [en setTexture:l0 atIndex:0]; [en setTexture:depth atIndex:1];
            [en dispatchThreadgroups:MTLSizeMake((W + 7) / 8, (H + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [en setComputePipelineState:raise1];
            [en setBuffer:cells offset:0 atIndex:0]; [en setBuffer:pts1 offset:0 atIndex:1]; [en setBytes:s length:sizeof s atIndex:2]; [en setBuffer:pz offset:0 atIndex:3]; [en setTexture:l1 atIndex:0]; [en setTexture:depth atIndex:1];
            [en dispatchThreadgroups:MTLSizeMake((W + 7) / 8, (H + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [en endEncoding];
            finish_sync(cb);
            static uint32_t o0[W * H], o1[W * H];
            [l0 getBytes:o0 bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
            [l1 getBytes:o1 bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
            int diff = 0; for (int i = 0; i < W * H; i++) diff += (o0[i] != o1[i]);
            assert(diff == 0);
        }

        // 3. Hold (reflections) uncached vs cached
        {
            [l0 replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:uinit bytesPerRow:W * 4];
            [l1 replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:uinit bytesPerRow:W * 4];
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
            [en setComputePipelineState:hold0];
            [en setBuffer:cells offset:0 atIndex:0]; [en setBuffer:pts0 offset:0 atIndex:1]; [en setBytes:s length:sizeof s atIndex:2]; [en setTexture:l0 atIndex:0]; [en setTexture:depth atIndex:1];
            [en dispatchThreadgroups:MTLSizeMake((W + 7) / 8, (H + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [en setComputePipelineState:hold1];
            [en setBuffer:cells offset:0 atIndex:0]; [en setBuffer:pts1 offset:0 atIndex:1]; [en setBytes:s length:sizeof s atIndex:2]; [en setBuffer:pz offset:0 atIndex:3]; [en setTexture:l1 atIndex:0]; [en setTexture:depth atIndex:1];
            [en dispatchThreadgroups:MTLSizeMake((W + 7) / 8, (H + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [en endEncoding];
            finish_sync(cb);
        }
        static uint32_t o0[W * H], o1[W * H];
        [l0 getBytes:o0 bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        [l1 getBytes:o1 bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        int hdiff = 0; double hstep = 0;
        for (int i = 0; i < W * H; i++) {
            if (o0[i] == o1[i]) continue;
            hdiff++;
            uint32_t a = o0[i], b = o1[i];
            int ea = a >> 27, eb = b >> 27, ex = ea > eb ? ea : eb;
            for (int sh = 0; sh < 27; sh += 9)
                hstep = fmax(hstep, fabs(ldexp((a >> sh) & 511, ea - ex) - ldexp((b >> sh) & 511, eb - ex)));
        }
        assert(hdiff <= W * H / 10000 && hstep <= 1.0);

        // 4. Hold (cloth mode: reflect_least < 0)
        int cdiff = 0; double cstep = 0;
        {
            float sc[29]; memcpy(sc, s, sizeof s); sc[15] = 0.15f; sc[28] = -1.0f;
            [l0 replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:cinit bytesPerRow:W * 4];
            [l1 replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:cinit bytesPerRow:W * 4];
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
            [en setComputePipelineState:hold0];
            [en setBuffer:cells offset:0 atIndex:0]; [en setBuffer:pts0 offset:0 atIndex:1]; [en setBytes:sc length:sizeof sc atIndex:2]; [en setTexture:l0 atIndex:0]; [en setTexture:depth atIndex:1];
            [en dispatchThreadgroups:MTLSizeMake((W + 7) / 8, (H + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [en setComputePipelineState:hold1];
            [en setBuffer:cells offset:0 atIndex:0]; [en setBuffer:pts1 offset:0 atIndex:1]; [en setBytes:sc length:sizeof sc atIndex:2]; [en setBuffer:pz offset:0 atIndex:3]; [en setTexture:l1 atIndex:0]; [en setTexture:depth atIndex:1];
            [en dispatchThreadgroups:MTLSizeMake((W + 7) / 8, (H + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [en endEncoding];
            finish_sync(cb);
            [l0 getBytes:o0 bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
            [l1 getBytes:o1 bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
            for (int i = 0; i < W * H; i++) {
                if (o0[i] == o1[i]) continue;
                cdiff++;
                uint32_t a = o0[i], b = o1[i];
                int ea = a >> 27, eb = b >> 27, ex = ea > eb ? ea : eb;
                for (int sh = 0; sh < 27; sh += 9)
                    cstep = fmax(cstep, fabs(ldexp((a >> sh) & 511, ea - ex) - ldexp((b >> sh) & 511, eb - ex)));
            }
            assert(cdiff <= W * H / 10000 && cstep <= 1.0);
        }

        // 5. Hold_f (half-res alpha/glass reflections)
        int fdiff = 0;
        {
            static uint16_t finit[(W / 2) * (H / 2) * 4];
            for (int i = 0; i < (W / 2) * (H / 2); i++) {
                uint16_t v = (i % 5 == 0) ? 0x4500 : 0x3800;
                finit[i * 4 + 0] = v; finit[i * 4 + 1] = v; finit[i * 4 + 2] = v; finit[i * 4 + 3] = 0x3c00;
            }
            [lf0 replaceRegion:MTLRegionMake2D(0, 0, W / 2, H / 2) mipmapLevel:0 withBytes:finit bytesPerRow:(W / 2) * 8];
            [lf1 replaceRegion:MTLRegionMake2D(0, 0, W / 2, H / 2) mipmapLevel:0 withBytes:finit bytesPerRow:(W / 2) * 8];
            float sf[29]; memcpy(sf, s, sizeof s);
            uint32_t *sfu = (uint32_t *)sf; sfu[7] = W / 2; sfu[8] = H / 2; sfu[26] = W; sfu[27] = H;
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
            [en setComputePipelineState:holdf0];
            [en setBuffer:cells offset:0 atIndex:0]; [en setBuffer:pts0 offset:0 atIndex:1]; [en setBytes:sf length:sizeof sf atIndex:2]; [en setTexture:lf0 atIndex:0]; [en setTexture:depth atIndex:1];
            [en dispatchThreadgroups:MTLSizeMake((W / 2 + 7) / 8, (H / 2 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [en setComputePipelineState:holdf1];
            [en setBuffer:cells offset:0 atIndex:0]; [en setBuffer:pts1 offset:0 atIndex:1]; [en setBytes:sf length:sizeof sf atIndex:2]; [en setBuffer:pz offset:0 atIndex:3]; [en setTexture:lf1 atIndex:0]; [en setTexture:depth atIndex:1];
            [en dispatchThreadgroups:MTLSizeMake((W / 2 + 7) / 8, (H / 2 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [en endEncoding];
            finish_sync(cb);
            static uint16_t fo0[(W / 2) * (H / 2) * 4], fo1[(W / 2) * (H / 2) * 4];
            [lf0 getBytes:fo0 bytesPerRow:(W / 2) * 8 fromRegion:MTLRegionMake2D(0, 0, W / 2, H / 2) mipmapLevel:0];
            [lf1 getBytes:fo1 bytesPerRow:(W / 2) * 8 fromRegion:MTLRegionMake2D(0, 0, W / 2, H / 2) mipmapLevel:0];
            for (int i = 0; i < (W / 2) * (H / 2) * 4; i++) fdiff += (fo0[i] != fo1[i]);
            assert(fdiff <= (W / 2) * (H / 2) * 4 / 10000);
        }

        printf("ambient-hold-cache (%s, %dx%d): gather/raise diff 0, hold diff %d/%d (max step %g), cloth diff %d/%d (max step %g), hold_f diff %d/%d\n",
               dev.name.UTF8String, W, H, hdiff, W * H, hstep, cdiff, W * H, cstep, fdiff, (W / 2) * (H / 2) * 4);
        puts("ambient-hold-cache: PASS");
        return 0;
    }
}
OBJC
/usr/bin/clang -mmacosx-version-min=15.0 -O2 -fobjc-arc -iquote "$ROOT/tools/metal/bridge" "$TMP/test.m" -framework Foundation -framework Metal -o "$TMP/test"
"$TMP/test"
