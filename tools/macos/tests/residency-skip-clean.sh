#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
source="$root/tools/macos/metal-bridge.sh"
work=$(mktemp -d "${TMPDIR:-/tmp}/winmac-residency.XXXXXX")
trap 'rm -f "$work/check"; rmdir "$work"' EXIT
{
    cat <<'OBJC'
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <unistd.h>
typedef uint64_t u64;
static dispatch_semaphore_t paused, resume;
static _Atomic int suspend_commit;
static void test_commit(id<MTLResidencySet> set) {
    if (atomic_exchange(&suspend_commit,0)) {
        dispatch_semaphore_signal(paused);
        assert(!dispatch_semaphore_wait(resume,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
    }
    [set commit];
}
OBJC
    sed -n '/^static id<MTLResidencySet> residency;/,/^static int residency_dirty;/p
        /^static u64 now_ns(void)$/,/^}/p
        /^static double tl_now(void)$/,/^}/p
        /^static _Atomic u64 rs_ns/,/^}/p' "$source"
    sed -n '/^static os_unfair_lock pend_lock/,/^static void make_resident(id<MTLAllocation> allocation)$/p
        /^static void make_resident(id<MTLAllocation> allocation)$/,/^}/ { /^static void make_resident(id<MTLAllocation> allocation)$/!p; }' "$source" | sed 's/\[residency commit\];/test_commit(residency);/g'
    cat <<'OBJC'
static void check_snapshot(id<MTLBuffer> first,id<MTLBuffer> second) {
    make_resident(first);
    unresident(first);
    flush_residency(0);
    assert(residency.allocationCount==0);
    paused=dispatch_semaphore_create(0);
    resume=dispatch_semaphore_create(0);
    atomic_store(&suspend_commit,1);
    make_resident(first);
    dispatch_group_t group=dispatch_group_create();
    dispatch_group_async(group,dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        @autoreleasepool { flush_residency(3); }
    });
    assert(!dispatch_semaphore_wait(paused,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
    if (schedule_residency()) assert(atomic_load(&res_applied)!=atomic_load(&res_revision));
    make_resident(second);
    dispatch_semaphore_signal(resume);
    assert(!dispatch_group_wait(group,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
    assert(residency.allocationCount==1);
    if (schedule_residency()) assert(atomic_load(&res_applied)!=atomic_load(&res_revision));
    flush_residency(2);
    assert([residency containsAllocation:first] && [residency containsAllocation:second]);
    os_unfair_lock_lock(&residency_lock);
    remove_mfx_allocation(second);
    os_unfair_lock_unlock(&residency_lock);
    if (schedule_residency()) {
        assert(atomic_load(&res_applied)!=atomic_load(&res_revision));
        flush_residency(0);
        assert([residency containsAllocation:first] && ![residency containsAllocation:second]);
        assert(atomic_load(&res_applied)==atomic_load(&res_revision));
    }
    unresident(first);
    flush_residency(0);
    assert(residency.allocationCount==0 && atomic_load(&res_applied)==atomic_load(&res_revision));
}
int main(void) {
    @autoreleasepool {
        id<MTLDevice> gpu=MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> queue=[gpu newCommandQueue];
        residency=[gpu newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
        assert(queue && residency);
        [residency requestResidency];
        if (!detach_on()) [queue addResidencySet:residency];
        id<MTLBuffer> first=[gpu newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        id<MTLBuffer> second=[gpu newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        assert(first && second);
        assert(schedule_residency()==(atoi(getenv("WINMAC_METAL_RESIDENCY_SKIP_CLEAN")) && detach_on() && res_queue_on()));
        if (res_queue_on()) check_snapshot(first,second);
        make_resident(first);
        flush_residency(2);
        dispatch_group_t group=dispatch_group_create();
        dispatch_semaphore_t held=dispatch_semaphore_create(0);
        for (int index=0;index<540;index++) @autoreleasepool {
            int busy=index>=500, change=!busy && index%10==0;
            if (change) {
                if ((index/10)%2) unresident(second);
                else make_resident(second);
            }
            id<MTLCommandBuffer> commands=[queue commandBuffer];
            id<MTLBlitCommandEncoder> blit=[commands blitCommandEncoder];
            [blit fillBuffer:first range:NSMakeRange(0,4096) value:(uint8_t)index];
            [blit endEncoding];
            if (busy) {
                dispatch_group_async(group,dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
                    os_unfair_lock_lock(&residency_lock);
                    dispatch_semaphore_signal(held);
                    usleep(1000);
                    os_unfair_lock_unlock(&residency_lock);
                });
                assert(!dispatch_semaphore_wait(held,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
            }
            u64 start=now_ns();
            flush_residency(2);
            u64 drained=now_ns();
            [commands commit];
            u64 committed=now_ns();
            [commands waitUntilCompleted];
            if (busy) assert(!dispatch_group_wait(group,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
            assert(commands.status==MTLCommandBufferStatusCompleted);
            assert(((uint8_t *)first.contents)[4095]==(uint8_t)index);
            assert([residency containsAllocation:first]);
            assert([residency containsAllocation:second]==(!busy && (index/10)%2==0));
            printf("gate=%d kind=%s flush_ns=%llu commit_ns=%llu total_ns=%llu\n",
                schedule_residency(),busy?"held":change?"change":"clean",drained-start,committed-drained,committed-start);
        }
        unresident(first);
        flush_residency(2);
        assert(!residency.allocationCount);
    }
}
OBJC
} | clang -arch x86_64 -O2 -fobjc-arc -framework Foundation -framework Metal -x objective-c - -o "$work/check"
export WINMAC_METAL_ASYNC_RESIDENCY=0 WINMAC_METAL_RESIDENCY_QUEUE=1 WINMAC_METAL_RESIDENCY_DETACH=1
WINMAC_METAL_RESIDENCY_QUEUE=0 WINMAC_METAL_RESIDENCY_SKIP_CLEAN=1 "$work/check" >/dev/null
WINMAC_METAL_RESIDENCY_DETACH=0 WINMAC_METAL_RESIDENCY_SKIP_CLEAN=1 "$work/check" >/dev/null
for gate in 0 1 1 0 0 1 1 0; do WINMAC_METAL_RESIDENCY_SKIP_CLEAN="$gate" "$work/check"; done
