#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/heap-layout.XXXXXX")
trap 'rm -f "$work/check"; rmdir "$work"' EXIT
{
    cat <<'OBJC'
#import <Metal/Metal.h>
#include <assert.h>
#include <pthread.h>
typedef uint64_t u64;
static _Thread_local unsigned calls;
static _Thread_local int failure;
@interface LayoutProbe : NSObject
@end
@implementation LayoutProbe
- (MTLSizeAndAlign)heapTextureSizeAndAlignWithDescriptor:(MTLTextureDescriptor *)descriptor {
    calls++;
    return (MTLSizeAndAlign){failure == 1 ? 0 : calls*4096, failure == 2 ? 0 : calls*256};
}
@end
static LayoutProbe *device;
OBJC
    sed -n '/^struct texture_args /p; /^static MTLSizeAndAlign heap_texture_layout(/,/^}/p' "$root/tools/macos/metal-bridge.sh"
    cat <<'OBJC'
static void *check(void *context) {
    @autoreleasepool {
        MTLTextureDescriptor *descriptor = [MTLTextureDescriptor new];
        struct texture_args args = {.width=128, .height=128, .storage=MTLStorageModePrivate};
        MTLSizeAndAlign first = heap_texture_layout(descriptor, &args);
        assert(calls == 1);
        args.ok = 1;
        args.handle = 42;
        args.resource_id = 54;
        MTLSizeAndAlign second = heap_texture_layout(descriptor, &args);
        if (!context) {
            assert(calls == 2);
            return NULL;
        }
        assert(calls == 1 && first.size == second.size && first.align == second.align);
        for (size_t offset=0; offset<__builtin_offsetof(struct texture_args, ok); offset+=sizeof(u64)) {
            unsigned prior = calls;
            ((unsigned char *)&args)[offset] ^= 1;
            MTLSizeAndAlign changed = heap_texture_layout(descriptor, &args);
            MTLSizeAndAlign repeated = heap_texture_layout(descriptor, &args);
            assert(calls == prior+1 && changed.size == repeated.size && changed.align == repeated.align);
        }
        unsigned prior = calls;
        args.usage = MTLTextureUsageRenderTarget;
        heap_texture_layout(descriptor, &args);
        heap_texture_layout(descriptor, &args);
        assert(calls == prior+2);
        args.usage = MTLTextureUsageShaderRead;
        for (int kind=1; kind<=2; kind++) {
            args.width++;
            prior = calls;
            failure = kind;
            heap_texture_layout(descriptor, &args);
            failure = 0;
            MTLSizeAndAlign retried = heap_texture_layout(descriptor, &args);
            assert(calls == prior+2 && retried.size && retried.align);
        }
    }
    return NULL;
}
int main(int argc, char **argv) {
    device = [LayoutProbe new];
    if (argc == 1) return check(NULL) != NULL;
    pthread_t threads[4];
    for (unsigned slot=0; slot<4; slot++) assert(!pthread_create(&threads[slot], NULL, check, argv));
    for (unsigned slot=0; slot<4; slot++) assert(!pthread_join(threads[slot], NULL));
    puts("Heap layout checks passed");
}
OBJC
} | clang -arch x86_64 -O2 -fobjc-arc -framework Metal -framework Foundation -x objective-c - -o "$work/check"
unset WINMAC_METAL_TEX_LAYOUT_CACHE
"$work/check"
WINMAC_METAL_TEX_LAYOUT_CACHE=0 "$work/check"
WINMAC_METAL_TEX_LAYOUT_CACHE=1 "$work/check" enabled
