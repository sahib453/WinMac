#import <Metal/Metal.h>
static int winmac_family(id<MTLDevice> gpu)
{
    if (!gpu) return 0;
    for (int family = 1010; family >= 1001; --family)
        if ([gpu supportsFamily:(MTLGPUFamily)family]) return family;
    return 0;
}
