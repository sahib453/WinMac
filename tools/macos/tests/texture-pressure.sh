#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
compare=0
if [[ ${1:-} == --early ]]; then
    compare=1
    shift
fi
rounds=${1-10}
if [[ $# -gt 1 || ! "$rounds" =~ ^[1-9][0-9]{0,3}$ ]]; then
    echo 'Usage: texture-pressure.sh [--early] [rounds from 1 to 9999]' >&2
    exit 2
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/winmac-textures.XXXXXX")
trap 'rm -rf "$work"' EXIT
{
    sed -n '/^#import <AppKit\/AppKit.h>/,/^OBJC$/ { /^OBJC$/!p; }' tools/macos/metal-bridge.sh
    cat <<'OBJC'
#include <assert.h>

int main(int argc, char **argv)
{
    @autoreleasepool {
        assert(argc == 3);
        unsigned rounds = atoi(argv[1]);
        int compare = atoi(argv[2]);
        assert(early_residency() == atoi(getenv("WINMAC_METAL_RESIDENCY_EARLY")));
        enum { slots = 8192, bytes = 65536, maximum = 257 };
        const unsigned sizes[] = {0, 1, 4, 16, 64, 127, 128, 129, 257};
        device = MTLCreateSystemDefaultDevice();
        queue = [device newCommandQueue];
        residency = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
        assert(device && queue && residency && res_queue_on() && detach_on());
        [residency requestResidency];
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint
            width:128 height:128 mipmapped:NO];
        desc.storageMode = MTLStorageModePrivate;
        NSMutableArray<id<MTLTexture>> *pool = [NSMutableArray arrayWithCapacity:slots];
        id<MTLBuffer> upload = [device newBufferWithLength:bytes*(maximum+1) options:MTLResourceStorageModeShared];
        id<MTLBuffer> readback = [device newBufferWithLength:upload.length options:MTLResourceStorageModeShared];
        assert(upload && readback);
        for (unsigned index = 0; index < slots; index++) {
            id<MTLTexture> texture = [device newTextureWithDescriptor:desc];
            assert(texture);
            [pool addObject:texture];
            make_resident(texture);
        }
        flush_residency(2);
        assert(residency.allocationCount == slots);
        unsigned cursor = 0;
        for (unsigned pass = 0; pass < rounds+2; pass++) {
            for (unsigned kind = 0; kind < sizeof(sizes)/sizeof(sizes[0]); kind++) @autoreleasepool {
                unsigned count = sizes[kind];
                size_t length = bytes*(count+1);
                u64 start = now_ns();
                for (unsigned index = 0; index < count; index++) {
                    unsigned slot = (cursor+index)%slots;
                    unresident(pool[slot]);
                    id<MTLTexture> texture = [device newTextureWithDescriptor:desc];
                    assert(texture);
                    pool[slot] = texture;
                    make_resident(texture);
                }
                u64 allocated = now_ns();
                if (!compare) flush_residency(2);
                u64 flushed = now_ns(), asked = allocated;
                if (!compare) assert(residency.allocationCount == slots);
                uint32_t *words = upload.contents;
                for (unsigned index = 0; index <= count; index++) {
                    if (!compare) assert([residency containsAllocation:pool[(cursor+index)%slots]]);
                    for (unsigned pixel = 0; pixel < bytes/4; pixel++)
                        words[index*(bytes/4)+pixel] = (pass*9+kind)*0x9e3779b9u ^ (index<<16) ^ pixel;
                }
                memset(readback.contents, 255, length);
                if (compare) {
                    if (pass%3 == 0) usleep(1000);
                    if (pass%3 == 1) usleep(3000);
                    asked = now_ns();
                    flush_residency(2);
                    flushed = now_ns();
                    assert(residency.allocationCount == slots);
                    for (unsigned index = 0; index <= count; index++)
                        assert([residency containsAllocation:pool[(cursor+index)%slots]]);
                }
                id<MTLCommandBuffer> commands = [queue commandBuffer];
                id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
                assert(commands && blit);
                for (unsigned index = 0; index <= count; index++) {
                    [blit copyFromBuffer:upload sourceOffset:index*bytes sourceBytesPerRow:512 sourceBytesPerImage:bytes
                        sourceSize:MTLSizeMake(128,128,1) toTexture:pool[(cursor+index)%slots]
                        destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
                }
                for (unsigned index = 0; index <= count; index++) {
                    [blit copyFromTexture:pool[(cursor+index)%slots] sourceSlice:0 sourceLevel:0
                        sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(128,128,1) toBuffer:readback
                        destinationOffset:index*bytes destinationBytesPerRow:512 destinationBytesPerImage:bytes];
                }
                [blit endEncoding];
                u64 submit = now_ns();
                [commands commit];
                u64 sent = now_ns();
                [commands waitUntilCompleted];
                u64 done = now_ns();
                assert(commands.status == MTLCommandBufferStatusCompleted);
                assert(!memcmp(upload.contents, readback.contents, length));
                if (pass >= 2)
                    printf("%u %u %llu %llu %llu %llu %llu\n", pass-2, count, allocated-start,
                           flushed-asked, sent-submit, done-start, (u64)device.currentAllocatedSize);
                cursor = (cursor+count)%slots;
            }
        }
        for (id<MTLTexture> texture in pool) {
            assert([residency containsAllocation:texture]);
            unresident(texture);
        }
        flush_residency(2);
        assert(residency.allocationCount == 0);
    }
    return 0;
}
OBJC
} | /usr/bin/clang -arch x86_64 -mmacosx-version-min=15.0 -O2 -fobjc-arc -x objective-c - \
    -iquote tools/metal/frame-replay -iquote tools/metal/bridge \
    -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -o "$work/check"
export WINMAC_METAL_RESIDENCY_QUEUE=1 WINMAC_METAL_RESIDENCY_DETACH=1
unset WINMAC_METAL_CPU_TIMES WINMAC_PACE_32 WINMAC_METAL_RESIDENCY_KEEP WINMAC_METAL_HITCH_MS
export WINMAC_METAL_RESIDENCY_EARLY=0
if (( compare )); then
    export WINMAC_METAL_ASYNC_RESIDENCY=1
    for mode in fixed early early fixed; do
        enabled=0
        if [[ $mode == early ]]; then enabled=1; fi
        WINMAC_METAL_RESIDENCY_EARLY=$enabled "$work/check" "$rounds" 1 >>"$work/$mode"
    done
else
    WINMAC_METAL_ASYNC_RESIDENCY=0 "$work/check" "$rounds" 0 >"$work/sync"
    WINMAC_METAL_ASYNC_RESIDENCY=1 "$work/check" "$rounds" 0 >"$work/background"
fi
python3 - "$work" "$rounds" "$compare" <<'PY'
import json
import runpy
import sys
from pathlib import Path

distribution = runpy.run_path("tools/macos/frame-pace.py")["distribution"]
sizes = (0, 1, 4, 16, 64, 127, 128, 129, 257)
fields = ("replace_us", "flush_us", "submit_us", "end_to_end_us", "allocated_mib")
rounds = int(sys.argv[2])
report = {}
compare = int(sys.argv[3])
for mode in (("fixed", "early") if compare else ("sync", "background")):
    rows = (Path(sys.argv[1]) / mode).read_text().splitlines()
    if len(rows) != rounds * len(sizes) * (2 if compare else 1):
        raise ValueError(f"Incomplete {mode} run")
    groups = {size: [] for size in sizes}
    for index, line in enumerate(rows):
        iteration, count, *values = map(int, line.split())
        expected, position = divmod(index, len(sizes))
        if (iteration, count) != (expected % rounds, sizes[position]) or len(values) != len(fields):
            raise ValueError(f"Invalid {mode} sample {index}")
        groups[count].append(values)
    report[mode] = {}
    if compare:
        groups["replacements"] = [row for size in sizes if size for row in groups[size]]
    for count, samples in groups.items():
        report[mode][count] = {
            field: distribution(row[column] / (1048576 if field == "allocated_mib" else 1000)
                                for row in samples)
            for column, field in enumerate(fields)
        }
print(json.dumps(report, indent=2))
PY
