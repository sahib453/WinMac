#!/bin/sh
# The mods' overlay (panel place 3) as the bridge draws it: its pipeline is made at the first use, and a picture stretched
# over a larger drawable keeps its colour at soft edges. No Wine and no game; needs a Mac with a GPU.
set -eu
[ "$(uname -s)" = Darwin ] || { echo "skipped: needs a Mac"; exit 0; }
cd "$(dirname "$0")/../../.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
{
    printf '%s\n' '#import <Metal/Metal.h>' '#include <assert.h>' '#include <stdio.h>' '#include <stdlib.h>' '#include <string.h>' 'static id<MTLDevice> device;'
    sed -n '/^struct fps_hud_uniform {/,/^};/p' tools/metal/bridge/layer-hud.h
    awk '/^static NSString \*const PRESENT_SOURCE = @/{on=1} on{print; if (/";$/) exit}' tools/metal/bridge/layer-hud.h
    sed -n '/^static MTLRenderPipelineDescriptor \*mod_descriptor;/,/^}/p' tools/metal/bridge/layer-hud.h
    cat <<'OBJC'
enum { SIDE = 32, SHOWN = 64 };
int main(void)
{
    @autoreleasepool {
        device = MTLCreateSystemDefaultDevice();
        if (!device) { puts("no GPU here: the mods' overlay is not checked"); return 0; }
        NSError *e = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:PRESENT_SOURCE options:nil error:&e];
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [library newFunctionWithName:@"fps_hud_vertex"];
        d.fragmentFunction = [library newFunctionWithName:@"mod_fragment"];
        d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        d.colorAttachments[0].blendingEnabled = YES;
        d.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        d.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        d.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorZero;
        d.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
        assert(!mod_pipeline_now()); // nothing to make it from yet, and it is asked for again
        mod_descriptor = [d copy];
        id<MTLRenderPipelineState> pipeline = mod_pipeline_now();
        assert(pipeline && mod_pipeline_now() == pipeline);

        // White on the left half, clear on the right, and a half clear white row; premultiplied, as overlay/mods.rs has it.
        static uint8_t from[SIDE * SIDE][4], shown[SHOWN * SHOWN][4];
        for (int i = 0; i < SIDE * SIDE; i++)
            if (i % SIDE < SIDE / 2) memset(from[i], i / SIDE == 0 ? 128 : 255, 4);
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:SIDE height:SIDE mipmapped:NO];
        t.storageMode = MTLStorageModeShared;
        id<MTLTexture> picture = [device newTextureWithDescriptor:t];
        [picture replaceRegion:MTLRegionMake2D(0, 0, SIDE, SIDE) mipmapLevel:0 withBytes:from bytesPerRow:SIDE * 4];
        t.width = SHOWN; t.height = SHOWN; t.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> to = [device newTextureWithDescriptor:t];
        id<MTLCommandQueue> queue = [device newCommandQueue];
        // Over white nothing may be darker, at the soft edge either. Over black the picture itself must be there.
        for (int white = 1; white >= 0; white--) {
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor new];
            pass.colorAttachments[0].texture = to;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].clearColor = MTLClearColorMake(white, white, white, 1);
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
            struct fps_hud_uniform u = { .rect = { 0, 0, SIDE, SIDE }, .inv_target = { 1.0f / SIDE, 1.0f / SIDE } };
            [encoder setRenderPipelineState:pipeline];
            [encoder setVertexBytes:&u length:sizeof u atIndex:0];
            [encoder setFragmentTexture:picture atIndex:0];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
            [encoder endEncoding];
            [commands commit];
            [commands waitUntilCompleted];
            assert(commands.status == MTLCommandBufferStatusCompleted);
            [to getBytes:shown bytesPerRow:SHOWN * 4 fromRegion:MTLRegionMake2D(0, 0, SHOWN, SHOWN) mipmapLevel:0];
            for (int i = 0; i < SHOWN * SHOWN; i++) {
                int x = i % SHOWN, y = i / SHOWN, v = shown[i][1], low = 253, high = 255;
                if (!white) {
                    // Away from the edges: the white part, the clear part, and the half clear row's first line.
                    if (y == 0 && x < SHOWN / 2 - 2) { low = 126; high = 130; }
                    else if (y >= 4 && x < SHOWN / 2 - 2) low = 253;
                    else if (x >= SHOWN / 2 + 2) { low = 0; high = 0; }
                    else continue;
                }
                if (v < low || v > high) {
                    fprintf(stderr, "over %s: %d at %d, %d, not %d to %d\n", white ? "white" : "black", v, x, y, low, high);
                    return 1;
                }
            }
        }
    }
    return 0;
}
OBJC
} > "$root/check.m"
/usr/bin/clang -fobjc-arc -Wall -Werror "$root/check.m" -framework Foundation -framework Metal -o "$root/check"
"$root/check"
echo 'Mods overlay tests passed'
