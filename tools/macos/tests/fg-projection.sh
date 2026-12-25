#!/bin/sh
# Exercise the exact pass recognizer and, on supported Macs, the live FG switch without title files.
set -eu
cd "$(dirname "$0")/../../.."
tmp=$(mktemp -d)
trap 'rm -f "$tmp/test"; rmdir "$tmp"' EXIT
{
    # The bridge compiler pre-includes this generated header.
    sed -n "/^cat > .*winmac-family.h.*'HEADER'$/,/^HEADER$/ {/^cat >/d; /^HEADER$/!p; }" tools/macos/metal-bridge.sh
    sed -n '/^#import <AppKit\/AppKit.h>/,/^OBJC$/ { /^OBJC$/!p; }' tools/macos/metal-bridge.sh
    cat <<'TEST'
#include <assert.h>
#define OP(kind, words) ((u64)(kind) | ((u64)(words) << 16))
int main(void)
{
    struct graphics_args g = {
        .kind = 1, .samples = 1, .fragment = 1,
        .colors = {MTLPixelFormatRGBA8Unorm}, .blend = {0x78284143}
    };
    assert(fg_composite_blend(&g));
    g.depth = MTLPixelFormatDepth32Float;
    assert(!fg_composite_blend(&g));
    g.depth = 0;
    g.blend[0] ^= 1;
    assert(!fg_composite_blend(&g));

    u64 pass[52] = {1};
    u64 stream[] = {
        OP(K_RENDER_PIPELINE, 3), 9, 0,
        OP(K_DRAW, 6), MTLPrimitiveTypeTriangle, 0, 6, 1, 0,
        OP(K_END_PASS, 1), OP(K_BARRIER, 1)
    };
    assert(fg_composite_pipeline(pass, stream, 0, 11) == 9);
    assert(hdr_ui_one_draw(stream, 0, 11));
    assert(!hdr_ui_one_draw(stream, 0, 9));
    // Exercise the M3 Max HDR path with real textures and a synthetic command stream.
    @autoreleasepool {
        device = MTLCreateSystemDefaultDevice();
        if (device && winmac_family(device) == 1009) {
            gpu_family = 1009;
            // Exercise full and partial groups on both axes.
            enum { width = 37, height = 9 };
            id<MTLTexture> (^tex)(MTLPixelFormat) = ^id<MTLTexture>(MTLPixelFormat fmt) {
                MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                    width:width height:height mipmapped:NO];
                d.storageMode = MTLStorageModeShared;
                d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
                if (fmt == MTLPixelFormatRGB10A2Unorm) d.usage |= MTLTextureUsageShaderWrite;
                return [device newTextureWithDescriptor:d];
            };
            id<MTLTexture> scene = tex(MTLPixelFormatRG11B10Float), layer = tex(MTLPixelFormatRGBA8Unorm);
            id<MTLTexture> pq = tex(MTLPixelFormatRGB10A2Unorm);
            assert(scene && layer && pq);
            hdr_ui_next(pq, YES);
            assert(!hdr_ui.width);
            fg_ui_split_enabled = YES;
            gpu_family = 1010;
            hdr_ui_next(pq, YES);
            assert(!hdr_ui.width);
            gpu_family = 1009;
            hdr_ui_next(layer, YES);
            assert(!hdr_ui.width);
            hdr_ui_next(pq, NO);
            assert(!hdr_ui.width);
            hdr_ui_next(pq, YES);
            assert(!hdr_ui_pass(scene, pass, stream, 0, 11));
            assert(!hdr_ui_pass(scene, pass, stream, 0, 11));
            pass[2] = 1;
            assert(!hdr_ui_pass(layer, pass, stream, 0, 11));
            pass[2] = 0;
            assert(!hdr_ui_pass(tex(MTLPixelFormatRG11B10Float), pass, stream, 0, 11));
            assert(!hdr_ui_pass(scene, pass, stream, 0, 11));
            pass[2] = 1;
            assert(!hdr_ui_pass(layer, pass, stream, 0, 11));
            pass[2] = 0;
            assert(hdr_ui_pass(scene, pass, stream, 0, 11));
            hdr_ui.saved = YES;
            assert(!hdr_ui_pass(pq, pass, stream, 0, 11));
            assert(hdr_ui.final && fg_composite_target == pq);
            u64 copy[16] = {OP(K_COPY_TEXTURE, 16)};
            copy[10] = (u64)(__bridge void *)layer;
            assert(!fg_tail_target_write_op(pq, copy, 0, 16));
            copy[10] = (u64)(__bridge void *)pq;
            assert(fg_tail_target_write_op(pq, copy, 0, 16) == K_COPY_TEXTURE);
            hdr_ui_next(pq, YES);
            assert(!hdr_ui.saved && !hdr_ui.final && !hdr_ui.scene);
            assert(!fg_composite_target);
            hdr_ui_reset();
            fg_ui_split_enabled = NO;
            assert(hdr_ui_prepare());
            uint32_t pixels[width * height];
            for (int i = 0; i < width * height; ++i) pixels[i] = i ? ((15u<<6) | (15u<<17) | (15u<<27)) : 0;
            MTLRegion r = MTLRegionMake2D(0, 0, width, height);
            [scene replaceRegion:r mipmapLevel:0 withBytes:pixels bytesPerRow:sizeof(uint32_t) * width];
            id<MTLCommandQueue> q = [device newCommandQueue];
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:hdr_ui_encode];
            [ce setTexture:scene atIndex:0];
            [ce setTexture:pq atIndex:1];
            [ce dispatchThreads:MTLSizeMake(width,height,1) threadsPerThreadgroup:hdr_ui_group_size()];
            [ce endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            assert(cb.status == MTLCommandBufferStatusCompleted);
            [pq getBytes:pixels bytesPerRow:sizeof(uint32_t) * width fromRegion:r mipmapLevel:0];
            assert(pixels[0] == 0xc0000000u);
            for (int i = 1; i < width * height; ++i) {
                assert(pixels[i] >> 30 == 3);
                for (int c = 0; c < 3; ++c) assert(abs((int)((pixels[i] >> (10*c)) & 1023) - 153) <= 1);
            }
            puts("HDR UI pass sequence, copy destination and GPU PQ values passed");
        }
    }
    for (unsigned i = 0; i < 10; ++i) assert(!fg_composite_pipeline(pass, stream, 0, i));
    // Mip, actions, second target, depth, stencil, multisampling, layers.
    unsigned fields[] = {1, 2, 5, 40, 44, 50, 51};
    for (unsigned j = 0; j < sizeof fields / sizeof *fields; ++j) {
        unsigned i = fields[j];
        pass[i] = 2;
        assert(!fg_composite_pipeline(pass, stream, 0, 11));
        pass[i] = 0;
    }
    stream[10] = OP(K_DISPATCH, 12);
    assert(!fg_composite_pipeline(pass, stream, 0, 11));
    u64 later[17] = {OP(K_BARRIER, 1), OP(K_COPY_TEXTURE, 16)};
    assert(!fg_read_only_tail(later, 0, 17));
    // Buffer-to-buffer K_COPY (len 6) after K_END_PASS cannot touch the presented texture.
    u64 with_copy[] = {
        OP(K_RENDER_PIPELINE, 3), 9, 0,
        OP(K_DRAW, 6), MTLPrimitiveTypeTriangle, 0, 6, 1, 0,
        OP(K_END_PASS, 1), OP(K_COPY, 6), 0, 0, 0, 0, 0
    };
    assert(fg_composite_pipeline(pass, with_copy, 0, 16) == 9);
    assert(fg_read_only_tail(with_copy, 10, 16));
    // Truncated or wrong-length K_COPY must still be rejected.
    assert(!fg_composite_pipeline(pass, with_copy, 0, 15));
    assert(!fg_read_only_tail(with_copy, 10, 15));
    with_copy[10] = OP(K_COPY, 5);
    assert(!fg_composite_pipeline(pass, with_copy, 0, 15));
    assert(!fg_read_only_tail(with_copy, 10, 15));
    u64 disp_same[12] = {OP(K_DISPATCH, 12)};
    assert(!fg_read_only_tail(disp_same, 0, 12));
    stream[6] = 3;
    assert(!fg_composite_pipeline(pass, stream, 0, 10));
    stream[6] = 6;
    stream[3] = OP(K_DRAW_INDEXED, 6);
    assert(!fg_composite_pipeline(pass, stream, 0, 10));
    stream[3] = OP(K_DRAW, 0);
    assert(!fg_composite_pipeline(pass, stream, 0, 10));
    u64 twice[] = {OP(K_RENDER_PIPELINE, 3), 9, 0, OP(K_DRAW, 6), 3, 0, 6, 1, 0,
                   OP(K_DRAW, 6), 3, 0, 6, 1, 0, OP(K_END_PASS, 1)};
    assert(!fg_composite_pipeline(pass, twice, 0, 16));
    assert(!hdr_ui_one_draw(twice, 0, 16));
    // Single-plane UI split is decoupled from M5-only projection and is opt-in.
    assert(!fg_ui_split_env(NO, NULL));
    assert(!fg_ui_split_env(NO, ""));
    assert(fg_ui_split_env(NO, "1"));
    assert(fg_ui_split_env(NO, "on"));
    assert(!fg_ui_split_env(NO, "0"));
    assert(!fg_ui_split_env(NO, "off"));
    assert(!fg_ui_split_env(NO, "false"));
    assert(fg_ui_split_env(YES, "0"));
    // Buffer-only tail ops (K_COPY/K_FILL/K_BARRIER) cannot write fg_composite_target;
    // dispatches and untargeted texture copies still invalidate it.
    u64 buf_tail[12] = {OP(K_BARRIER, 1), OP(K_COPY, 6), 0, 0, 0, 0, 0, OP(K_FILL, 5), 0, 0, 0, 0};
    assert(fg_tail_target_write_op(nil, buf_tail, 0, 12) == 0);
    u64 disp_tail[12] = {OP(K_DISPATCH, 12)};
    assert(fg_tail_target_write_op(nil, disp_tail, 0, 12) == K_DISPATCH);
    assert(fg_tail_target_write_op(nil, later, 0, 17) == K_COPY_TEXTURE);
#if WINMAC_HAVE_MFX_FG
    @autoreleasepool {
        device = MTLCreateSystemDefaultDevice();
        if (@available(macOS 26.0, *)) {
            if ([device supportsFamily:(MTLGPUFamily)1010] &&
                [MTLFXFrameInterpolatorDescriptor supportsDevice:device]) {
                setenv("WINMAC_METALFX_FG", "0", 1);
                fg_project_enabled = YES;
                mfx_fg_init();
                assert(!mfx_fg_enabled);
                struct panel_args toggle = {.op = 2, .slot = 0, .value = 1};
                panel(&toggle);
                assert(toggle.ok && toggle.value && fg_risk_pso);
                for (int n = 0; n < 6; ++n) fg_motion_result(NO);
                assert(!atomic_load(&fg_motion_hold));
                toggle.value = 2;
                panel(&toggle);
                assert(toggle.ok && !toggle.value);
                puts("Live FG switch and projection guard passed");
            }
        }
    }
#endif
    return 0;
}
TEST
} | /usr/bin/clang -mmacosx-version-min=15.0 -fobjc-arc -iquote tools/metal/frame-replay -iquote tools/metal/bridge -x objective-c - \
    tools/metal/bridge/dualsense.m -framework CoreAudio -framework GameController -framework CoreHaptics \
    -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -o "$tmp/test"
"$tmp/test"
echo "Frame projection pass checks passed"
