#import <Metal/Metal.h>
#include <assert.h>
#include <stdatomic.h>

typedef uint64_t u64;
typedef int NTSTATUS;
static int family;
static int winmac_family(id gpu) { return family; }
static id<MTLDevice> device;
static MTLTextureUsage seen;
static _Atomic long long placed_heaps, placed_heap_bytes;
static void make_resident(id obj) { abort(); }
static u64 hand_out(id obj) { abort(); }
#define OBJ(handle) ((__bridge id)(void *)(uintptr_t)(handle))

@interface Probe : NSObject
@end
@implementation Probe
- (MTLSizeAndAlign)heapTextureSizeAndAlignWithDescriptor:(MTLTextureDescriptor *)d
{
    seen = d.usage;
    return (MTLSizeAndAlign){256, 256};
}
@end
