// Requests for a frame capture, a replay or a motion window.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

#include "frame-capture.h"
#include "compute-capture.h"

static u64 capture_frame_number(const char *name)
{
    const char *value = getenv(name);
    if (!value || !*value || value[strspn(value, "0123456789")]) return 0;
    u64 parsed = strtoull(value, NULL, 10);
    return parsed <= UINT32_MAX ? parsed : 0;
}

static BOOL replay_request(unsigned long long frame)
{
    static unsigned long long wanted;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        wanted = capture_frame_number("WINMAC_FRAME_AT");
    });
    return wanted && frame == wanted;
}

static _Atomic u64 motion_window;

static u64 motion_request(id<MTLTexture> depthTexture, id<MTLTexture> motionTexture)
{
    static dispatch_once_t once;
    static u64 wanted;
    static BOOL taken;
    dispatch_once(&once, ^{ wanted = capture_frame_number("WINMAC_COMPUTE_AT"); });
    if (!wanted || taken || atomic_load(&motion_window) != wanted) return 0;
    MTLPixelFormat depth = depthTexture.pixelFormat, motion = motionTexture.pixelFormat;
    if (depth != MTLPixelFormatR32Float && depth != MTLPixelFormatDepth32Float &&
        depth != MTLPixelFormatDepth32Float_Stencil8) return 0;
    if (motion != MTLPixelFormatRG16Float && motion != MTLPixelFormatRG32Float &&
        motion != MTLPixelFormatRGBA16Float) return 0;
    taken = YES;
    return wanted;
}
