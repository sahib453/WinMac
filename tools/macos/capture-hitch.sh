#!/bin/sh
# Automated hitch profiler & A/B benchmark wrapper for M5 16 GB tuning PRs.
set -eu
if [ $# -lt 2 ]; then
  echo "Usage: $0 <run-name> <path-to-game.exe>" >&2
  exit 1
fi
NAME="$1"
EXE="$2"
mkdir -p bench-logs
export WINMAC_METAL_HITCH_MS="${WINMAC_METAL_HITCH_MS:-100}"
sh tools/macos/repro-native.sh "$EXE" > "bench-logs/$NAME.log" 2>&1
if [ -f "bench-logs/$NAME.log" ] && [ -f "tools/macos/score-bench.sh" ]; then
  echo "=== Benchmark Summary ($NAME) ==="
  sh tools/macos/score-bench.sh "bench-logs/$NAME.log"
fi
