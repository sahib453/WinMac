#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
if [[ ${1:-} == --sustain ]]; then
    if [[ $# -lt 2 || $# -gt 3 ]]; then
        echo 'Usage: bridge-latency.sh --sustain OUTPUT [cycles]' >&2
        exit 2
    fi
elif [[ $# -gt 1 || ( $# == 1 && "$1" != --windows ) ]]; then
    echo 'Usage: bridge-latency.sh [--windows | --sustain OUTPUT [cycles]]' >&2
    exit 2
fi
binary="$root/target/metal/x86_64-unix/winmac_metal.so"
abi=$(awk '/^#define ABI /{print $3}' "$root/tools/macos/metal-bridge.sh")
work=$(mktemp -d "${TMPDIR:-/tmp}/winmac-latency.XXXXXX")
trap 'rm -rf "$work"' EXIT
{
    printf '%s\n' '#import <Foundation/Foundation.h>' '#import <Metal/Metal.h>' '#include <dlfcn.h>' '#include <stdatomic.h>' 'typedef uint64_t u64;'
    sed -n '/^struct init_args /p; /^struct submit_args /p; /^struct wait_args /p' "$root/tools/macos/metal-bridge.sh"
    cat <<'OBJC'
static _Atomic u64 completed,errors,gpu_ns;
static uint32_t (**calls)(void *);
enum { blocks=32, lanes=1024, warmup=32, samples=512 };
static void verify(id<MTLBuffer> buffer, unsigned iteration) {
    struct wait_args wait={.serial=iteration+1,.timeout_ms=5000};
    if (calls[8](&wait) || wait.done<wait.serial || atomic_load(&completed)<wait.serial || atomic_load(&errors)) abort();
    const uint32_t *values=buffer.contents;
    for (unsigned index=0;index<blocks*lanes;index++) {
        uint32_t expected=(iteration*0x9e3779b9u)^index;
        if (values[index]!=expected) abort();
    }
}
int main(int argc,char **argv) {
    @autoreleasepool {
        if (argc!=4) return 1;
        unsigned depth=atoi(argv[3]);
        if (depth<1 || depth>3) return 2;
        void *library=dlopen(argv[1],RTLD_NOW|RTLD_LOCAL);
        if (!library) {fprintf(stderr,"%s\n",dlerror());return 3;}
        calls=dlsym(library,"__wine_unix_call_funcs");
        struct init_args init={.abi=strtoull(argv[2],NULL,10),.completion=(uintptr_t)&completed,
            .errors=(uintptr_t)&errors,.gpu_ns=(uintptr_t)&gpu_ns};
        if (!calls || calls[0](&init) || !init.ok) {fprintf(stderr,"%s\n",init.err);return 4;}
        id<MTLDevice> device=MTLCreateSystemDefaultDevice();
        NSString *source=@"#include <metal_stdlib>\nusing namespace metal;\n"
            "kernel void stamps(device uint *out [[buffer(0)]], constant uint2 &params [[buffer(2)]],"
            "uint lane [[thread_position_in_grid]]) { uint i=params.x+lane; out[i]=(params.y*0x9e3779b9u)^i; }";
        NSError *error=nil;
        id<MTLLibrary> lib=[device newLibraryWithSource:source options:nil error:&error];
        if (!lib) {fprintf(stderr,"%s\n",error.description.UTF8String);return 5;}
        id<MTLComputePipelineState> pipeline=[device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"stamps"] error:&error];
        if (!pipeline) return 6;
        id<MTLBuffer> buffers[3];
        for (unsigned slot=0;slot<depth;slot++) {
            buffers[slot]=[device newBufferWithLength:blocks*lanes*4 options:MTLResourceStorageModeShared];
            if (!buffers[slot]) return 7;
        }
        u64 times[samples];
        for (unsigned iteration=0;iteration<samples+warmup;iteration++) @autoreleasepool {
            id<MTLBuffer> buffer=buffers[iteration%depth];
            if (iteration>=depth) verify(buffer,iteration-depth);
            uint32_t parameters[blocks][2];
            u64 stream[blocks][12];
            for (unsigned block=0;block<blocks;block++) {
                parameters[block][0]=block*lanes;
                parameters[block][1]=iteration;
                u64 packet[]={12ull<<16|1,(uintptr_t)(__bridge void *)pipeline,(uintptr_t)(__bridge void *)buffer,
                    0,(uintptr_t)parameters[block],8,lanes/32,1,1,32,1,1};
                memcpy(stream[block],packet,sizeof packet);
            }
            struct submit_args submit={.stream=(uintptr_t)stream,.words=blocks*12};
            u64 start=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
            uint32_t status=calls[7](&submit);
            u64 duration=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)-start;
            if (status || !submit.ok || submit.serial!=iteration+1) return 8;
            if (iteration>=warmup) times[iteration-warmup]=duration;
        }
        for (unsigned iteration=warmup+samples-depth;iteration<warmup+samples;iteration++)
            verify(buffers[iteration%depth],iteration);
        for (unsigned index=0;index<samples;index++)
            printf("%u %llu\n",warmup+index+1,times[index]);
        fprintf(stderr,"verified abi=%llu depth=%u samples=%d errors=%llu\n",init.abi,depth,samples,atomic_load(&errors));
    }
}
OBJC
} | clang -arch x86_64 -O2 -fobjc-arc -framework Metal -framework Foundation -x objective-c - -o "$work/check"
export WINMAC_METAL_NO_CACHE=1 WINMAC_METAL_HITCH_MS=1 WINMAC_METAL_COMMIT_LOG=1 WINMAC_METAL_COMPLETION_EARLY=0
export WINMAC_METAL_SERIAL_COMPUTE=direct WINMAC_BIND_REUSE=1 WINMAC_METAL_RESIDENCY_QUEUE=1 WINMAC_METAL_RESIDENCY_DETACH=1
if [[ "${1:-}" == --sustain ]]; then
    export WINMAC_METAL_TIMING_WINDOWS=0
    python3 "$root/tools/macos/tests/sustain.py" "$2" --run "$work/check" "$binary" "$abi" "${3-6}"
    exit 0
fi
if [[ "${1:-}" == --windows ]]; then
    unset WINMAC_METAL_COMMIT_LOG
    for depth in 1 2 3; do
        WINMAC_METAL_TIMING_WINDOWS=1 "$work/check" "$binary" "$abi" "$depth" > "$work/$depth.ns" 2> "$work/$depth.log" || { tail -12 "$work/$depth.log" >&2; exit 1; }
        grep -q "verified abi=$abi depth=$depth samples=512 errors=0" "$work/$depth.log"
        [[ $(grep -c 'sustain40 window ' "$work/$depth.log") == 2 ]]
        [[ $(grep -c 'sustain40 window .* count=256 valid=256 ' "$work/$depth.log") == 2 ]]
        if grep -q 'winmac_metal: cb ' "$work/$depth.log"; then exit 1; fi
        python3 "$root/tools/macos/frame-pace.py" "$work/$depth.log" > "$work/$depth.json"
    done
    WINMAC_METAL_TIMING_WINDOWS=0 "$work/check" "$binary" "$abi" 1 > "$work/off.ns" 2> "$work/off.log"
    if grep -q 'sustain40 window ' "$work/off.log"; then exit 1; fi
    echo 'Bridge window checks passed'
    exit 0
fi
for depth in 1 3; do
    "$work/check" "$binary" "$abi" "$depth" > "$work/$depth.ns" 2> "$work/$depth.log" || { tail -12 "$work/$depth.log" >&2; exit 1; }
    grep -q "verified abi=$abi depth=$depth samples=512 errors=0" "$work/$depth.log"
done
python3 - "$root/tools/macos/frame-pace.py" "$work" <<'PY'
import json
import runpy
import sys
from pathlib import Path

pace = runpy.run_path(sys.argv[1])
work = Path(sys.argv[2])
report = {}
for depth in (1, 3):
    lines = (work / f"{depth}.log").read_text().splitlines()
    records = [row for line in lines if (row := pace["buffer_record"](line))]
    timings = [tuple(map(int, line.split())) for line in (work / f"{depth}.ns").read_text().splitlines()]
    assert sorted(row[0] for row in records) == list(range(1, 545))
    assert [serial for serial, _ in timings] == list(range(33, 545))
    metrics = pace["buffer_metrics"](row for row in records if row[0] > 32)
    assert metrics["invalid"] == 0 and metrics["total_us"]["samples"] == 512
    metrics["cpu_submit_us"] = pace["distribution"](duration / 1000 for _, duration in timings)
    report[depth] = metrics
print(json.dumps(report, indent=2))
PY
