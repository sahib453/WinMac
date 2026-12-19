#!/bin/sh
# Scores the 5 s windows of a bench log: min, p5, p10, median, mean and the share of windows at 20, 25 and 30 fps.
#   tools/macos/analysis/score-bench/score-bench.sh [--buckets] [--detail] <bench log>...
#   BUCKETS=1 (or --buckets) also summarizes ms buckets (frame/gpu/cpu_gap/upload/present/unmap/worst,
#             plus WINMAC_METAL_STATS Rust phases/percentiles and WINMAC_METAL_CPU_TIMES bridge stats when present).
#   DETAIL=1  (or --detail)  prints the bucket summary and every 5 s window.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
LC_ALL=C; export LC_ALL
buckets="${BUCKETS:-}"
detail="${DETAIL:-}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --buckets) buckets=1; shift ;;
    --detail)  detail=1; shift ;;
    --)        shift; break ;;
    *)         break ;;
  esac
done
for log in "$@"; do
  LC_ALL=C awk -v name="$(basename "$log")" -v buckets="$buckets" -v detail="$detail" -f "$here/score-bench.awk" "$log"
done
