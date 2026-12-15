#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/completion-wake.XXXXXX")
trap 'rm -f "$work/check" "$work/wake.h"; rmdir "$work"' EXIT
awk '/^static pthread_mutex_t completion_lock =/ {copy=1} copy {print} /^static u64 await_completed\(/ {last=1} last && /^}/ {exit}' \
    "$root/tools/macos/metal-bridge.sh" > "$work/wake.h"
clang -arch x86_64 -O2 -fobjc-arc -framework Foundation -I"$work" -x objective-c - -o "$work/check" <<'OBJC'
#import <Foundation/Foundation.h>
#include <assert.h>
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <unistd.h>
typedef uint64_t u64;
static _Atomic u64 progress;
static _Atomic u64 *completion_word=&progress;
static u64 now_ns(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW); }
#include "wake.h"
static void *waiter(void *arg) {
    u64 serial=(uintptr_t)arg;
    u64 start=now_ns();
    assert(await_completed(serial,2000,start)>=serial);
    assert(now_ns()-start<2000000000ull);
    return NULL;
}
int main(void) {
    assert(completion_wake_enabled()==atoi(getenv("EXPECTED")));
    if (completion_wake_enabled()!=1) return 0;
    assert(await_completed(1,0,now_ns())==0);
    u64 start=now_ns();
    assert(await_completed(1,3,start)==0 && now_ns()-start>=3000000);
    for (unsigned round=0;round<100;round++) {
        u64 base=round*4;
        pthread_t threads[4];
        for (unsigned slot=0;slot<4;slot++)
            assert(!pthread_create(&threads[slot],NULL,waiter,(void *)(uintptr_t)(base+slot+1)));
        if (!(round%2)) {
            u64 limit=now_ns()+1000000000;
            while (atomic_load(&completion_waiters)<4 && now_ns()<limit) usleep(20);
            assert(atomic_load(&completion_waiters)==4);
            wake_completed();
        }
        for (unsigned slot=0;slot<4;slot++) {
            atomic_store(completion_word,base+slot+1);
            wake_completed();
            assert(!pthread_join(threads[slot],NULL));
        }
        assert(!atomic_load(&completion_waiters));
        assert(await_completed(base+4,0,now_ns())==base+4);
    }
    puts("Completion wake checks passed");
}
OBJC
unset WINMAC_METAL_COMPLETION_SPIN WINMAC_METAL_COMPLETION_EARLY WINMAC_METAL_COMPLETION_WAKE
EXPECTED=0 "$work/check"
WINMAC_METAL_COMPLETION_WAKE=1 EXPECTED=0 "$work/check"
WINMAC_METAL_COMPLETION_WAKE=1 WINMAC_METAL_COMPLETION_EARLY=0 WINMAC_METAL_COMPLETION_SPIN=1 EXPECTED=0 "$work/check"
WINMAC_METAL_COMPLETION_WAKE=0 WINMAC_METAL_COMPLETION_EARLY=0 EXPECTED=0 "$work/check"
WINMAC_METAL_COMPLETION_WAKE=1 WINMAC_METAL_COMPLETION_EARLY=1 EXPECTED=0 "$work/check"
WINMAC_METAL_COMPLETION_WAKE=2 WINMAC_METAL_COMPLETION_EARLY=0 EXPECTED=0 "$work/check"
WINMAC_METAL_COMPLETION_WAKE=1 WINMAC_METAL_COMPLETION_EARLY=0 EXPECTED=1 "$work/check"
