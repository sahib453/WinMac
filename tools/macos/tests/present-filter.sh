#!/bin/sh
# Check how the finished picture is scaled to the window, without starting Wine: the launcher's choice by GPU family, and
# the sizes the bridge uses MetalFX's spatial scaler for.
set -eu
cd "$(dirname "$0")/../../.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/tools/macos" "$root/target/metal"
cp tools/macos/play-main-mac.sh "$root/tools/macos/"
cat > "$root/tools/macos/winmac.sh" <<'STUB'
#!/bin/sh
printf '%s\n' "${WINMAC_METAL_PRESENT_FILTER-unset}"
STUB
chmod +x "$root/tools/macos/winmac.sh"
check() {
    expected=$1
    shift
    actual=$(env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin WINMAC_GPU=metal RAYS=0 "$@" sh "$root/tools/macos/play-main-mac.sh" test.exe 2>/dev/null)
    [ "$actual" = "$expected" ] || { echo "Expected $expected for family ${family:-unknown} '$*', got $actual" >&2; exit 1; }
}
# No family helper (an old build): the cheap filter.
check linear
for family in 1007 1008 1009 1010; do
    printf '#!/bin/sh\necho %s\n' "$family" > "$root/target/metal/gpu-family"
    chmod +x "$root/target/metal/gpu-family"
    if [ "$family" = 1010 ]; then check metalfx; else check linear; fi
    for choice in nearest linear metalfx edge; do check "$choice" "WINMAC_METAL_PRESENT_FILTER=$choice"; done
done

{
    printf '%s\n' '#import <Metal/Metal.h>' '#import <MetalFX/MetalFX.h>' '#include <assert.h>' '#include <stdio.h>' 'static id<MTLDevice> device;'
    # The Objective-C source is embedded in the bridge's build script.
    sed -n '/^static id<MTLFXSpatialScaler> fx_scaler;/,/^}/p' tools/macos/metal-bridge.sh
    cat <<'OBJC'
int main(void)
{
    @autoreleasepool {
        device = MTLCreateSystemDefaultDevice();
        if (!device || ![MTLFXSpatialScalerDescriptor supportsDevice:device]) { puts("no MetalFX spatial scaler here: sizes not checked"); return 0; }
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1920 height:1080 mipmapped:NO];
        d.storageMode = MTLStorageModePrivate;
        id<MTLTexture> plane = [device newTextureWithDescriptor:d];
        assert(!fx_prepare(plane, MTLPixelFormatBGRA8Unorm, 1920, 1080)); // the same size: nothing to scale
        assert(!fx_prepare(plane, MTLPixelFormatBGRA8Unorm, 1512, 850));  // it cannot shrink
        id<MTLTexture> out = fx_prepare(plane, MTLPixelFormatBGRA8Unorm, 3024, 1701);
        assert(out && out.width == 3024 && out.height == 1701);
        assert(fx_prepare(plane, MTLPixelFormatBGRA8Unorm, 3024, 1701) == out); // kept for the next frame
    }
    return 0;
}
OBJC
} > "$root/check.m"
/usr/bin/clang -fobjc-arc -Wall -Werror "$root/check.m" -framework Foundation -framework Metal -framework MetalFX -o "$root/check"
"$root/check"
# The edge filter: its programs and the guards that call it are made, a plain picture stays as it is, and a sharp edge
# keeps its two colours on either side.
{
    printf '%s\n' '#import <Metal/Metal.h>' '#include <assert.h>' '#include <stdio.h>' '#include <stdlib.h>' '#include <string.h>' 'static id<MTLDevice> device;' \
        'static int hdr_on(void) { return 0; }' \
        'static id<MTLRenderPipelineState> fg_guard_pipeline, fg_edge_pipeline, fg_guard_split_pipeline, fg_edge_split_pipeline, fg_moved_pipeline, fg_moved_split_pipeline;'
    awk '/^static NSString \*const PRESENT_SOURCE = @/{on=1} on{print; if (/";$/) exit}' tools/metal/bridge/layer-hud.h
    cat tools/metal/bridge/present-edge.h
    cat <<'OBJC'
static void draw(id<MTLCommandQueue> queue, const uint8_t (*plane)[4], uint8_t (*shown)[4])
{
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:32 height:32 mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    id<MTLTexture> from = [device newTextureWithDescriptor:d];
    [from replaceRegion:MTLRegionMake2D(0, 0, 32, 32) mipmapLevel:0 withBytes:plane bytesPerRow:128];
    d.width = 58; d.height = 58; d.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> to = [device newTextureWithDescriptor:d];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor new];
    pass.colorAttachments[0].texture = to;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:edge_present_pipeline(MTLPixelFormatBGRA8Unorm)];
    [encoder setFragmentTexture:from atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    assert(commands.status == MTLCommandBufferStatusCompleted);
    [to getBytes:shown bytesPerRow:58 * 4 fromRegion:MTLRegionMake2D(0, 0, 58, 58) mipmapLevel:0];
}
int main(void)
{
    @autoreleasepool {
        setenv("WINMAC_METAL_PRESENT_FILTER", "edge", 1);
        assert(present_filter() == 3);
        device = MTLCreateSystemDefaultDevice();
        if (!device) { puts("no GPU here: the edge filter is not checked"); return 0; }
        assert(edge_present_pipeline(MTLPixelFormatBGRA8Unorm));
        NSError *e = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:PRESENT_SOURCE options:nil error:&e];
        NSString *names[6] = { @"fg_guard_fragment", @"fg_guard_split_fragment", @"fg_edge_fragment", @"fg_edge_split_fragment", @"fg_moved_fragment", @"fg_moved_split_fragment" };
        id<MTLRenderPipelineState> guards[6];
        for (int i = 0; i < 6; i++) {
            MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = [library newFunctionWithName:@"present_vertex"];
            d.fragmentFunction = [library newFunctionWithName:names[i]];
            d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            guards[i] = [device newRenderPipelineStateWithDescriptor:d error:&e];
            assert(guards[i]);
        }
        fg_guard_pipeline = guards[0]; fg_guard_split_pipeline = guards[1]; fg_edge_pipeline = guards[2];
        fg_edge_split_pipeline = guards[3]; fg_moved_pipeline = guards[4]; fg_moved_split_pipeline = guards[5];
        for (int i = 0; i < 6; i++) assert(edge_guard_pipeline(guards[i], MTLPixelFormatBGRA8Unorm));
        assert(!edge_guard_pipeline(nil, MTLPixelFormatBGRA8Unorm));
        id<MTLCommandQueue> queue = [device newCommandQueue];
        static uint8_t plane[32 * 32][4], shown[58 * 58][4];
        for (int i = 0; i < 32 * 32; i++) memcpy(plane[i], (uint8_t[4]){ 40, 120, 200, 255 }, 4);
        draw(queue, plane, shown);
        for (int i = 0; i < 58 * 58; i++) for (int c = 0; c < 4; c++) assert(abs(shown[i][c] - plane[0][c]) <= 1);
        // A step from 50 to 200, sharpened by no more than 15 % of it on either side, and as it was away from it.
        for (int i = 0; i < 32 * 32; i++) memset(plane[i], i % 32 < 16 ? 50 : 200, 3);
        draw(queue, plane, shown);
        for (int i = 0; i < 58 * 58; i++) assert(shown[i][1] >= 50 - 24 && shown[i][1] <= 200 + 24);
        for (int y = 0; y < 58; y++) assert(abs(shown[58 * y + 10][1] - 50) <= 1 && abs(shown[58 * y + 48][1] - 200) <= 1);
    }
    return 0;
}
OBJC
} > "$root/edge.m"
/usr/bin/clang -fobjc-arc -Wall -Werror "$root/edge.m" -framework Foundation -framework Metal -o "$root/edge"
"$root/edge"
echo 'Present filter tests passed'
