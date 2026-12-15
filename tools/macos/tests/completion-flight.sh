#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
rounds=${1-10}
if [[ $# -gt 1 || ! $rounds =~ ^[1-9][0-9]{0,3}$ ]]; then
    echo 'Usage: completion-flight.sh [rounds from 1 to 9999]' >&2
    exit 2
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/completion-flight.XXXXXX")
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
static void flight_test(id<MTLDevice> device,unsigned rounds) {
    enum { capacity=128, warmup=32 };
    unsigned depth=atoi(getenv("WINMAC_TEST_DEPTH")), wake=atoi(getenv("WINMAC_METAL_COMPLETION_WAKE"));
    assert(depth>=1 && depth<=4);
    u64 handles[4][capacity],serials[4],started[4];
    id<MTLBuffer> sources[4],results[4];
    for (unsigned slot=0;slot<depth;slot++) {
        sources[slot]=[device newBufferWithLength:capacity*stride options:MTLResourceStorageModeShared];
        results[slot]=[device newBufferWithLength:capacity*stride options:MTLResourceStorageModeShared];
        assert(sources[slot] && results[slot]);
    }
    struct wait_args expired={.serial=1,.timeout_ms=0};
    assert(!calls[8](&expired) && !expired.done);
    for (unsigned count=16;count<=capacity;count*=8) {
        unsigned limit=rounds+warmup;
        for (unsigned step=0;step<limit+depth;step++) @autoreleasepool {
            unsigned slot=step%depth;
            if (step>=depth) {
                unsigned index=step-depth;
                u64 waited=finish_transfer(serials[slot],count,sources[slot],results[slot]);
                for (unsigned item=0;item<count;item++) drop(handles[slot][item]);
                u64 end=clock_ns();
                if (index>=warmup) printf("%u %u %u %u %llu %llu %llu %llu\n",wake,depth,count,index-warmup,
                    serials[slot],started[slot],waited,end);
            }
            if (step<limit) {
                started[slot]=clock_ns();
                for (unsigned item=0;item<count;item++) handles[slot][item]=texture(128);
                serials[slot]=enqueue_transfer(handles[slot],count,step+count,sources[slot],results[slot],0);
            }
        }
        assert(!memory(1).tex && !atomic_load(&errors));
        memory(0);
    }
    fprintf(stderr,"verified wake=%u depth=%u rounds=%u errors=0 remaining=0\n",wake,depth,rounds);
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
        flight_test(device,atoi(argv[2]));
    }
}
OBJC
} | clang -O2 -arch x86_64 -fobjc-arc -framework Metal -framework Foundation -x objective-c - -o "$work/check"
export WINMAC_METAL_NO_CACHE=1 WINMAC_METAL_ASYNC_RESIDENCY=1 WINMAC_METAL_RESIDENCY_QUEUE=1
export WINMAC_METAL_COMPLETION_EARLY=0
export WINMAC_METAL_RESIDENCY_DETACH=1
unset WINMAC_METAL_COMPLETION_SPIN
binary="$root/target/metal/x86_64-unix/winmac_metal.so"
for mode in 0 1 1 0 1 0 0 1; do
    for depth in 1 2 3 4; do
        WINMAC_TEST_DEPTH=$depth WINMAC_METAL_COMPLETION_WAKE=$mode "$work/check" "$binary" "$rounds"
    done
done
