#pragma once
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <objc/message.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// All textures use origin (0,0). Color is linear, motion is previous minus
// current in pixels after scaling, jitter in input pixels. Output is RGBA16F.
// The caller owns a retained, uncommitted command buffer on one serial queue.
// owner is a stable identity for one temporal stream, never dereferenced.
typedef struct WinMacFSR4Frame {
    const void *owner;
    __unsafe_unretained id<MTLTexture> color, depth, motion, output, exposure;
    __unsafe_unretained id<MTLFence> fence;
    uint32_t inWidth, inHeight, outWidth, outHeight;
    float jitterX, jitterY, mvScaleX, mvScaleY, preExposure;
    int reset, depthReversed, jitteredMV, outputResMV, autoExposure;
} WinMacFSR4Frame;

// Returns 1 for an encoded neural frame, 0 to run the unchanged fallback.
// Neither entry commits the buffer. Call invalidate on a skipped frame.
int winmac_fsr4_encode_frame(id<MTLCommandBuffer> cb, const WinMacFSR4Frame *frame);
int winmac_fsr4_encode(id<MTLCommandBuffer> cb, id<MTLFXTemporalScaler> scaler, uint64_t flags);
void winmac_fsr4_invalidate(void);

#ifdef __cplusplus
}
#endif
