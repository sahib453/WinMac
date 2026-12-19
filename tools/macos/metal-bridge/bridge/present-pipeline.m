// What a present draws with: the layer and its counter, the pipeline to the drawable, its filter and the spatial scaler.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

#include "layer-hud.h"

static id<MTLRenderPipelineState> make_present_pipeline(void)
{
    if (present_pipeline) return present_pipeline;
    NSError *e = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:PRESENT_SOURCE options:nil error:&e];
    if (!library) {
        fprintf(stderr, "winmac_metal: present shader failed: %s\n", e.localizedDescription.UTF8String ?: "?");
        return nil;
    }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"present_vertex"];
    d.fragmentFunction = [library newFunctionWithName:@"present_fragment"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    present_pipeline = [device newRenderPipelineStateWithDescriptor:d error:&e];
    d.fragmentFunction = [library newFunctionWithName:@"present_linear_fragment"];
    present_linear_pipeline = [device newRenderPipelineStateWithDescriptor:d error:&e];
    // Reject inconsistent intermediate colors in the existing presentation
    // pass, before drawing the HUD. Only the guard reads both rendered frames.
    const char *guard = getenv("WINMAC_METALFX_FG_GUARD");
    if (guard && !strcmp(guard, "1")) {
        d.fragmentFunction = [library newFunctionWithName:@"fg_guard_fragment"];
        fg_guard_pipeline = [device newRenderPipelineStateWithDescriptor:d error:&e];
        const char *edge = getenv("WINMAC_METALFX_FG_EDGE");
        if (edge && !strcmp(edge, "1")) {
            d.fragmentFunction = [library newFunctionWithName:@"fg_edge_fragment"];
            fg_edge_pipeline = [device newRenderPipelineStateWithDescriptor:d error:&e];
            fprintf(stderr, "winmac_metal: FG motion edge guard %s\n",
                    fg_edge_pipeline ? "enabled" : (e.localizedDescription.UTF8String ?: "unavailable"));
        }
        fprintf(stderr, "winmac_metal: FG color guard %s\n",
                fg_guard_pipeline ? "enabled" : (e.localizedDescription.UTF8String ?: "unavailable"));
    }
    // The overlay plane over it: lerp by the overlay's alpha (composite.rs).
    d.fragmentFunction = [library newFunctionWithName:@"overlay_fragment"];
    d.colorAttachments[0].blendingEnabled = YES;
    d.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    d.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    d.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorZero;
    d.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
    overlay_pipeline = [device newRenderPipelineStateWithDescriptor:d error:&e];
    // Live FPS HUD overlay (drawn on top of game & UI overlay).
    d.vertexFunction = [library newFunctionWithName:@"fps_hud_vertex"];
    d.fragmentFunction = [library newFunctionWithName:@"fps_hud_fragment"];
    fps_hud_pipeline = [device newRenderPipelineStateWithDescriptor:d error:&e];
    // The layer's own panels (entry 18): the counter's rectangle, a texture's texels in it.
    d.fragmentFunction = [library newFunctionWithName:@"panel_fragment"];
    d.colorAttachments[0].blendingEnabled = NO;
    panel_pipeline = [device newRenderPipelineStateWithDescriptor:d error:&e];
    return present_pipeline;
}

// 3: presents frame `frame`: texture `texture` scaled to the drawable, or a
// clear to a colour that moves with the frame number when it is 0. The
// present is committed behind everything submitted before it. `cpu_ns` is
// the time in this call, `waited_ns` the part of it spent waiting for a
// drawable. Every `refit` frames the drawable size follows the window.
// WINMAC_METAL_PRESENT_FILTER=nearest (default) | linear | metalfx: how the title's output plane is scaled to the drawable.
// metalfx is Apple's spatial scaler (MTLFXSpatialScaler), used only when the drawable is at least as big as the plane in both
// directions (it cannot shrink); otherwise the present stays nearest. The plane is copied into the scaler's own tracked texture
// first, behind the title's fence, because the scaler's encoder cannot wait on a fence.
// What the environment asks for; the settings menu changes `present_filter_mode` while the title runs (entry 18).
static int present_filter_env(void)
{
    const char *e = getenv("WINMAC_METAL_PRESENT_FILTER");
    return !e ? 0 : !strcmp(e, "linear") ? 1 : !strcmp(e, "metalfx") ? 2 : 0;
}
static int present_filter_mode = -1;
static int present_filter(void)
{
    if (present_filter_mode < 0) {
        present_filter_mode = present_filter_env();
        if (present_filter_mode) fprintf(stderr, "winmac_metal: present filter %s\n", present_filter_mode == 1 ? "linear" : "metalfx");
    }
    return present_filter_mode;
}
static id<MTLFXSpatialScaler> fx_scaler;
static id<MTLTexture> fx_in, fx_out;
static NSUInteger fx_iw, fx_ih, fx_ow, fx_oh;
static MTLPixelFormat fx_ifmt, fx_ofmt;
static int fx_failed;
static id<MTLTexture> fx_prepare(id<MTLTexture> plane, MTLPixelFormat format, NSUInteger width, NSUInteger height)
{
    if (fx_failed || plane.width > width || plane.height > height) return nil;
    if (fx_scaler && fx_iw == plane.width && fx_ih == plane.height && fx_ow == width && fx_oh == height &&
        fx_ifmt == plane.pixelFormat && fx_ofmt == format)
        return fx_out;
    fx_scaler = nil; fx_in = nil; fx_out = nil;
    if (![MTLFXSpatialScalerDescriptor supportsDevice:device]) { fx_failed = 1; fprintf(stderr, "winmac_metal: MetalFX spatial scaler not supported here\n"); return nil; }
    MTLFXSpatialScalerDescriptor *d = [MTLFXSpatialScalerDescriptor new];
    d.inputWidth = plane.width; d.inputHeight = plane.height;
    d.outputWidth = width; d.outputHeight = height;
    d.colorTextureFormat = plane.pixelFormat; d.outputTextureFormat = format;
    d.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
    id<MTLFXSpatialScaler> s = [d newSpatialScalerWithDevice:device];
    if (!s) { fx_failed = 1; fprintf(stderr, "winmac_metal: MetalFX spatial scaler refused %lux%lu format %lu -> %lux%lu format %lu\n", (unsigned long)plane.width, (unsigned long)plane.height, (unsigned long)plane.pixelFormat, (unsigned long)width, (unsigned long)height, (unsigned long)format); return nil; }
    MTLTextureDescriptor *ti = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:plane.pixelFormat width:plane.width height:plane.height mipmapped:NO];
    ti.storageMode = MTLStorageModePrivate; ti.usage = s.colorTextureUsage | MTLTextureUsageShaderRead;
    MTLTextureDescriptor *to = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    to.storageMode = MTLStorageModePrivate; to.usage = s.outputTextureUsage | MTLTextureUsageShaderRead;
    fx_in = [device newTextureWithDescriptor:ti]; fx_out = [device newTextureWithDescriptor:to];
    if (!fx_in || !fx_out) { fx_failed = 1; fx_in = nil; fx_out = nil; return nil; }
    fx_scaler = s; fx_iw = plane.width; fx_ih = plane.height; fx_ow = width; fx_oh = height; fx_ifmt = plane.pixelFormat; fx_ofmt = format;
    fprintf(stderr, "winmac_metal: MetalFX spatial scaler %lux%lu -> %lux%lu\n", (unsigned long)fx_iw, (unsigned long)fx_ih, (unsigned long)fx_ow, (unsigned long)fx_oh);
    return fx_out;
}
