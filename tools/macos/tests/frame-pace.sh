#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")/../../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/winmac-pace.XXXXXX")
trap 'rm -f "$work"/check "$work"/tick.log "$work"/report.json; rmdir "$work"' EXIT
clang -arch x86_64 -O2 -fobjc-arc -framework Metal -framework Foundation -framework QuartzCore \
    -iquote "$root/tools/metal/bridge" -x objective-c - -o "$work/check" <<'OBJC'
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <assert.h>
#include <os/lock.h>
#include <stdatomic.h>
typedef uint64_t u64;
static os_unfair_lock gap_lock = OS_UNFAIR_LOCK_INIT;
static double gap_last_end;
static _Atomic u64 gap_busy_ns, gap_idle_ns, gap_big_ns, gap_big_n, gap_cbs, gap_late_ns;
static double tl_now(void) { return CACurrentMediaTime(); }
static u64 now_ns(void) { return (u64)(tl_now()*1e9); }
static int ct_on(void) { return getenv("WINMAC_METAL_CPU_TIMES") != NULL; }
#include "frame-pace.h"
@interface TestDrawable : NSObject
@property double presentedTime;
@end
@implementation TestDrawable
- (void)addPresentedHandler:(MTLDrawablePresentedHandler)handler { handler((id)self); }
@end
int main(void) {
    @autoreleasepool {
        if (sustain_on()) {
            for (unsigned sample=0; sample<256; sample++)
                sustain_record(1, 1.001, 1.003, 1.004+sample/1e6, 1+sample%3);
            for (unsigned sample=0; sample<256; sample++)
                sustain_record(1, 0, 0, 2, 1);
            return 0;
        }
        id<MTLDevice> gpu = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> queue = [gpu newCommandQueue];
        id<MTLResidencySet> set = [gpu newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
        assert(queue && set);
        pace_residency(set);
        for (int index=0;index<8;index++) {
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            commit_timed(commands);
            [commands waitUntilCompleted];
            assert(commands.status == MTLCommandBufferStatusCompleted);
        }
        assert(atomic_load(&pace_pending)==0);
        if (!pace_on()) {
            assert(!atomic_load(&pace_cb.count) && !atomic_load(&pace_rc.count));
            return 0;
        }
        assert(atomic_load(&pace_cb.count)==8 && atomic_load(&pace_rc.count)==1);
        pace_note(&pace_release,200000);
        pace_note(&pace_release,300000);
        pace_frame(101,3,2000000,5000000,1);
        pace_frame(102,0,0,1000000,1);
        TestDrawable *drawable = [TestDrawable new];
        drawable.presentedTime = 1.050;
        pace_display((id)drawable,102,0);
        drawable.presentedTime = 1;
        pace_display((id)drawable,101,0);
        drawable.presentedTime = 1.025;
        pace_display((id)drawable,102,1);
        drawable.presentedTime = 0;
        pace_display((id)drawable,101,1);
    }
}
OBJC
WINMAC_METAL_TIMING_WINDOWS=1 "$work/check" 2>"$work/tick.log"
grep -q 'count=256 valid=256 peak=3 wait_p99_us=1000 gpu_p99_us=2000 callback_p99_us=1252 total_p50_us=4127 total_p99_us=4252 total_max_us=4255' "$work/tick.log"
grep -q 'count=256 valid=0 peak=1 .*total_max_us=0' "$work/tick.log"
python3 "$root/tools/macos/frame-pace.py" "$work/tick.log" > "$work/report.json"
python3 - "$work/report.json" <<'PY'
import json
import sys
from pathlib import Path

summary = json.loads(Path(sys.argv[1]).read_text())["sustain40_entire_log"]
assert summary["windows"] == 2 and summary["invalid"] == 256
assert summary["per_window"]["total_p99_us"]["samples"] == 1
assert summary["worst"]["total_p99_us"] == 4252
PY
if python3 "$root/tools/macos/frame-pace.py" "$work/tick.log" --span 1:2 > /dev/null 2>&1; then exit 1; fi
unset WINMAC_METAL_CPU_TIMES WINMAC_METAL_TIMING_WINDOWS
WINMAC_PACE_32=0 "$work/check"
WINMAC_METAL_CPU_TIMES=1 WINMAC_PACE_32=1 "$work/check" 2>"$work/tick.log" || { cat "$work/tick.log"; exit 1; }
WINMAC_PACE_32=1 "$work/check" 2>"$work/tick.log" || { cat "$work/tick.log"; exit 1; }
python3 - "$root/tools/macos/frame-pace.py" "$work/tick.log" <<'PY'
import runpy
import sys
from pathlib import Path

pace = runpy.run_path(sys.argv[1])
lines = Path(sys.argv[2]).read_text().splitlines()
summary = " INFO metal frame summary frame={} fps=20 gpu_ms={} upload_ms=1 present_ms=2 worst_ms=123 skipped=0 gpu_errors=0 unmap_waits=0"
before = "2026-12-14T12:00:00Z" + summary.format(100,30)
middle = "2026-12-14T12:00:05Z" + summary.format(101,40)
end = "2026-12-14T12:00:10Z" + summary.format(102,50)
old = pace["parse"]([before, middle, end])
assert pace["analyze"](old,100,102)["detail"] is None
assert "submission" not in pace["analyze"](old,100,102)
timeline = pace["parse"]([before, end,
    "pace32 tick frame=100 ns=1000000000 ok=1",
    "pace32 tick frame=102 ns=2000000000 ok=1",
    "winmac_metal: cb 1 1000.00 1000.10 1000.20 1000.30 1000.50 1000.60",
    "winmac_metal: cb 2 2000.00 2000.10 2000.20 2000.30 2000.50 2000.60",
    "winmac_metal: cb 3 1200.00 0.00 0.00 0.00 0.00 1200.10"])
buffers = pace["analyze"](timeline,100,102)["command_buffers"]
assert buffers["invalid"]==1 and buffers["total_us"]["samples"]==1
assert [buffers[key]["median"] for key in ("to_gpu_us","gpu_us","callback_us","total_us")]==[300,200,100,600]
assert pace["buffer_record"]("winmac_metal: cb 42 12.30") is None
assert buffers["kernel_us"]["median"] == 100
assert "command_buffers" not in pace["analyze"](old,100,102)
window = dict(count=256, valid=2, peak=2, first_ns=10, last_ns=20,
              wait_p99_us=1, gpu_p99_us=2, callback_p99_us=1,
              total_p50_us=5, total_p99_us=4, total_max_us=6)
assert pace["sustain_metrics"]([window])["invalid"] == 254
for wrong in (dict(count=255), dict(valid=257), dict(first_ns=21), dict(total_max_us=3)):
    try:
        pace["sustain_metrics"]([{**window, **wrong}])
    except ValueError:
        pass
    else:
        raise AssertionError("Invalid timing window accepted")
assert pace["buffer_metrics"]([(4,10,0,0,20,30,40)])["kernel_us"] is None
flow = pace["parse"]([before, middle, end,
    " INFO texture sweep frame=100 candidates=250 fixed=true over=0 sweep_us=1000",
    " INFO texture sweep frame=101 candidates=0 fixed=false over=0 sweep_us=112",
    " INFO queue: flow936 101 1 2 88001 1 10 15 50 52 80 110",
    " INFO queue: flow936 102 0 1 10 0 50 60 55 72 80 110",
    " INFO metal queue timing frame=102 combined=1 words=10 requested=1 queued=2 picked=5 released=8 entered=11 returned=25"])
span = pace["analyze"](flow,100,102)
sweep = span["texture_sweep"]
assert sweep["empty"] == 1 and sweep["sweep_us"]["maximum"] == 112
stats = span["submission"]
assert stats["batches"] == 2 and stats["invalid"] == stats["wide"] == stats["detached"] == 1
assert stats["merged_held_us"]["median"] == 2 and stats["queue_us"]["maximum"] == 35
assert stats["bridge_us"]["median"] == 22 and stats["prepare_us"]["maximum"] == 30
assert pace["analyze"](flow,101,102)["submission"]["enqueue_us"]["maximum"] == 1
lines.extend([before, middle, end, "metal hitch: frame=101 ms=50 submit_ms=12 pso_us=1100",
              "2026-12-14T12:00:08Z shader translated hash=12ab cached=false ms=5000",
              "2026-12-14T12:00:11Z shader translated hash=cd34 cached=false ms=5000"])
data = pace["parse"](lines)
result = pace["analyze"](data,100,102)
assert result["cold_overlap_seconds"]==7 and result["weighted"]["gpu_ms"]==45
detail = result["detail"]
assert detail["shown"]==3 and detail["generated_shown"]==1 and detail["zero_timestamps"]==1
assert detail["missing_real_callbacks"]==0 and detail["orphan_real_callbacks"]==0
metrics = detail["metrics"]
assert abs(metrics["display_ms"]["median"]-25)<0.001
assert metrics["pso_us"]["maximum"]==1100 and metrics["interval_ms"]["samples"]==1
assert metrics["free_us"]["maximum"]==500 and metrics["free_us"]["median"]==250
assert metrics["real_us"]["maximum"]==5000 and metrics["peak"]["maximum"]>=1
assert data[3][102]["cb_n"]==data[3][102]["rc_n"]==0
assert data[3][101]["cb_n"]==8 and data[3][101]["rc_n"]==1
partial = pace["detail"](100,102,{102:data[3][102]}, {}, data[2])
assert partial["metrics"]["interval_ms"] is None and partial["orphan_real_callbacks"] == 1
assert pace["distribution"](range(101))["p99"]==99
try:
    pace["parse"]([before, middle, before])
except ValueError:
    pass
else:
    raise AssertionError("Mixed sessions accepted")
print("Frame pace checks passed")
PY
