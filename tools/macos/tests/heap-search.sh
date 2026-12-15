#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
comparison=search
case ${1:-} in
    --layout|--trace|--transfer) comparison=${1#--}; shift ;;
esac
rounds=${1-10}
if [[ $# -gt 1 || ! $rounds =~ ^([1-9][0-9]{0,2}|1000)$ ]]; then
    echo 'Usage: heap-search.sh [--layout | --trace | --transfer] [rounds from 1 to 1000]' >&2
    exit 2
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/heap-search.XXXXXX")
trap 'rm -f "$work/check"; rmdir "$work"' EXIT
{
    printf '%s\n' '#import <Metal/Metal.h>' '#include <assert.h>' '#include <stdatomic.h>' '#include <dlfcn.h>' 'typedef uint64_t u64;'
    sed -En '/^struct (init|memory|texture|release|submit|wait)_args /p; /^#define ABI /p; /^    K_UPLOAD =/s/.*= ([0-9]+),.*/#define UPLOAD \1/p; /^    K_DOWNLOAD =/s/.*= ([0-9]+),.*/#define DOWNLOAD \1/p' "$root/tools/macos/metal-bridge.sh"
    cat <<'OBJC'
static uint32_t (**calls)(void *);
#include <mach/mach.h>
#include <pthread.h>
static u64 thread_cpu_ns(void) {
    thread_basic_info_data_t info;
    mach_msg_type_number_t size=THREAD_BASIC_INFO_COUNT;
    assert(thread_info(pthread_mach_thread_np(pthread_self()),THREAD_BASIC_INFO,(thread_info_t)&info,&size)==KERN_SUCCESS);
    return ((u64)info.user_time.seconds+info.system_time.seconds)*1000000000+
           ((u64)info.user_time.microseconds+info.system_time.microseconds)*1000;
}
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
static void fragmented_test(id<MTLBuffer> source,id<MTLBuffer> result) {
    enum { count=128 };
    u64 kept[count],replaced[count];
    for (unsigned index=0;index<count;index++) {
        kept[index]=texture(512);
        replaced[index]=texture(512);
    }
    transfer(kept,count,2026,source,result,0);
    struct memory_args full=memory(0);
    for (unsigned step=0;step<16;step++) {
        for (unsigned index=0;index<count;index++) drop(replaced[index]);
        struct memory_args partial=memory(1);
        assert(partial.tex_used<full.tex_used && partial.tex_used>0);
        transfer(kept,count,2026,source,result,1);
        memory(0);
        for (unsigned index=0;index<count;index++) replaced[index]=texture(512);
        transfer(replaced,count,step,source,result,0);
        struct memory_args refilled=memory(0);
        assert(refilled.tex_used==full.tex_used);
        assert(refilled.tex==full.tex);
    }
    transfer(kept,count,2026,source,result,1);
    for (unsigned index=0;index<count;index++) {
        drop(kept[index]);
        drop(replaced[index]);
    }
    assert(!memory(1).tex && !atomic_load(&errors));
    fprintf(stderr,"verified fragmented remaining=0\n");
}
static void mixed_test(id<MTLBuffer> source,id<MTLBuffer> result) {
    enum { slots=256, workers=4 };
    u64 *handles=calloc(slots,sizeof(*handles));
    assert(handles);
    dispatch_queue_t queue=dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0);
    for (unsigned step=0;step<36;step++) @autoreleasepool {
        dispatch_apply(workers,queue,^(size_t worker) {
            @autoreleasepool {
                for (unsigned index=worker;index<slots;index+=workers) {
                    if (step && (index+step)%3==0) continue;
                    if (handles[index]) drop(handles[index]);
                    unsigned exponent=(index/16+step)%3;
                    handles[index]=texture(128u<<exponent);
                }
            }
        });
        transfer(handles,slots,step,source,result,0);
        struct memory_args after=memory(step%3 ? 0 : 1);
        assert(after.tex && after.tex_used && after.tex>=after.tex_used);
        transfer(handles,slots,step,source,result,1);

    }
    for (unsigned index=0;index<slots;index++) drop(handles[index]);
    free(handles);
    assert(!memory(1).tex && !atomic_load(&errors));
    fprintf(stderr,"verified mixed remaining=0\n");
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
        assert(source && result);
        const char *cache=getenv("WINMAC_METAL_TEX_LAYOUT_CACHE");
        const char *trace=getenv("WINMAC_METAL_TEX_HEAP_TRACE");
        const char *transfer_mode=getenv("WINMAC_METAL_TRANSFER_TRACE");
        const char *search=getenv("WINMAC_METAL_TEX_HEAP_SEARCH");
        assert(search && (!(cache || trace) || !strcmp(search,"1")));
        assert(!transfer_mode || (cache && !strcmp(cache,"1") && !trace));
        const char *label=transfer_mode ? "transfer" : trace ? "trace" : cache ? "cache" : "search";
        unsigned rounds=atoi(argv[2]), enabled=atoi(transfer_mode ? transfer_mode : trace ? trace : cache ? cache : search);
        u64 pinned[16], handles[maximum];
        for (unsigned index=0;index<16;index++) pinned[index]=texture(2048);
        transfer(pinned,16,777,source,result,0);
        struct memory_args baseline=memory(0);
        for (unsigned step=0;step<rounds+6;step++) @autoreleasepool {
            u64 cpu_start=thread_cpu_ns();
            u64 start=clock_ns();
            for (unsigned index=0;index<maximum;index++) handles[index]=texture(128);
            u64 allocated=clock_ns();
            u64 cpu_end=thread_cpu_ns();
            transfer(handles,maximum,step,source,result,0);
            for (unsigned index=maximum;index>0;index--) drop(handles[index-1]);
            u64 end=clock_ns();
            struct memory_args after=memory(0);
            assert(after.tex_used==baseline.tex_used && cpu_end>=cpu_start);
            if (step>=6) printf("%u %u %llu %llu %llu %llu\n",enabled,step-6,allocated-start,
                               cpu_end-cpu_start,end-start,after.tex);
        }
        assert(memory(1).tex==baseline.tex);
        transfer(pinned,16,777,source,result,1);
        for (unsigned index=0;index<16;index++) drop(pinned[index]);
        assert(!memory(1).tex && !atomic_load(&errors));
        memory(0);
        fragmented_test(source,result);
        memory(0);
        mixed_test(source,result);
        fprintf(stderr,"verified %s=%u rounds=%u errors=0 remaining=0\n",label,enabled,rounds);
    }
}
OBJC
} | clang -O2 -arch x86_64 -fobjc-arc -framework Metal -framework Foundation -x objective-c - -o "$work/check"
export WINMAC_METAL_NO_CACHE=1 WINMAC_METAL_ASYNC_RESIDENCY=1 WINMAC_METAL_RESIDENCY_QUEUE=1
export WINMAC_METAL_COMPLETION_EARLY=0 WINMAC_METAL_RESIDENCY_DETACH=1
unset WINMAC_METAL_COMPLETION_SPIN
export WINMAC_METAL_TEX_HEAP_MB=16 WINMAC_METAL_KEEP_HEAPS=2,1,2 WINMAC_METAL_BUDGET_GB=0
binary="$root/target/metal/x86_64-unix/winmac_metal.so"
unset WINMAC_METAL_TEX_LAYOUT_CACHE WINMAC_METAL_TEX_HEAP_TRACE WINMAC_METAL_TRANSFER_TRACE
for mode in 0 1 1 0 1 0 0 1; do
    if [[ $comparison == transfer ]]; then
        WINMAC_METAL_TEX_HEAP_SEARCH=1 WINMAC_METAL_TEX_LAYOUT_CACHE=1 WINMAC_METAL_TRANSFER_TRACE="$mode" "$work/check" "$binary" "$rounds"
    elif [[ $comparison == trace ]]; then
        WINMAC_METAL_TEX_HEAP_SEARCH=1 WINMAC_METAL_TEX_LAYOUT_CACHE=1 WINMAC_METAL_TEX_HEAP_TRACE="$mode" "$work/check" "$binary" "$rounds"
    elif [[ $comparison == layout ]]; then
        WINMAC_METAL_TEX_HEAP_SEARCH=1 WINMAC_METAL_TEX_LAYOUT_CACHE="$mode" "$work/check" "$binary" "$rounds"
    else
        WINMAC_METAL_TEX_HEAP_SEARCH="$mode" "$work/check" "$binary" "$rounds"
    fi
done
