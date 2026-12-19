#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <assert.h>
#include <os/lock.h>
#include <stdatomic.h>
typedef uint64_t u64;
static os_unfair_lock gap_lock = OS_UNFAIR_LOCK_INIT;
static double gap_last_end;
static _Atomic u64 gap_busy_ns, gap_idle_ns, gap_big_ns, gap_big_n, gap_cbs, gap_late_ns;
static double tl_now(void) { return CACurrentMediaTime(); }
static u64 now_ns(void) { return (u64)(tl_now()*1e9); }
static int ct_on(void) { return getenv("WINMAC_METAL_CPU_TIMES") != NULL; }
#include "frame-pace.h"
@interface TestDrawable : NSObject
@property double presentedTime;
@end
@implementation TestDrawable
- (void)addPresentedHandler:(MTLDrawablePresentedHandler)handler { handler((id)self); }
@end
int main(void) {
    @autoreleasepool {
        id<MTLDevice> gpu = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> queue = [gpu newCommandQueue];
        id<MTLResidencySet> set = [gpu newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
        assert(queue && set);
        pace_residency(set);
        for (int index=0;index<8;index++) {
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            commit_timed(commands);
            [commands waitUntilCompleted];
            assert(commands.status == MTLCommandBufferStatusCompleted);
        }
        assert(atomic_load(&pace_pending)==0);
        if (!pace_on()) {
            assert(!atomic_load(&pace_cb.count) && !atomic_load(&pace_rc.count));
            return 0;
        }
        assert(atomic_load(&pace_cb.count)==8 && atomic_load(&pace_rc.count)==1);
        pace_note(&pace_release,200000);
        pace_note(&pace_release,300000);
        pace_frame(101,3,2000000,5000000,1);
        pace_frame(102,0,0,1000000,1);
        TestDrawable *drawable = [TestDrawable new];
        drawable.presentedTime = 1.050;
        pace_display((id)drawable,102,0);
        drawable.presentedTime = 1;
        pace_display((id)drawable,101,0);
        drawable.presentedTime = 1.025;
        pace_display((id)drawable,102,1);
        drawable.presentedTime = 0;
        pace_display((id)drawable,101,1);
    }
}
