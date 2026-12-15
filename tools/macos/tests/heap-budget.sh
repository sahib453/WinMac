#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/heap-budget.XXXXXX")
trap 'rm -f "$work/check"; rmdir "$work"' EXIT
{
    cat <<'OBJC'
#import <Foundation/Foundation.h>
#include <assert.h>
#include <stdatomic.h>
typedef uint64_t u64;
enum { mib=1<<20 };
static struct { u64 recommendedMaxWorkingSetSize,currentAllocatedSize; } device;
static u64 clock_value=1;
static u64 now_ns(void) { return clock_value; }
static NSUInteger heap_bytes=16*mib;
static NSUInteger tex_heap_bytes(void) { return heap_bytes; }
static int reuse_texture_heaps(void) { return !getenv("NO_REUSE"); }
OBJC
    sed -n '/^static double budget_gb(void)$/,/^static void prune_empty_tex_heaps(void)$/ { /^static void prune_empty_tex_heaps(void)$/!p; }' "$root/tools/macos/metal-bridge.sh"
    cat <<'OBJC'
int main(void) {
    assert(heap_limit(0,0,0)==UINT64_MAX);
    assert(heap_limit(0,0,1024ull*mib)==960ull*mib);
    assert(heap_limit(0.5,600ull*mib,1024ull*mib)==512ull*mib);
    assert(heap_limit(0.5,400ull*mib,1024ull*mib)==400ull*mib);
    unsigned tier=4;
    const unsigned room[]={384,383,128,127,64,63,95,96,159,160,447,448};
    const unsigned expected[]={4,2,2,1,1,0,0,1,1,2,2,4};
    for (unsigned index=0;index<sizeof(room)/sizeof(room[0]);index++) {
        tier=heap_tier((u64)room[index]*mib,tier);
        assert(tier==expected[index]);
    }
    device.recommendedMaxWorkingSetSize=2048ull*mib;
    device.currentAllocatedSize=256ull*mib;
    NSUInteger keep[3];
    keep_heaps(keep);
    assert(keep[0]==atoi(getenv("EXPECTED")) && keep[1]==1 && keep[2]==2);
    if (getenv("FIXED")) {
        atomic_store(&governor_target,device.currentAllocatedSize+32ull*mib);
        keep_heaps(keep);
        assert(keep[0]==2 && keep[1]==1 && keep[2]==2);
        return 0;
    }
    heap_bytes=64*mib;
    assert(heap_allowance(512ull*mib,0)==1);
    assert(heap_allowance(32ull*mib,0)==0);
    heap_bytes=16*mib;
    atomic_store(&governor_target,device.currentAllocatedSize+110ull*mib);
    keep_heaps(keep);
    assert(keep[0]==(atoi(getenv("EXPECTED")) ? 1 : 0) && keep[1]==1 && keep[2]==2);
    atomic_store(&governor_target,1);
    keep_heaps(keep);
    assert(!keep[0] && !keep[1] && !keep[2]);
    atomic_store(&governor_target,0);
    device.recommendedMaxWorkingSetSize=300ull*mib;
    keep_heaps(keep);
    assert(keep[0]==atoi(getenv("EXPECTED")));
    clock_value+=1000000000ull;
    keep_heaps(keep);
    assert(!keep[0] && keep[1]==1 && keep[2]==2);
}
OBJC
} | clang -arch x86_64 -O2 -fobjc-arc -framework Foundation -I"$root/tools/macos" -x objective-c - -o "$work/check"
unset WINMAC_METAL_KEEP_HEAPS WINMAC_METAL_BUDGET_GB
unset NO_REUSE FIXED WINMAC_METAL_ADAPTIVE_TEX_HEAPS
FIXED=1 EXPECTED=2 "$work/check"
export WINMAC_METAL_ADAPTIVE_TEX_HEAPS=1
NO_REUSE=1 FIXED=1 EXPECTED=2 "$work/check"
EXPECTED=4 "$work/check"
EXPECTED=1 WINMAC_METAL_KEEP_HEAPS=1,1,2 "$work/check"
EXPECTED=0 WINMAC_METAL_KEEP_HEAPS=0,1,2 "$work/check"
EXPECTED=2 WINMAC_METAL_BUDGET_GB=0.5 "$work/check"
echo "Heap budget checks passed"
