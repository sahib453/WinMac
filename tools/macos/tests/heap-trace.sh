#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/heap-trace.XXXXXX")
trap 'rm -f "$work/check" "$work/log"; rmdir "$work"' EXIT
{
    printf '%s\n' '#import <Foundation/Foundation.h>' '#include <pthread.h>' 'typedef uint64_t u64;'
    sed -n '/^static int heap_trace_enabled(void)/,/^static id<MTLTexture> alloc_private_texture(/{ /^static id<MTLTexture>/!p; }' "$root/tools/macos/metal-bridge.sh"
    cat <<'OBJC'
static void *worker(void *context)
{
    HeapTiming sample = {.probes=2, .layout=1, .lock=2, .texture=4, .prune=5, .heap=6, .resident=7, .total=28};
    for (unsigned index=0; index<4095; index++) heap_trace_record(sample);
    sample.total = 1000000;
    heap_trace_record(sample);
    sample.total = 999999;
    for (unsigned index=0; index<4096; index++) heap_trace_record(sample);
    return NULL;
}
int main(void)
{
    if (!heap_trace_enabled()) return 0;
    pthread_t thread;
    if (pthread_create(&thread, NULL, worker, NULL)) return 1;
    worker(NULL);
    return pthread_join(thread, NULL);
}
OBJC
} | clang -arch x86_64 -O2 -framework Foundation -x objective-c - -o "$work/check"
unset WINMAC_METAL_TEX_HEAP_TRACE
"$work/check" 2>"$work/log"
WINMAC_METAL_TEX_HEAP_TRACE=0 "$work/check" 2>>"$work/log"
[[ ! -s "$work/log" ]]
WINMAC_METAL_TEX_HEAP_TRACE=1 "$work/check" 2>"$work/log"
python3 - "$work/log" <<'PY'
import sys
from pathlib import Path

threads = {}
for line in Path(sys.argv[1]).read_text().splitlines():
    prefix, tag, kind, *fields = line.split()
    assert (prefix, tag) == ("winmac_metal:", "tex_heap")
    row = {key: int(value) for key, value in (field.split("=") for field in fields)}
    count = 1 if kind == "slow" else 4096
    assert row["probes"] == count * 2
    for name, value in zip(("layout", "lock", "texture", "prune", "heap", "resident"), (1, 2, 4, 5, 6, 7)):
        assert row[name + "_ns"] == count * value
    assert row["search_ns"] == row["total_ns"] - count * 25
    threads.setdefault(row["thread"], []).append((kind, row["call"], row["total_ns"]))
assert len(threads) == 2
for events in threads.values():
    assert events == [("window", 4096, 4095*28 + 1000000), ("slow", 4096, 1000000),
                      ("window", 8192, 4096*999999)]
print("Heap trace checks passed")
PY
