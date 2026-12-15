#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/winmac-trace.XXXXXX")
trap 'rm -rf "$work"' EXIT
{
    sed -n '/^#import <AppKit\/AppKit.h>/,/^OBJC$/ { /^OBJC$/!p; }' tools/macos/metal-bridge.sh
    cat <<'TEST'
#include <assert.h>
int main(int argc, char **argv)
{
    @autoreleasepool {
        assert(argc == 2);
        for (u64 frame = 1; frame <= 8; frame++) cap_note(frame, frame % 2 ? 0 : 100);
        if (!strcmp(argv[1], "automatic")) {
            assert(atomic_load(&cap_state) == 1);
            return 0;
        }
        if (!strcmp(argv[1], "invalid")) {
            assert(!requested_trace() && atomic_load(&cap_state) == 3);
            return 0;
        }
        assert(!atomic_load(&cap_state));
        device = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> queue = [device newCommandQueue];
        assert(queue);
        trace_after_present(8, NO);
        assert(!atomic_load(&cap_state));
        trace_after_present(9, NO);
        if (!strcmp(argv[1], "blocked")) {
            assert(atomic_load(&cap_state) == 3);
            return 0;
        }
        assert(atomic_load(&cap_state) == 2 && cap_from == 9);
        for (u64 frame = 10; frame <= 11; frame++) {
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            id<MTLBuffer> buffer = [device newBufferWithLength:256 options:MTLResourceStorageModeShared];
            id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
            [blit fillBuffer:buffer range:NSMakeRange(0, 256) value:(uint8_t)frame];
            [blit endEncoding];
            [commands commit];
            [commands waitUntilCompleted];
            assert(commands.status == MTLCommandBufferStatusCompleted);
            trace_after_present(frame, NO);
            assert(atomic_load(&cap_state) == (frame == 10 ? 2 : 3));
        }
        trace_after_present(9, NO);
        assert(atomic_load(&cap_state) == 3);
    }
    return 0;
}
TEST
} | /usr/bin/clang -arch x86_64 -mmacosx-version-min=15.0 -fobjc-arc -x objective-c - \
    -iquote tools/metal/frame-replay -framework Metal -framework MetalFX \
    -framework QuartzCore -framework Foundation -framework AppKit -o "$work/test"
export WINMAC_METAL_CAPTURE="$work" MTL_CAPTURE_ENABLED=1
unset WINMAC_TRACE_AT
"$work/test" automatic
for value in 0 1 -1 10x 18446744073709551616; do
    WINMAC_TRACE_AT="$value" "$work/test" invalid
done
export WINMAC_TRACE_AT=10
"$work/test" capture
test -d "$work/burst-10.gputrace"
"$work/test" blocked
WINMAC_METAL_CAPTURE="$PWD" "$work/test" blocked
echo 'Scheduled trace checks passed'
