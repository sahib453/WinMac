#!/bin/sh
# Test the bridge's shared buffer heap sizes in fresh processes (the setting is cached).
# Optional --time measures CPU calls on Metal, with no game or Wine. Tested on M2 Max only.
# Each batch adds 256 MiB in total. Compare individual commit times and sums per batch.
set -eu
case "${1-}" in
    ''|--time) ;;
    *) echo "usage: $0 [--time]" >&2; exit 2 ;;
esac
root=$(cd "$(dirname "$0")/../../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -f "$tmp/probe.m" "$tmp/probe"; rmdir "$tmp"' EXIT
{
cat <<'OBJC'
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/sysctl.h>
#include <time.h>

OBJC
sed -n '/^static NSUInteger buf_heap_bytes(void)$/,/^}/p' "$root/tools/macos/metal-bridge.sh"
cat <<'OBJC'
static BOOL normalPressure(void) {
    int level = 0;
    size_t len = sizeof(level);
    return sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &len, NULL, 0) == 0 &&
           len == sizeof(level) && level == 1;
}

static uint64_t now(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
}

static BOOL measure(id<MTLDevice> device, unsigned round, unsigned mib) {
    @autoreleasepool {
        if (!normalPressure()) return NO;
        NSError *error = nil;
        id<MTLResidencySet> set = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new]
                                                                 error:&error];
        if (!set) {
            NSLog(@"%@", error);
            return NO;
        }
        MTLHeapDescriptor *desc = [MTLHeapDescriptor new];
        desc.type = MTLHeapTypeAutomatic;
        desc.storageMode = MTLStorageModeShared;
        desc.cpuCacheMode = MTLCPUCacheModeDefaultCache;
        desc.hazardTrackingMode = MTLHazardTrackingModeUntracked;
        desc.size = (NSUInteger)mib << 20;
        // Keep each allocation alive through the final commit in this batch.
        NSMutableArray *buffers = [NSMutableArray array];
        [set requestResidency];
        for (unsigned i = 0; i < 256 / mib; ++i) {
            if (!normalPressure()) return NO;
            uint64_t start = now();
            id<MTLHeap> heap = [device newHeapWithDescriptor:desc];
            if (!heap || heap.size != desc.size) return NO;
            id<MTLBuffer> buffer = [heap newBufferWithLength:65536
                options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
            if (!buffer) return NO;
            [buffers addObject:buffer];
            [set addAllocation:heap];
            uint64_t added = now();
            [set commit];
            uint64_t committed = now();
            [set requestResidency];
            uint64_t end = now();
            if (!normalPressure() || set.allocationCount != i + 1 || set.allocatedSize < desc.size * (i + 1)) return NO;
            printf("%u,%u,%u,%.6f,%.6f,%.6f\n", round, mib, i, (added-start)/1e6,
                   (committed-added)/1e6, (end-committed)/1e6);
        }
        [set endResidency];
        [set removeAllAllocations];
        [set commit];
        return set.allocationCount == 0 && buffers.count == 256 / mib && normalPressure();
    }
}

int main(int argc, char **argv) {
    if (argc == 2) {
        NSUInteger expected = (NSUInteger)atoi(argv[1]) << 20;
        NSUInteger actual = buf_heap_bytes();
        if (actual == expected) return 0;
        fprintf(stderr, "Expected %lu bytes, got %lu\n", (unsigned long)expected, (unsigned long)actual);
        return 1;
    }
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device || !normalPressure()) return 1;
        fprintf(stderr, "GPU %s\n", device.name.UTF8String);
        // Balance all six orders to vary which heap size goes first.
        const unsigned order[][3] = {{32,64,256}, {64,256,32}, {256,32,64},
                                     {256,64,32}, {32,256,64}, {64,32,256}};
        puts("round,heap_mib,index,create_add_ms,commit_ms,request_ms");
        for (unsigned r = 0; r < 6; ++r) {
            for (unsigned k = 0; k < 3; ++k) {
                if (!measure(device, r, order[r][k])) {
                    fprintf(stderr, "Stopped at round %u heap %u MiB. Check pressure and allocation availability.\n",
                            r, order[r][k]);
                    return 1;
                }
            }
        }
    }
    return 0;
}
OBJC
} > "$tmp/probe.m"
/usr/bin/clang -fobjc-arc -O2 -Wall -Wextra -Werror -mmacosx-version-min=15.0 \
    -framework Foundation -framework Metal "$tmp/probe.m" -o "$tmp/probe"

env -u WINMAC_METAL_BUF_HEAP_MB "$tmp/probe" 256
WINMAC_METAL_BUF_HEAP_MB=0 "$tmp/probe" 256
WINMAC_METAL_BUF_HEAP_MB=16 "$tmp/probe" 32
WINMAC_METAL_BUF_HEAP_MB=32 "$tmp/probe" 32
WINMAC_METAL_BUF_HEAP_MB=64 "$tmp/probe" 64
WINMAC_METAL_BUF_HEAP_MB=512 "$tmp/probe" 256
echo "Buffer heap sizing passed" >&2
if [ "${1-}" = --time ]; then
    "$tmp/probe"
fi
