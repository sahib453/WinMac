#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
budget=0
if [[ ${1:-} == --budget ]]; then
    budget=1
    shift
fi
rounds=${1-10}
if [[ $# -gt 1 || ! $rounds =~ ^([1-9][0-9]{0,2}|1000)$ ]]; then
    echo 'Usage: heap-stream.sh [--budget] [rounds from 1 to 1000]' >&2
    exit 2
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/heap-stream.XXXXXX")
trap 'rm -f "$work/check"; rmdir "$work"' EXIT
{
    printf '%s\n' '#import <Metal/Metal.h>' '#include <assert.h>' '#include <stdatomic.h>' '#include <dlfcn.h>' 'typedef uint64_t u64;'
    sed -En '/^struct (init|memory|texture|release|submit|wait)_args /p; /^#define ABI /p; /^    K_UPLOAD =/s/.*= ([0-9]+),.*/#define UPLOAD \1/p; /^    K_DOWNLOAD =/s/.*= ([0-9]+),.*/#define DOWNLOAD \1/p' "$root/tools/macos/metal-bridge.sh"
    cat <<'OBJC'
static uint32_t (**calls)(void *);
static _Atomic u64 completed,errors,gpu_ns;
static u64 clock_ns(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW); }
static u64 texture(unsigned side) {
    struct texture_args args={.type=MTLTextureType2D,.format=MTLPixelFormatR32Uint,
        .width=side,.height=side,.usage=MTLTextureUsageShaderRead,.storage=MTLStorageModePrivate};
    assert(!calls[9](&args) && args.ok && args.handle);
    assert([(__bridge id<MTLTexture>)(void *)args.handle heap]);
    return args.handle;
}
static void drop(u64 handle) {
    struct release_args args={.handle=handle};
    assert(!calls[5](&args));
}
static struct memory_args memory(u64 target) {
    struct memory_args args={.target=target,.detail=1};
    assert(!calls[20](&args));
    return args;
}
enum { maximum=768, stride=512 };
static u64 stream[maximum*2][14];
static u64 enqueue_transfer(u64 *handles, unsigned count, unsigned seed, id<MTLBuffer> source, id<MTLBuffer> result, int read_only) {
    for (unsigned index=0;index<count;index++) {
        u64 offset=index*stride;
        uint32_t *values=(uint32_t *)((uint8_t *)source.contents+offset);
        for (unsigned lane=0;lane<stride/4;lane++) values[lane]=seed*0x9e3779b9u+index*stride+lane;
        u64 upload[]={14ull<<16|UPLOAD,(uintptr_t)(__bridge void *)source,offset,stride,stride,handles[index],0,0,0,0,0,128,1,1};
        u64 download[]={14ull<<16|DOWNLOAD,handles[index],0,0,0,0,0,128,1,1,(uintptr_t)(__bridge void *)result,offset,stride,stride};
        memcpy(stream[index],upload,sizeof upload);
        memcpy(stream[count+index],download,sizeof download);
    }
    memset(result.contents,255,count*stride);
    struct submit_args submit={.stream=(uintptr_t)&stream[read_only ? count : 0],.words=count*(read_only ? 14 : 28)};
    assert(!calls[7](&submit) && submit.ok && submit.serial);
    return submit.serial;
}
static u64 finish_transfer(u64 serial, unsigned count, id<MTLBuffer> source, id<MTLBuffer> result) {
    struct wait_args wait={.serial=serial,.timeout_ms=5000};
    u64 began=clock_ns();
    assert(!calls[8](&wait) && wait.done>=serial && atomic_load(&completed)>=serial);
    u64 elapsed=clock_ns()-began;
    assert(!atomic_load(&errors) && !memcmp(source.contents,result.contents,count*stride));
    return elapsed;
}
static void transfer(u64 *handles, unsigned count, unsigned seed, id<MTLBuffer> source, id<MTLBuffer> result, int read_only) {
    u64 serial=enqueue_transfer(handles,count,seed,source,result,read_only);
    finish_transfer(serial,count,source,result);
}
static void budget_test(unsigned rounds,id<MTLBuffer> source,id<MTLBuffer> result) {
    unsigned enabled=atoi(getenv("WINMAC_METAL_ADAPTIVE_TEX_HEAPS"));
    u64 pinned[16],handles[maximum];
    for (unsigned index=0;index<16;index++) pinned[index]=texture(2048);
    transfer(pinned,16,777,source,result,0);
    struct memory_args baseline=memory(0);
    const unsigned rooms[]={1536,512,160,32,0,80,288,1088,1536};
    for (unsigned step=0;step<(rounds+1)*36;step++) @autoreleasepool {
        unsigned phase=(step/4)%9, room=rooms[phase];
        u64 start=clock_ns();
        for (unsigned index=0;index<maximum;index++) handles[index]=texture(128);
        u64 allocated=clock_ns();
        transfer(handles,maximum,step,source,result,0);
        u64 finished=clock_ns();
        struct memory_args active=memory(0);
        u64 target=room ? active.allocated+((u64)room<<20) : 1;
        memory(target);
        for (unsigned index=maximum;index>0;index--) drop(handles[index-1]);
        struct memory_args after=memory(target);
        u64 end=clock_ns();
        assert(after.tex_used==baseline.tex_used && after.tex>=baseline.tex);
        assert(after.tex-baseline.tex<=((enabled?64ull:32ull)<<20));
        if (!room) assert(after.tex==baseline.tex);
        if (step>=36) printf("%u %u %u %llu %llu %llu %llu %llu %llu\n",enabled,step-36,room,
            allocated-start,finished-allocated,end-finished,after.tex-baseline.tex,after.pruned-baseline.pruned,active.allocated);
        baseline.pruned=after.pruned;
        if (step%4==3) transfer(pinned,16,777,source,result,1);
    }
    assert(memory(1).tex==baseline.tex);
    transfer(pinned,16,777,source,result,1);
    for (unsigned index=0;index<16;index++) drop(pinned[index]);
    assert(!memory(1).tex && !atomic_load(&errors));
    fprintf(stderr,"verified adaptive=%u rounds=%u errors=0 remaining=0\n",enabled,rounds);
}
int main(int argc,char **argv) {
    @autoreleasepool {
        assert(argc==3);
        void *library=dlopen(argv[1],RTLD_NOW|RTLD_LOCAL);
        assert(library);
        calls=dlsym(library,"__wine_unix_call_funcs");
        struct init_args init={.abi=ABI,.completion=(uintptr_t)&completed,.errors=(uintptr_t)&errors,.gpu_ns=(uintptr_t)&gpu_ns};
        assert(calls && !calls[0](&init) && init.ok);
        id<MTLDevice> device=MTLCreateSystemDefaultDevice();
        id<MTLBuffer> source=[device newBufferWithLength:maximum*stride options:MTLResourceStorageModeShared];
        id<MTLBuffer> result=[device newBufferWithLength:maximum*stride options:MTLResourceStorageModeShared];
        unsigned rounds=atoi(argv[2]), enabled=atoi(getenv("WINMAC_METAL_REUSE_TEX_HEAPS"));
        assert(source && result && rounds && rounds<=1000);
        if (getenv("WINMAC_METAL_ADAPTIVE_TEX_HEAPS")) {
            budget_test(rounds,source,result);
            return 0;
        }
        u64 pinned[4], handles[maximum];
        for (unsigned index=0;index<4;index++) pinned[index]=texture(2048);
        transfer(pinned,4,0,source,result,0);
        struct memory_args baseline=memory(0);
        for (unsigned step=0;step<(rounds+2)*3;step++) @autoreleasepool {
            unsigned count=256*(step%3+1);
            u64 start=clock_ns();
            for (unsigned index=0;index<count;index++) handles[index]=texture(128);
            u64 allocated=clock_ns();
            transfer(handles,count,step+1,source,result,0);
            u64 finished=clock_ns();
            for (unsigned index=count;index>0;index--) drop(handles[index-1]);
            u64 released=clock_ns();
            struct memory_args after=memory(0);
            assert(after.tex_used==baseline.tex_used && after.tex>=baseline.tex);
            assert(after.tex-baseline.tex == (enabled ? 32ull<<20 : 0));
            if (step>=6) printf("%u %u %u %llu %llu %llu %llu %llu\n",enabled,step-6,count,allocated-start,
                finished-allocated,released-finished,after.tex-baseline.tex,after.pruned-baseline.pruned);
            baseline.pruned=after.pruned;
        }
        struct memory_args pressure=memory(1);
        assert(pressure.tex==baseline.tex && pressure.tex_used==baseline.tex_used);
        transfer(pinned,4,0,source,result,1);
        for (unsigned index=0;index<4;index++) drop(pinned[index]);
        struct memory_args empty=memory(1);
        assert(!empty.tex && !empty.tex_used && !atomic_load(&errors));
        fprintf(stderr,"verified reuse=%u rounds=%u errors=0 remaining=0\n",enabled,rounds);
    }
}
OBJC
} | clang -O2 -arch x86_64 -fobjc-arc -framework Metal -framework Foundation -x objective-c - -o "$work/check"
export WINMAC_METAL_NO_CACHE=1 WINMAC_METAL_ASYNC_RESIDENCY=1 WINMAC_METAL_RESIDENCY_QUEUE=1
export WINMAC_METAL_COMPLETION_EARLY=0
export WINMAC_METAL_RESIDENCY_DETACH=1
unset WINMAC_METAL_COMPLETION_SPIN
export WINMAC_METAL_TEX_HEAP_MB=16 WINMAC_METAL_KEEP_HEAPS=2,1,2 WINMAC_METAL_BUDGET_GB=0
binary="$root/target/metal/x86_64-unix/winmac_metal.so"
unset WINMAC_METAL_ADAPTIVE_TEX_HEAPS
if (( budget )); then
    unset WINMAC_METAL_KEEP_HEAPS
    export WINMAC_METAL_REUSE_TEX_HEAPS=1
    for mode in 0 1 1 0 1 0 0 1; do
        WINMAC_METAL_ADAPTIVE_TEX_HEAPS="$mode" "$work/check" "$binary" "$rounds"
    done
    exit 0
fi
for mode in 0 1 1 0 1 0 0 1; do
    WINMAC_METAL_REUSE_TEX_HEAPS="$mode" "$work/check" "$binary" "$rounds"
done
