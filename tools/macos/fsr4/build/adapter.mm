#include "winmac_fsr4.h"
#include "winmac_version.h"
#include "fsr411_runtime.h"
#include <atomic>
#include <mutex>
#include <memory>

namespace {
struct State {
    id<MTLCommandQueue> queue;
    const void *owner = nullptr;
    fsr411::Runtime runtime;
    fsr411::View view;
    fsr411::Options options;
    // Simdgroup kernels that cannot be set up on this GPU would be compiled again for every frame: until a first
    // frame is encoded, three failures in a row leave one try in 300 frames.
    unsigned failures = 0, waited = 0;
    bool encoded = false;

    State(id<MTLCommandQueue> q, const std::string &root, const std::string &mode)
        : queue(q), runtime(q.device, root, root + "/build") {
        options.allowCompile = false;
#if WINMAC_FSR4_GRAPH_V5
        // The port's reduced grid: the same model and weights on a coarser grid every frame, with its own final
        // pass (cheaper, and lossy). Never a skipped frame: frame generation takes every picture.
        options.reducedGrid.enabled = mode == "lite-rg" || mode == "full-rg";
#endif
        // WINMAC_FSR4_MODE: which of the port's models upscales. Each needs its own prepared graphs.
        options.modelLite = mode == "lite" || mode == "lite-pixfix" || mode == "lite-rg";
        options.pixelFix = mode == "lite-pixfix";
        options.profile = mode == "full" || mode == "full-rg" ? fsr411::Profile::ExactFast
            : mode == "full-exact" ? fsr411::Profile::Exact
            : mode == "full-lossy" ? fsr411::Profile::Lossy : fsr411::Profile::Int8Lite;
        // Apple GPU family 10 (M5) has INT8 tensor instructions. M1 to M4 run the same model through the port's
        // simdgroup kernels. Never Auto: it can fall through to the scalar kernels, far too slow for play.
        options.backend = [q.device supportsFamily:static_cast<MTLGPUFamily>(1010)]
            ? fsr411::Backend::Native : fsr411::Backend::Simd;
    }
};

// lite: FSR 4.1.2 INT8 Lite. lite-pixfix: the same with the port's pixelization fix. full: the FSR 4.1.1 model
// with fast pre and post math. full-exact: the same with exact math. full-lossy: the 4.1.1 model run on fewer frames.
// lite-rg and full-rg: the Lite and the full model on the port's reduced grid, which its v4.7 release brought.
const char *requested_mode() {
    const char *mode = getenv("WINMAC_FSR4_MODE");
    if (!mode || !*mode) return "lite";
    for (const char *known : {"lite", "lite-pixfix", "full", "full-exact", "full-lossy",
#if WINMAC_FSR4_GRAPH_V5
                              "lite-rg", "full-rg",
#endif
                              })
        if (!strcmp(mode, known)) return known;
    return nullptr;
}

std::mutex gate;
std::unique_ptr<State> active;
std::atomic<bool> gpuFailed{false};

int skip(const char *reason) {
    if (active) active->view.invalidate();
    static std::string last;
    static unsigned warnings = 0;
    if (warnings < 8 && last != reason) {
        fprintf(stderr, "winmac_fsr4: fallback (%s)\n", reason);
        last = reason;
        ++warnings;
    }
    return 0;
}

Fsr4InputSurface surface(id<MTLTexture> tex) {
    return {uint32_t(tex.width), uint32_t(tex.height), 0, 0};
}

bool readable(id<MTLTexture> t) {
    return t && !t.framebufferOnly && (!t.usage || (t.usage & MTLTextureUsageShaderRead));
}

int encode(id<MTLCommandBuffer> cb, const WinMacFSR4Frame &f) {
    if (gpuFailed.load()) return skip("GPU command failed");
    if (!f.owner || !cb || cb.status != MTLCommandBufferStatusNotEnqueued ||
        !cb.retainedReferences || (f.fence && f.fence.device != cb.device))
        return skip("invalid stream, fence or command buffer");
    if (!readable(f.color) || !readable(f.depth) || !readable(f.motion) ||
        (f.exposure && !readable(f.exposure)) || f.output == f.color ||
        f.output == f.depth || f.output == f.motion || f.output == f.exposure ||
        f.output.pixelFormat != MTLPixelFormatRGBA16Float || f.output.framebufferOnly ||
        (f.output.usage && !(f.output.usage & MTLTextureUsageShaderWrite)))
        return skip("incompatible input or output textures");
    // The graph reads floating-point views. In particular packed R32Uint
    // scene color must already have been reinterpreted as RGB9E5Float.
    switch (f.color.pixelFormat) {
        case MTLPixelFormatRGBA16Float: case MTLPixelFormatRGBA32Float:
        case MTLPixelFormatRGB9E5Float: case MTLPixelFormatRG11B10Float:
        case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatBGRA8Unorm:
        case MTLPixelFormatRGBA8Unorm_sRGB: case MTLPixelFormatBGRA8Unorm_sRGB:
            break;
        default: return skip("unsupported scene color format");
    }
    switch (f.depth.pixelFormat) {
        case MTLPixelFormatDepth32Float: case MTLPixelFormatDepth32Float_Stencil8:
        case MTLPixelFormatDepth16Unorm: case MTLPixelFormatR32Float:
        case MTLPixelFormatR16Float: case MTLPixelFormatR16Unorm:
            break;
        default: return skip("unsupported depth format");
    }
    switch (f.motion.pixelFormat) {
        case MTLPixelFormatRG16Float: case MTLPixelFormatRG32Float:
        case MTLPixelFormatRG16Snorm: case MTLPixelFormatRGBA16Float:
        case MTLPixelFormatRGBA32Float:
            break;
        default: return skip("unsupported signed motion format");
    }
    if (f.exposure && (f.autoExposure || f.exposure.width != 1 || f.exposure.height != 1 ||
        (f.exposure.pixelFormat != MTLPixelFormatR16Float && f.exposure.pixelFormat != MTLPixelFormatR32Float)))
        return skip("incompatible exposure");
    if (!f.inWidth || !f.inHeight || f.outWidth < f.inWidth || f.outHeight < f.inHeight ||
        f.outWidth != f.output.width || f.outHeight != f.output.height ||
        !f.mvScaleX || !f.mvScaleY)
        return skip("invalid resolution or motion scale");
    if (!active || active->queue != cb.commandQueue) {
        const char *root = getenv("WINMAC_FSR4_ROOT");
        if (!root || *root != '/') return skip("set WINMAC_FSR4_ROOT to the native runtime folder");
        const char *model = requested_mode();
        if (!model) return skip("unknown WINMAC_FSR4_MODE (lite-rg and full-rg need the port's v4.7 release:"
                                " sh tools/macos/fsr4/install.sh)");
        active = std::make_unique<State>(cb.commandQueue, root, model);
    }

    auto &s = *active;
    if (s.owner != f.owner) {
        s.view.invalidate();
        s.owner = f.owner;
    }
    if (s.options.backend == fsr411::Backend::Simd && !s.encoded && s.failures >= 3 && ++s.waited % 300)
        return skip("setup failed, trying again now and then");
    fsr411::Frame frame;
    frame.color = f.color;
    frame.depth = f.depth;
    frame.motion = f.motion;
    frame.output = f.output;
    frame.exposure = f.exposure;
    frame.fence = f.fence;
    Fsr4InputDesc &i = frame.input;
    i.geometry.color = surface(f.color);
    i.geometry.depth = surface(f.depth);
    i.geometry.motion = surface(f.motion);
    i.geometry.output = surface(f.output);
    i.geometry.maxInputWidth = i.geometry.color.width;
    i.geometry.maxInputHeight = i.geometry.color.height;
    i.rw = f.inWidth;
    i.rh = f.inHeight;
    i.uw = f.outWidth;
    i.uh = f.outHeight;
    i.jitterX = f.jitterX;
    i.jitterY = f.jitterY;
    i.mvScaleX = f.mvScaleX;
    i.mvScaleY = f.mvScaleY;
    i.preExposure = f.preExposure;
    i.reset = f.reset;
    i.depthReversed = f.depthReversed;
    i.jitteredMV = f.jitteredMV;
    i.outputResMV = f.outputResMV;
    i.autoExposure = f.autoExposure;
    i.hasExposureTexture = f.exposure != nil;
    i.inputContentProperties = i.rw != f.color.width || i.rh != f.color.height;

    std::string error;
    if (!s.runtime.encode(cb, s.view, frame, s.options, error)) {
        ++s.failures;
        return skip(error.c_str());
    }
    s.encoded = true;
    static std::string last;
    if (last != s.view.variantKey) {
        last = s.view.variantKey;
#if WINMAC_FSR4_WIDE
        fprintf(stderr, "winmac_fsr4: encoded %s (%s) inline=%d wide=%d tensor=%d tuned=%u features=%x rg=%d\n",
                last.c_str(), s.view.backendLabel.c_str(), (int)s.view.inlineTileColor, (int)s.view.widePost,
                (int)s.view.preTensorProjection, s.view.mppFastPasses, s.view.mppFeatures, s.view.rgActive);
#elif WINMAC_FSR4_GRAPH_V5
        fprintf(stderr, "winmac_fsr4: encoded %s (%s) tuned=%u features=%x rg=%d\n",
                last.c_str(), s.view.backendLabel.c_str(), s.view.mppFastPasses, s.view.mppFeatures, s.view.rgActive);
#else
        fprintf(stderr, "winmac_fsr4: encoded %s (%s)\n", last.c_str(), s.view.backendLabel.c_str());
#endif
    }
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        if (done.status == MTLCommandBufferStatusError && !gpuFailed.exchange(true))
            fprintf(stderr, "winmac_fsr4: disabling after GPU error %s\n", done.error.localizedDescription.UTF8String);
    }];
    return 1;
}
} // namespace

void winmac_fsr4_invalidate(void) {
    std::lock_guard<std::mutex> lock(gate);
    if (active) active->view.invalidate();
}

int winmac_fsr4_encode_frame(id<MTLCommandBuffer> cb, const WinMacFSR4Frame *f) {
    std::lock_guard<std::mutex> lock(gate);
    const char *mode = getenv("WINMAC_FSR4");
    if (!mode || !strcmp(mode, "0") || !*mode) {
        if (active) active->view.invalidate();
        return 0;
    }
    if (!f) return skip("missing frame");
    if (strcmp(mode, "1") && strcmp(mode, "412")) return skip("unknown WINMAC_FSR4 mode");
    @try {
        try {
            return encode(cb, *f);
        } catch (const std::exception &e) {
            return skip(e.what());
        }
    } @catch (NSException *exception) {
        return skip(exception.reason.UTF8String);
    }
}

int winmac_fsr4_encode(id<MTLCommandBuffer> cb, id<MTLFXTemporalScaler> scaler, uint64_t flags) {
    if (!scaler) return winmac_fsr4_encode_frame(cb, nullptr);
    if (scaler.reactiveMaskTexture) {
        std::lock_guard<std::mutex> lock(gate);
        return skip("reactive mask requires the original scaler");
    }
    WinMacFSR4Frame f = {};
    f.owner = (__bridge const void *)scaler;
    f.color = scaler.colorTexture;
    f.depth = scaler.depthTexture;
    f.motion = scaler.motionTexture;
    f.output = scaler.outputTexture;
    // The MetalFX path can substitute a unit texture to avoid black frames
    // from non-finite highlights. Keep that workaround local to MetalFX.
    // FidelityFX enable-auto-exposure is a context flag, even when the
    // fallback has already been configured with that dummy texture.
    f.exposure = (flags & 0x20u) ? nil : scaler.exposureTexture;
    f.fence = scaler.fence;
    f.inWidth = (uint32_t)scaler.inputContentWidth;
    f.inHeight = (uint32_t)scaler.inputContentHeight;
    f.outWidth = (uint32_t)scaler.outputWidth;
    f.outHeight = (uint32_t)scaler.outputHeight;
    f.jitterX = scaler.jitterOffsetX;
    f.jitterY = scaler.jitterOffsetY;
    f.mvScaleX = scaler.motionVectorScaleX;
    f.mvScaleY = scaler.motionVectorScaleY;
    f.preExposure = scaler.preExposure;
    f.reset = scaler.reset;
    // macOS 27.2 names the private scaler's getter depthReversed while the header still says
    // isDepthReversed: ask before reading, and fall back to the bridge's own flag bit (8).
    if ([scaler respondsToSelector:@selector(isDepthReversed)])
        f.depthReversed = scaler.depthReversed;
    else if ([scaler respondsToSelector:@selector(depthReversed)])
        f.depthReversed = ((BOOL (*)(id, SEL))objc_msgSend)(scaler, @selector(depthReversed));
    else
        f.depthReversed = !!(flags & 8);
    f.outputResMV = !!(flags & 2);
    f.jitteredMV = !!(flags & 4);
    f.autoExposure = f.exposure == nil;
    return winmac_fsr4_encode_frame(cb, &f);
}
