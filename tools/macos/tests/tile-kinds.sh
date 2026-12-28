#!/bin/sh
# Checks which passes the table in tile-kinds.h picks, that all three tile sizes draw the exact same picture, and the
# launcher default. No Wine or game files needed.
set -eu
cd "$(dirname "$0")/../../.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
{
    printf '#import <Foundation/Foundation.h>\n#import <Metal/Metal.h>\n#include <os/lock.h>\ntypedef unsigned long long u64;\n'
    sed -nE 's/^    (K_PASS|K_END_PASS|K_DRAW|K_DRAW_INDEXED|K_DRAW_MESH|K_DRAW_GEOMETRY|K_INDIRECT) = ([0-9]+),.*/enum { \1 = \2 };/p' tools/macos/metal-bridge.sh
    printf '#include "%s"\n' "$PWD/tools/metal/bridge/tile-kinds.h"
    cat <<'TEST'
#define CHECK(x) do { if (!(x)) { fprintf(stderr, "tile-kinds: %s\n", #x); return 1; } } while (0)
#define HEAD(k, l) ((u64)(k) | (u64)(l) << 16)
int main(void)
{
    @autoreleasepool {
        u64 pass[53] = { 0 };                       // 48x30, no targets, two draws, 32 instances: in the table
        pass[48] = 48; pass[49] = 30;
        const u64 two[] = { HEAD(K_DRAW, 6), 4, 0, 12, 16, 0, HEAD(K_DRAW, 6), 4, 0, 12, 16, 0, HEAD(K_END_PASS, 1) };
        CHECK(tile_kinds_side(pass, two, 0, 13) == 2);
        pass[0] = 1;
        CHECK(tile_kinds_side(pass, two, 0, 13) == 0); // one more target: not in the table
        id<MTLDevice> d = MTLCreateSystemDefaultDevice();
        if (!d) { puts("tile-kinds: no Metal device, only checked the table"); return 0; }
        NSError *e = nil;
        id<MTLLibrary> l = [d newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal; struct O{float4 p[[position]];uint i[[flat]];};"
            "vertex O v(uint v[[vertex_id]],uint i[[instance_id]]){uint h=i*2654435761u;float2 c=float2(h&1023,(h>>10)&1023)/512-1;O o;"
            "o.p=float4(c*float2(1,.1)+float2(v&1,v>>1)*.03,float((h>>20)&255)/256,1);o.i=i;return o;}"
            "fragment uint2 f(O o[[stage_in]]){return uint2(o.i,uint(o.p.x));}" options:nil error:&e];
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [l newFunctionWithName:@"v"]; pd.fragmentFunction = [l newFunctionWithName:@"f"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatRG32Uint; pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        id<MTLRenderPipelineState> ps = [d newRenderPipelineStateWithDescriptor:pd error:&e];
        CHECK(ps);
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        dd.depthCompareFunction = MTLCompareFunctionLess; dd.depthWriteEnabled = YES;
        id<MTLCommandQueue> q = [d newCommandQueue];
        id<MTLBuffer> out[3];
        for (int k = 0; k < 3; k++) {
            MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG32Uint width:500 height:300 mipmapped:NO];
            t.usage = MTLTextureUsageRenderTarget; t.storageMode = MTLStorageModePrivate;
            id<MTLTexture> c = [d newTextureWithDescriptor:t];
            t.pixelFormat = MTLPixelFormatDepth32Float;
            MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor new];
            p.colorAttachments[0].texture = c; p.colorAttachments[0].loadAction = MTLLoadActionClear; p.colorAttachments[0].storeAction = MTLStoreActionStore;
            p.depthAttachment.texture = [d newTextureWithDescriptor:t]; p.depthAttachment.loadAction = MTLLoadActionClear; p.depthAttachment.clearDepth = 1;
            tile_set(p, (uint32_t)k + 1);
            CHECK(p.tileWidth == (k == 1 ? 16 : 32) && p.tileHeight == (k ? 16 : 32));
            id<MTLCommandBuffer> b = [q commandBuffer];
            id<MTLRenderCommandEncoder> r = [b renderCommandEncoderWithDescriptor:p];
            [r setRenderPipelineState:ps]; [r setDepthStencilState:[d newDepthStencilStateWithDescriptor:dd]];
            [r drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:20000];
            [r endEncoding];
            out[k] = [d newBufferWithLength:500 * 300 * 8 options:0];
            id<MTLBlitCommandEncoder> x = [b blitCommandEncoder];
            [x copyFromTexture:c sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(500, 300, 1)
                      toBuffer:out[k] destinationOffset:0 destinationBytesPerRow:4000 destinationBytesPerImage:1200000];
            [x endEncoding]; [b commit]; [b waitUntilCompleted];
            CHECK(!b.error);
        }
        u64 drawn = 0; for (int i = 0; i < 150000; i++) drawn += ((u64 *)out[0].contents)[i] != 0;
        CHECK(drawn > 5000);
        CHECK(!memcmp(out[0].contents, out[1].contents, 1200000));
        CHECK(!memcmp(out[0].contents, out[2].contents, 1200000));
        printf("tile-kinds: table and picture ok (%llu pixels drawn)\n", drawn);
    }
    return 0;
}
TEST
} > "$root/t.m"
clang -fobjc-arc -framework Foundation -framework Metal "$root/t.m" -o "$root/t"
WINMAC_METAL_TILE_KINDS=1 "$root/t"
# Off on every family, and an explicit value stays.
mkdir -p "$root/tools/macos" "$root/target/metal"
cp tools/macos/play-main-mac.sh "$root/tools/macos/"
printf '#!/bin/sh\necho "${WINMAC_METAL_TILE_KINDS-unset}"\n' > "$root/tools/macos/winmac.sh"
for family in 1007 1008 1009 1010; do
    printf '#!/bin/sh\necho %s\n' "$family" > "$root/target/metal/gpu-family"
    chmod +x "$root/tools/macos/winmac.sh" "$root/target/metal/gpu-family"
    launch() { env -i PATH="$PATH" WINMAC_GPU=metal RAYS=0 "$@" sh "$root/tools/macos/play-main-mac.sh" test.exe 2> /dev/null; }
    [ "$(launch)" = unset ] && [ "$(launch WINMAC_METAL_TILE_KINDS=1)" = 1 ] || { echo "tile-kinds: wrong default on family $family" >&2; exit 1; }
done
echo 'tile-kinds: launcher defaults ok'
