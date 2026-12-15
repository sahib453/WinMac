#!/bin/sh
# Compile the production shader directly from the Metal bridge, without Wine.
set -eu
cd "$(dirname "$0")/../../.."
bridge=tools/macos/metal-bridge.sh
bin=$(mktemp -t winmac-rgb9e5)
trap 'unlink "$bin"' EXIT
{
    cat <<'HEAD'
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <math.h>
static id<MTLDevice> device;
HEAD
    sed -n '
        /^#define MFX_PACK_RGB9E5 /,/^$/p
        /^static MTLCompileOptions \*mfx_pack_options(/,/^}/p
        /^static id<MTLComputePipelineState> spatial_upscale_pipeline(/,/^}/p
        /^static id<MTLComputePipelineState> mfx_finish_pipeline(/,/^}/p
    ' "$bridge"
    # Separate the static pipeline caches so both variants run on the same input.
    sed -n '/^static id<MTLComputePipelineState> mfx_finish_pipeline(/,/^}/p' "$bridge" |
        sed 's/mfx_finish_pipeline/old_pipeline/;s/mfx_pack_options()/nil/'
    cat <<'TEST'
static id<MTLCommandQueue> queue;
static id<MTLTexture> tex(MTLPixelFormat fmt, int w, int h) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                 width:w
                                                                                height:h
                                                                             mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> t = [device newTextureWithDescriptor:d];
    assert(t);
    return t;
}
static double finish(id<MTLCommandBuffer> cb) {
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        NSLog(@"%@", cb.error);
        exit(2);
    }
    return (cb.GPUEndTime - cb.GPUStartTime) * 1e6;
}
static unsigned reference(const __fp16 *p) {
    double c[3], peak = 0;
    for (int i = 0; i < 3; i++) {
        double v = p[i];
        c[i] = isfinite(v) ? fmin(65408., fmax(0., v)) : 0.;
        peak = fmax(peak, c[i]);
    }
    int e = peak > 0 ? fmax(0., floor(log2(peak)) + 16) : 0;
    if (round(ldexp(peak, 24 - e)) == 512)
        ++e;
    unsigned result = (unsigned)e << 27;
    for (int j = 0; j < 3; j++)
        result |= (unsigned)round(ldexp(c[j], 24 - e)) << (9 * j);
    return result;
}
static int cmp(const void *a, const void *b) {
    double d = *(const double *)a - *(const double *)b;
    return (d > 0) - (d < 0);
}
static void check_pack(void) {
    enum { w = 1920, h = 1080, n = w * h, samples = 32 };
    static __fp16 pixels[n][4];
    static unsigned result[n], expected[n];
    // Cover all half encodings as gray, then mixed channels and finite HDR colors.
    unsigned seed = 123;
    for (int i = 0; i < n; i++) {
        for (int k = 0; k < 3; k++) {
            seed = 1664525u * seed + 1013904223u;
            uint16_t bits = i < 65536 ? i : (seed >> 16);
            if (i < 2 * 65536)
                memcpy(&pixels[i][k], &bits, 2);
            else
                pixels[i][k] = (float)(seed >> 8) / 4096000.f;
        }
        expected[i] = reference(pixels[i]);
    }
    id<MTLTexture> src = tex(MTLPixelFormatRGBA16Float, w, h), dst = tex(MTLPixelFormatR32Uint, w, h);
    [src replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:pixels bytesPerRow:w * 8];
    id<MTLComputePipelineState> pso[2] = {old_pipeline(1), mfx_finish_pipeline(1)};
    assert(pso[0] && pso[1] && spatial_upscale_pipeline(1));
    double times[2][samples];
    // Alternate dispatch order after two warm-up pairs.
    for (int j = -2; j < samples; j++)
        for (int k = 0; k < 2; k++)
            @autoreleasepool {
                int m = (j + 2 + k) % 2;
                if (j == -2) {
                    memset(result, m ? 0x55 : 0xaa, sizeof(result));
                    [dst replaceRegion:MTLRegionMake2D(0, 0, w, h)
                           mipmapLevel:0
                             withBytes:result
                           bytesPerRow:w * 4];
                }
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
                [e setComputePipelineState:pso[m]];
                [e setTexture:src atIndex:0];
                [e setTexture:dst atIndex:1];
                uint32_t args[4] = {w, h, 0, 0};
                [e setBytes:args length:16 atIndex:0];
                [e dispatchThreadgroups:MTLSizeMake(w / 8, h / 8, 1)
                    threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                [e endEncoding];
                double us = finish(cb);
                if (j >= 0)
                    times[m][j] = us;
                if (j == -2) {
                    [dst getBytes:result
                        bytesPerRow:w * 4
                         fromRegion:MTLRegionMake2D(0, 0, w, h)
                        mipmapLevel:0];
                    int bad = 0, finite = 0;
                    for (int i = 0; i < n; i++)
                        if (result[i] != expected[i]) {
                            if (bad++ < 2)
                                printf("mismatch %d 0x%x expected 0x%x\n", i, result[i], expected[i]);
                            if (isfinite((float)pixels[i][0]) && isfinite((float)pixels[i][1]) &&
                                isfinite((float)pixels[i][2]))
                                finite++;
                        }
                    printf("mode %d: errors %d (finite %d) of %d\n", m, bad, finite, n);
                    if (bad)
                        exit(3);
                }
            }
    for (int m = 0; m < 2; m++) {
        qsort(times[m], samples, sizeof(double), cmp);
        printf("mode %d: pack median %.2f p95 %.2f us\n", m, (times[m][15] + times[m][16]) / 2,
               times[m][30]);
    }
}

int main(void) {
    @autoreleasepool {
        device = MTLCreateSystemDefaultDevice();
        queue = [device newCommandQueue];
        assert(queue);
        puts(device.name.UTF8String);
        setenv("WINMAC_METAL_FAST_RGB9E5", "1", 1);
        check_pack();
    }
    return 0;
}
TEST
} | /usr/bin/clang -O2 -fobjc-arc -Wall -fblocks -x objective-c - -framework Metal -framework Foundation -o "$bin"
"$bin"
