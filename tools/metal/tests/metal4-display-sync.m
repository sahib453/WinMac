// Run on macOS 26 with clang -fobjc-arc -mmacosx-version-min=26.0
// -framework Foundation -framework Metal. Measured on M4 Pro only.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
typedef uint64_t u64;
static id<MTLSharedEvent> mtl4_xev;
static u64 mtl4_xval;
#include "../../metal/bridge/mtl4-display-sync.h"

int main(void) {
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        assert(device);
        for (int split = 0; split <= 1; ++split) {
            id<MTL4CommandQueue> render = [device newMTL4CommandQueue];
            id<MTL4CommandQueue> display = [device newMTL4CommandQueue];
            id<MTLSharedEvent> gate = [device newSharedEvent];
            id<MTLSharedEvent> finished = [device newSharedEvent];
            mtl4_xev = [device newSharedEvent];
            mtl4_display_event = split ? [device newSharedEvent] : nil;
            u64 pending = 0;
            for (u64 frame = 1; frame <= 32; ++frame) {
                u64 handoff = ++mtl4_xval;
                [render signalEvent:mtl4_xev value:handoff];
                [display waitForEvent:mtl4_xev value:handoff];
                // Delay display while a subsequent render submission signals.
                [display waitForEvent:gate value:frame];
                mtl4_signal_display(display, &pending);
                u64 later = ++mtl4_xval;
                [render signalEvent:mtl4_xev value:later];
                assert([mtl4_xev waitUntilSignaledValue:later timeoutMS:1000]);
                mtl4_wait_display(render, &pending);
                assert(!pending);
                [render signalEvent:finished value:frame];
                BOOL early = [finished waitUntilSignaledValue:frame timeoutMS:20];
                gate.signaledValue = frame;
                assert(early == !split);
                assert([finished waitUntilSignaledValue:frame timeoutMS:1000]);
            }
            printf("%s timeline: 32 ordering checks passed\n", split ? "separate" : "shared");
        }
    }
}
