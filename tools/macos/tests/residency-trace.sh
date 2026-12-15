#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/winmac-residency-trace.XXXXXX")
trap 'rm -rf "$work"' EXIT
{
    printf '%s\n' '#include <assert.h>' 'static unsigned long long tick, step;' \
        'static unsigned long long test_clock(void) { return tick += step; }'
    sed -n '/^#import <AppKit\/AppKit.h>/,/^OBJC$/ {
        /^static void flush_residency(unsigned phase)$/,/^}/s/now_ns()/test_clock()/g
        /^OBJC$/!p
    }' tools/macos/metal-bridge.sh
    cat <<'OBJC'
int main(void)
{
    @autoreleasepool {
        device = MTLCreateSystemDefaultDevice();
        residency = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
        id<MTLBuffer> buffer = [device newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        assert(residency && buffer);
        step = 249999;
        make_resident(buffer);
        flush_residency(2);
        assert([residency containsAllocation:buffer]);
        step = 250000;
        unresident(buffer);
        flush_residency(3);
        assert(![residency containsAllocation:buffer]);
        step = 250999;
        make_resident(buffer);
        flush_residency(2);
        assert([residency containsAllocation:buffer]);
        step = 500000;
        flush_residency(0);
        unresident(buffer);
        flush_residency(0);
        assert(residency.allocationCount == 0);
    }
}
OBJC
} | /usr/bin/clang -arch x86_64 -mmacosx-version-min=15.0 -fobjc-arc -x objective-c - \
    -iquote tools/metal/frame-replay -iquote tools/metal/bridge \
    -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -o "$work/check"
unset WINMAC_METAL_RESIDENCY_TRACE WINMAC_METAL_CPU_TIMES WINMAC_METAL_HITCH_MS
export WINMAC_METAL_RESIDENCY_QUEUE=1 WINMAC_METAL_RESIDENCY_DETACH=1 WINMAC_METAL_ASYNC_RESIDENCY=0
"$work/check" 2>"$work/off.log"
if grep -q 'residency41 slow' "$work/off.log"; then exit 1; fi
WINMAC_METAL_RESIDENCY_TRACE=1 "$work/check" 2>"$work/on.log" || { cat "$work/on.log"; exit 1; }
python3 tools/macos/frame-pace.py "$work/on.log" >"$work/report.json"
python3 - "$work/report.json" <<'PY'
import json
import sys
from pathlib import Path

phases = json.loads(Path(sys.argv[1]).read_text())["residency41_slow_entire_log"]
assert set(phases) == {"0", "2", "3"}
assert phases["0"]["slow"] == 2
assert phases["0"]["metrics"]["commit_us"]["median"] == 250
assert phases["2"]["slow"] == 1 and phases["2"]["worst"]["adds"] == 1
assert phases["2"]["worst"]["total_us"] == 1003
assert phases["3"]["slow"] == 1 and phases["3"]["worst"]["removes"] == 1
assert phases["3"]["worst"]["total_us"] == 1000
PY
printf '%s\n' 'residency41 slow ns=1 phase=2 adds=0 removes=0 lock_us=1000 drain_us=0 commit_us=0 request_us=0 total_us=1004' >"$work/bad.log"
if python3 tools/macos/frame-pace.py "$work/bad.log" >/dev/null 2>&1; then exit 1; fi
echo 'Residency trace checks passed'
