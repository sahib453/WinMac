#!/bin/sh
# Regression tests for tools/macos/analysis/score-bench/score-bench.sh (default, --buckets / BUCKETS=1, --detail / DETAIL=1).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
SCORE="$ROOT/tools/macos/analysis/score-bench/score-bench.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/score-bench-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

assert_contains() {
  haystack="$1"
  needle="$2"
  label="$3"
  printf '%s\n' "$haystack" | grep -F -q -- "$needle" || fail "$label (missing '$needle' in:\n$haystack)"
}

# 1. Empty / no-data log
: > "$TMP/empty.log"
out="$("$SCORE" "$TMP/empty.log")"
[ "$out" = "empty.log: no data" ] || fail "empty log mismatch: $out"

# 2. Synthetic log with ANSI escapes, metal frame summary, texback, metal cpu breakdown, and WINMAC_METAL_CPU_TIMES
esc="$(printf '\033')"
sed "s/<ESC>/$esc/g" "$here/sample-log.txt" > "$TMP/sample.log"

# Default output: single line, exact legacy format
def_out="$("$SCORE" "$TMP/sample.log")"
line_count="$(printf '%s\n' "$def_out" | wc -l | tr -d ' ')"
[ "$line_count" -eq 1 ] || fail "default mode should emit 1 line, got $line_count"
[ "$def_out" = "sample.log: n=2 min=20.0 p5=20.0 p10=20.0 med=25.0 mean=25.0 >=20:100% >=25:50% >=30:50%" ] || fail "default output mismatch: $def_out"

# BUCKETS=1 and --buckets produce identical multi-line bucket summary
b_env="$(BUCKETS=1 "$SCORE" "$TMP/sample.log")"
b_flag="$("$SCORE" --buckets "$TMP/sample.log")"
[ "$b_env" = "$b_flag" ] || fail "BUCKETS=1 and --buckets differ"
assert_contains "$b_flag" "buckets (ms/frame): frame med/mean=41.6/41.6 gpu med/mean=38.1/38.1 cpu_gap med/mean=3.5/3.5 upload=1.50 present=0.30 unmap_wait=3.00 (4 waits) worst med/max=90/110 hitches=1 gpu_errors=0 texback=0.30" "frame buckets"
assert_contains "$b_flag" "rust cpu (ms/frame, WINMAC_METAL_STATS): exec=13.0 sync=1.00 sub=0.10 shadow=0.20 bitmap=0.15 up_full=1.00 up_un=0.50 resolve=0.50 comp=0.30 reap=0.10 sub_wait=20.00 present_wait=0.20" "rust cpu buckets"
assert_contains "$b_flag" "frame times (WINMAC_METAL_STATS): p50 med=40.0 p95 med=53.0 p99 med=79.0 max=110.0 over_100ms=1" "frame time percentiles"
assert_contains "$b_flag" "bridge (mean ms/5s, WINMAC_METAL_CPU_TIMES): gpu_busy=4200 idle=800 gaps>1ms=300 before_commit=200 | submit=50 present=25 wait=20 wrap=15 release=5 resident=3 | res_commit=10 res_lock=5 res_bg=8" "bridge buckets"

# DETAIL=1 and --detail include buckets + per-window lines with cpu breakdown suffix
d_env="$(DETAIL=1 "$SCORE" "$TMP/sample.log")"
d_flag="$("$SCORE" --detail "$TMP/sample.log")"
[ "$d_env" = "$d_flag" ] || fail "DETAIL=1 and --detail differ"
assert_contains "$d_flag" "5 s  20.00 fps  frame 50.0 ms  gpu 45.0 ms  cpu~ 5.0 ms  upload 1.0 ms  present 0.20 ms  unmap 2 ms  worst 70 ms  p95=62.0 sync=0.80 resolve=0.40" "detail window 1"
assert_contains "$d_flag" "10 s  30.00 fps  frame 33.3 ms  gpu 31.3 ms  cpu~ 2.0 ms  upload 2.0 ms  present 0.40 ms  unmap 4 ms  worst 110 ms  p95=44.0 sync=1.20 resolve=0.60" "detail window 2"

# Multi-file invocation
multi="$("$SCORE" "$TMP/empty.log" "$TMP/sample.log")"
assert_contains "$multi" "empty.log: no data" "multi empty"
assert_contains "$multi" "sample.log: n=2" "multi sample"

echo "score-bench.sh tests: ok"
