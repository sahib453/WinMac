// WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
// Separate RGBA8 HUD on the Apple family 10 Metal 4 settle path. The presenter's
// submit lock protects the history, and q4 waits for both displays before reuse.
#include "fg-overlay-source.h"

static id<MTLComputePipelineState> fg_hud_tiles, fg_hud_icons, fg_hud_motion, fg_hud_mid;
static id<MTLTexture> fg_overlay_prev, fg_overlay_mid[3]; // up to 3 made pictures (4x FG)
static id<MTLBuffer> fg_overlay_field;
static u64 fg_overlay_frame;

static void fg_overlay_release(void)
{
    if (fg_overlay_prev) defer_unresident(fg_overlay_prev);
    for (int i = 0; i < 3; i++) { if (fg_overlay_mid[i]) defer_unresident(fg_overlay_mid[i]); fg_overlay_mid[i] = nil; }
    if (fg_overlay_field) defer_unresident(fg_overlay_field);
    fg_overlay_prev = nil;
    fg_overlay_field = nil;
    fg_overlay_frame = 0;
}

static BOOL fg_overlay_init(NSUInteger w, NSUInteger h, int count)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        __block NSError *e = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:FG_OVERLAY_SOURCE options:nil error:&e];
        id<MTLComputePipelineState> (^kernel)(NSString *) = ^id<MTLComputePipelineState>(NSString *name) {
            id<MTLFunction> f = [lib newFunctionWithName:name];
            return f ? [device newComputePipelineStateWithFunction:f error:&e] : nil;
        };
        fg_hud_tiles = kernel(@"wmHudTiles");
        fg_hud_icons = kernel(@"wmHudIcons");
        fg_hud_motion = kernel(@"wmHudMotion");
        fg_hud_mid = kernel(@"wmHudMid");
        if (!fg_hud_tiles || !fg_hud_icons || !fg_hud_motion || !fg_hud_mid)
            fprintf(stderr, "winmac_metal: HUD interpolation unavailable (%s)\n", e.localizedDescription.UTF8String ?: "missing kernel");
    });
    if (!fg_hud_tiles || !fg_hud_icons || !fg_hud_motion || !fg_hud_mid) return NO;
    NSUInteger tiles = ((w + 15) / 16) * ((h + 15) / 16);
    if (fg_overlay_prev.width == w && fg_overlay_prev.height == h && fg_overlay_field.length == FG_HUD_HEADER + tiles * FG_HUD_CELL
        && (count < 2 || fg_overlay_mid[1]) && (count < 3 || fg_overlay_mid[2])) return YES;
    fg_overlay_release();
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                             width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> prev = [device newTextureWithDescriptor:d];
    d.usage |= MTLTextureUsageShaderWrite;
    id<MTLTexture> made = [device newTextureWithDescriptor:d];
    id<MTLTexture> second = count > 1 ? [device newTextureWithDescriptor:d] : nil;
    id<MTLTexture> third = count > 2 ? [device newTextureWithDescriptor:d] : nil;
    id<MTLBuffer> field = [device newBufferWithLength:FG_HUD_HEADER + tiles * FG_HUD_CELL options:MTLResourceStorageModePrivate];
    if (!prev || !made || !field || (count > 1 && !second) || (count > 2 && !third)) return NO;
    fg_overlay_prev = prev;
    fg_overlay_mid[0] = made;
    fg_overlay_mid[1] = second;
    fg_overlay_mid[2] = third;
    fg_overlay_field = field;
    make_resident(prev);
    make_resident(made);
    if (second) make_resident(second);
    if (third) make_resident(third);
    make_resident(field);
    mtl4_fg_project_sync_residency();
    return YES;
}

// The original overlay can be reused by the game. Snapshot it after matching
// and display that same snapshot on the real frame. A gap seeds a new pair. `out` gets the overlays of `count` made
// pictures, evenly spread.
static BOOL fg_overlay_encode(id<MTL4CommandBuffer> cb, id<MTLTexture> overlay, id<MTLTexture> __strong *out, int count,
    id<MTLBuffer> ubuf, size_t *uused, u64 frame, NSMutableArray *keep) API_AVAILABLE(macos(26.0))
{
    NSUInteger w = overlay.width, h = overlay.height;
    if (overlay.pixelFormat != MTLPixelFormatRGBA8Unorm || overlay.textureType != MTLTextureType2D
        || w > 3840 || h > 2160 || !fg_overlay_init(w, h, count)) return NO;
    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
    if (!ce) return NO;
    [ce waitForFence:mtl4_fence beforeEncoderStages:(MTLStageDispatch | MTLStageBlit)];
    BOOL pair = fg_overlay_frame && frame == fg_overlay_frame + 1;
    if (pair) for (int i = 0; i < count; i++) {
        const float back = 1.0f - (float)(i + 1) / (count + 1);
        NSUInteger tw = (w + 15) / 16, th = (h + 15) / 16;
        [ce fillBuffer:fg_overlay_field range:NSMakeRange(0, FG_HUD_HEADER) value:0];
        [ce barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        id<MTL4ArgumentTable> at = (id<MTL4ArgumentTable>)mtl4_at_pres_c;
        [ce setArgumentTable:at];
        [at setTexture:overlay.gpuResourceID atIndex:0];
        [at setTexture:fg_overlay_prev.gpuResourceID atIndex:1];
        [at setTexture:fg_overlay_mid[i].gpuResourceID atIndex:2];
        [at setAddress:fg_overlay_field.gpuAddress + FG_HUD_HEADER atIndex:0];
        [at setAddress:fg_flow_scene.gpuAddress atIndex:1];
        [at setAddress:fg_overlay_field.gpuAddress atIndex:2];
        [at setAddress:mtl4_pres_push(ubuf, uused, &back, sizeof(back), keep, NULL) atIndex:3];
        [ce setComputePipelineState:fg_hud_tiles];
        [ce dispatchThreadgroups:MTLSizeMake(tw, th, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        [ce setComputePipelineState:fg_hud_icons];
        [ce dispatchThreads:MTLSizeMake(tw, th, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        [ce setComputePipelineState:fg_hud_motion];
        [ce dispatchThreads:MTLSizeMake(tw, th, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        [ce setComputePipelineState:fg_hud_mid];
        [ce dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
        static dispatch_once_t notice;
        dispatch_once(&notice, ^{
            fprintf(stderr, "winmac_metal: FG HUD motion active (%lux%lu, whole icons, fixed text)\n", (unsigned long)w, (unsigned long)h);
        });
    }
    [ce copyFromTexture:overlay toTexture:fg_overlay_prev];
    [ce updateFence:mtl4_fence afterEncoderStages:(MTLStageDispatch | MTLStageBlit)];
    [ce endEncoding];
    [keep addObject:overlay];
    [keep addObject:fg_overlay_prev];
    for (int i = 0; i < count; i++) { [keep addObject:fg_overlay_mid[i]]; out[i] = pair ? fg_overlay_mid[i] : fg_overlay_prev; }
    [keep addObject:fg_overlay_field];
    fg_overlay_frame = frame;
    return YES;
}
