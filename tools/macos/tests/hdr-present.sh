#!/bin/sh
# Check the HDR10 PQ LUT present path (tools/metal/bridge/hdr.h) and transparent HUD pixel discard
# (tools/metal/bridge/layer-hud.h) on the bridge's own shader source, without starting Wine.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/hdr-present.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

{
    cat <<'HEAD'
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <assert.h>
#include <dlfcn.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
typedef unsigned long long u64;
typedef int NTSTATUS;
static id<MTLDevice> device;
static struct { void (*on_main_thread)(dispatch_block_t); } *macdrv;
#pragma clang diagnostic ignored "-Wunused-function"
#include "hdr.h"
HEAD
    awk '/^static NSString \*const PRESENT_SOURCE = @/{on=1} on{print; if (/";$/) exit}' "$ROOT/tools/metal/bridge/layer-hud.h"
    cat <<'BODY'
static double pq_scale_ref(double c)
{
    static const double m1 = 0.1593017578125, m2 = 78.84375;
    static const double c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875;
    static const double scale = HDR_LAYER_WHITE / HDR_REFERENCE_WHITE;
    if (c <= 0.0) return 0.0;
    if (c > 1.0) c = 1.0;
    double p = pow(c, 1.0 / m2);
    double num = p - c1;
    if (num <= 0.0) return 0.0;
    double y = pow(num / (c2 - c3 * p), 1.0 / m1);
    double q = pow(y * scale, m1);
    return pow((c1 + c2 * q) / (1.0 + c3 * q), m2);
}

static uint32_t pack_bgr10a2(int r, int g, int b)
{
    return (3u << 30) | ((uint32_t)(r & 0x3FF) << 20) | ((uint32_t)(g & 0x3FF) << 10) | (uint32_t)(b & 0x3FF);
}

static void unpack_bgr10a2(uint32_t px, int *r, int *g, int *b)
{
    *b = (int)(px & 0x3FFu);
    *g = (int)((px >> 10) & 0x3FFu);
    *r = (int)((px >> 20) & 0x3FFu);
}

static id<MTLRenderPipelineState> make_pipe(id<MTLLibrary> lib, NSString *frag, MTLPixelFormat fmt, BOOL blend)
{
    NSError *e = nil;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"present_vertex"];
    d.fragmentFunction = [lib newFunctionWithName:frag];
    d.colorAttachments[0].pixelFormat = fmt;
    if (blend) {
        d.colorAttachments[0].blendingEnabled = YES;
        d.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        d.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        d.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorZero;
        d.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
    }
    id<MTLRenderPipelineState> p = [device newRenderPipelineStateWithDescriptor:d error:&e];
    if (!p) { fprintf(stderr, "pipeline %s failed: %s\n", frag.UTF8String, e.localizedDescription.UTF8String); exit(1); }
    return p;
}

int main(void)
{
    @autoreleasepool {
        device = MTLCreateSystemDefaultDevice();
        if (!device) { puts("no GPU here: HDR present test skipped"); return 0; }
        id<MTLCommandQueue> q = [device newCommandQueue];
        NSError *e = nil;

        id<MTLLibrary> pq_lib = hdr_library(PRESENT_SOURCE, 0, &e);
        assert(pq_lib);
        id<MTLLibrary> sdr_hdr_lib = hdr_library(PRESENT_SOURCE, 1, &e);
        assert(sdr_hdr_lib);
        id<MTLLibrary> sdr_lib = [device newLibraryWithSource:PRESENT_SOURCE options:nil error:&e];
        assert(sdr_lib);

        // Fallback compilation without HDR_PQ_LUT (e.g. raw OUT_COLOUR_SOURCE extraction).
        MTLCompileOptions *raw_opts = [MTLCompileOptions new];
        raw_opts.preprocessorMacros = @{ @"HDR_OUT" : @0, @"PAPER_WHITE" : @"203.0f", @"LAYER_SCALE" : @"0.492611f" };
        id<MTLLibrary> fallback_lib = [device newLibraryWithSource:[OUT_COLOUR_SOURCE stringByAppendingString:PRESENT_SOURCE]
                                                           options:raw_opts error:&e];
        assert(fallback_lib);

        // 1. All 1024 10-bit PQ codes through present_fragment: 0-LSB exact against double-precision ST 2084,
        //    and strictly monotonic near black (codes 1..8 are not flattened to code 6).
        id<MTLRenderPipelineState> pq_nearest = make_pipe(pq_lib, @"present_fragment", MTLPixelFormatBGR10A2Unorm, NO);
        id<MTLRenderPipelineState> pq_linear = make_pipe(pq_lib, @"present_linear_fragment", MTLPixelFormatRGBA32Float, NO);

        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGR10A2Unorm
                                                                                      width:1024 height:1 mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModeShared;
        id<MTLTexture> src1024 = [device newTextureWithDescriptor:td];
        id<MTLTexture> dst1024 = [device newTextureWithDescriptor:td];
        uint32_t row[1024], out[1024];
        for (int i = 0; i < 1024; i++) row[i] = pack_bgr10a2(i, (i * 7) & 1023, 1023 - i);
        [src1024 replaceRegion:MTLRegionMake2D(0, 0, 1024, 1) mipmapLevel:0 withBytes:row bytesPerRow:sizeof(row)];

        id<MTLCommandBuffer> cb = [q commandBuffer];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new];
        rp.colorAttachments[0].texture = dst1024;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        [enc setRenderPipelineState:pq_nearest];
        [enc setFragmentTexture:src1024 atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        assert(cb.status == MTLCommandBufferStatusCompleted);

        [dst1024 getBytes:out bytesPerRow:sizeof(out) fromRegion:MTLRegionMake2D(0, 0, 1024, 1) mipmapLevel:0];
        int prev_r = -1;
        for (int i = 0; i < 1024; i++) {
            int r, g, b;
            unpack_bgr10a2(out[i], &r, &g, &b);
            int er = (int)lrint(pq_scale_ref(i / 1023.0) * 1023.0);
            int eg = (int)lrint(pq_scale_ref(((i * 7) & 1023) / 1023.0) * 1023.0);
            int eb = (int)lrint(pq_scale_ref((1023 - i) / 1023.0) * 1023.0);
            assert(r == er && g == eg && b == eb);
            assert(r >= prev_r);
            prev_r = r;
        }
        // Near-black codes 1..8 must not be crushed flat to code 6.
        int r1, g1, b1, r8, g8, b8;
        unpack_bgr10a2(out[1], &r1, &g1, &b1);
        unpack_bgr10a2(out[8], &r8, &g8, &b8);
        assert(r1 == 1 && r8 == 5);

        // 2. Fractional values through present_linear_fragment: <0.02 of a 10-bit LSB error across [0, 1].
        MTLTextureDescriptor *fd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float
                                                                                      width:4096 height:1 mipmapped:NO];
        fd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        fd.storageMode = MTLStorageModeShared;
        id<MTLTexture> fsrc = [device newTextureWithDescriptor:fd];
        id<MTLTexture> fdst = [device newTextureWithDescriptor:fd];
        float (*fin)[4] = calloc(4096, sizeof(*fin));
        float (*fout)[4] = calloc(4096, sizeof(*fout));
        for (int i = 0; i < 4096; i++) {
            float x = (float)i / 4095.0f;
            fin[i][0] = x; fin[i][1] = x; fin[i][2] = x; fin[i][3] = 1.0f;
        }
        [fsrc replaceRegion:MTLRegionMake2D(0, 0, 4096, 1) mipmapLevel:0 withBytes:fin bytesPerRow:4096 * 16];
        cb = [q commandBuffer];
        rp = [MTLRenderPassDescriptor new];
        rp.colorAttachments[0].texture = fdst;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        enc = [cb renderCommandEncoderWithDescriptor:rp];
        [enc setRenderPipelineState:pq_linear];
        [enc setFragmentTexture:fsrc atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        assert(cb.status == MTLCommandBufferStatusCompleted);
        [fdst getBytes:fout bytesPerRow:4096 * 16 fromRegion:MTLRegionMake2D(0, 0, 4096, 1) mipmapLevel:0];
        double max_err = 0.0;
        for (int i = 0; i < 4096; i++) {
            double err = fabs((double)fout[i][0] - pq_scale_ref((double)i / 4095.0));
            if (err > max_err) max_err = err;
        }
        assert(max_err < 2e-5);
        free(fin); free(fout);

        // 3. overlay_fragment discard_fragment(): transparent pixels (including non-zero RGB with alpha=0)
        //    leave both HDR and SDR targets bit-exact, while opaque/semi-transparent pixels blend normally.
        id<MTLRenderPipelineState> hdr_overlay = make_pipe(sdr_hdr_lib, @"overlay_fragment", MTLPixelFormatBGR10A2Unorm, YES);
        id<MTLRenderPipelineState> sdr_present = make_pipe(sdr_lib, @"present_fragment", MTLPixelFormatBGRA8Unorm, NO);
        id<MTLRenderPipelineState> sdr_overlay = make_pipe(sdr_lib, @"overlay_fragment", MTLPixelFormatBGRA8Unorm, YES);

        MTLTextureDescriptor *hd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                      width:16 height:16 mipmapped:NO];
        hd.usage = MTLTextureUsageShaderRead;
        hd.storageMode = MTLStorageModeShared;
        id<MTLTexture> hud = [device newTextureWithDescriptor:hd];
        uint8_t hud_px[16 * 16][4];
        for (int i = 0; i < 256; i++) {
            int x = i % 16;
            if (x < 8) {
                // Transparent pixels: mix zero and bright non-zero RGB to verify alpha=0 always discards.
                hud_px[i][0] = (x & 1) ? 255 : 0; hud_px[i][1] = (x & 1) ? 180 : 0; hud_px[i][2] = (x & 1) ? 90 : 0; hud_px[i][3] = 0;
            } else if (x < 12) {
                hud_px[i][0] = 200; hud_px[i][1] = 100; hud_px[i][2] = 50; hud_px[i][3] = 128;
            } else {
                hud_px[i][0] = 255; hud_px[i][1] = 255; hud_px[i][2] = 255; hud_px[i][3] = 255;
            }
        }
        [hud replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:hud_px bytesPerRow:16 * 4];

        // HDR10 target check
        MTLTextureDescriptor *bd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGR10A2Unorm
                                                                                      width:16 height:16 mipmapped:NO];
        bd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        bd.storageMode = MTLStorageModeShared;
        id<MTLTexture> hdr_scene = [device newTextureWithDescriptor:bd];
        id<MTLTexture> hdr_base = [device newTextureWithDescriptor:bd];
        id<MTLTexture> hdr_comp = [device newTextureWithDescriptor:bd];
        uint32_t bg[256], base_out[256], comp_out[256];
        for (int i = 0; i < 256; i++) bg[i] = pack_bgr10a2(120 + i * 2, 300 + i, 50 + i * 3);
        [hdr_scene replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:bg bytesPerRow:16 * 4];

        cb = [q commandBuffer];
        for (int pass_idx = 0; pass_idx < 2; pass_idx++) {
            rp = [MTLRenderPassDescriptor new];
            rp.colorAttachments[0].texture = pass_idx == 0 ? hdr_base : hdr_comp;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            enc = [cb renderCommandEncoderWithDescriptor:rp];
            [enc setRenderPipelineState:pq_nearest];
            [enc setFragmentTexture:hdr_scene atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            if (pass_idx == 1) {
                [enc setRenderPipelineState:hdr_overlay];
                [enc setFragmentTexture:hud atIndex:0];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            }
            [enc endEncoding];
        }
        [cb commit];
        [cb waitUntilCompleted];
        assert(cb.status == MTLCommandBufferStatusCompleted);
        [hdr_base getBytes:base_out bytesPerRow:16 * 4 fromRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0];
        [hdr_comp getBytes:comp_out bytesPerRow:16 * 4 fromRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0];
        for (int i = 0; i < 256; i++) {
            int x = i % 16;
            if (x < 8) {
                assert(comp_out[i] == base_out[i]);
            } else if (x >= 12) {
                // Opaque SDR white (203 nits * LAYER_SCALE = 100 nits) -> PQ(0.01) = ~0.5081 -> code ~520.
                int r, g, b;
                unpack_bgr10a2(comp_out[i], &r, &g, &b);
                assert(abs(r - 520) <= 2 && abs(g - 520) <= 2 && abs(b - 520) <= 2);
            } else {
                assert(comp_out[i] != base_out[i]);
            }
        }

        // SDR target check
        MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:16 height:16 mipmapped:NO];
        sd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        sd.storageMode = MTLStorageModeShared;
        id<MTLTexture> sdr_scene = [device newTextureWithDescriptor:sd];
        id<MTLTexture> sdr_dst = [device newTextureWithDescriptor:sd];
        uint8_t sbg[256][4], sout[256][4];
        for (int i = 0; i < 256; i++) { sbg[i][0] = 30; sbg[i][1] = 80; sbg[i][2] = 140; sbg[i][3] = 255; }
        [sdr_scene replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:sbg bytesPerRow:16 * 4];
        cb = [q commandBuffer];
        rp = [MTLRenderPassDescriptor new];
        rp.colorAttachments[0].texture = sdr_dst;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        enc = [cb renderCommandEncoderWithDescriptor:rp];
        [enc setRenderPipelineState:sdr_present];
        [enc setFragmentTexture:sdr_scene atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc setRenderPipelineState:sdr_overlay];
        [enc setFragmentTexture:hud atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        assert(cb.status == MTLCommandBufferStatusCompleted);
        [sdr_dst getBytes:sout bytesPerRow:16 * 4 fromRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0];
        for (int i = 0; i < 256; i++) {
            int x = i % 16;
            if (x < 8) {
                assert(sout[i][0] == 30 && sout[i][1] == 80 && sout[i][2] == 140 && sout[i][3] == 255);
            } else if (x >= 12) {
                assert(sout[i][0] == 255 && sout[i][1] == 255 && sout[i][2] == 255 && sout[i][3] == 255);
            } else {
                // BGRA8 target: B=50, G=100, R=200 blended at 128/255 over (30, 80, 140)
                assert(abs(sout[i][0] - 40) <= 1 && abs(sout[i][1] - 90) <= 1 && abs(sout[i][2] - 170) <= 1);
            }
        }

        printf("hdr present: ok (1024/1024 10-bit PQ exact, max linear err %.7f, HDR/SDR overlay discard ok)\n", max_err);
    }
    return 0;
}
BODY
} > "$TMP/test.m"

/usr/bin/clang -fobjc-arc -Wall -Werror -O1 -I "$ROOT/tools/metal/bridge" \
    -framework AppKit -framework Metal -framework QuartzCore -framework CoreGraphics \
    "$TMP/test.m" -o "$TMP/test"
"$TMP/test"
