#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$(dirname "$0")/../../../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/winmac-pace.XXXXXX")
trap 'rm -f "$work"/check "$work"/tick.log "$work"/report.json; rmdir "$work"' EXIT
clang -arch x86_64 -O2 -fobjc-arc -framework Metal -framework Foundation -framework QuartzCore \
    -iquote "$root/tools/metal/bridge" -x objective-c "$here/check.m" -o "$work/check"
unset WINMAC_METAL_CPU_TIMES
WINMAC_PACE_32=0 "$work/check"
WINMAC_METAL_CPU_TIMES=1 WINMAC_PACE_32=1 "$work/check" 2>"$work/tick.log" || { cat "$work/tick.log"; exit 1; }
WINMAC_PACE_32=1 "$work/check" 2>"$work/tick.log" || { cat "$work/tick.log"; exit 1; }
python3 "$here/check-report.py" "$root/tools/macos/analysis/frame-pace.py" "$work/tick.log"
