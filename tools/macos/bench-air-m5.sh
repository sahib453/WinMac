#!/bin/bash
# Interleaved 16 GB preset comparison for a real 16 GB M5 MacBook Air.
#   tools/macos/bench-air-m5.sh <title executable> [seconds=930]
set -euo pipefail

exe="${1:?usage: $0 <title executable> [seconds=930]}"
duration="${2:-930}"
case "$duration" in ''|*[!0-9]*|0*) echo "duration must be a positive number of seconds" >&2; exit 2 ;; esac

# winmac.sh skips preset values for any exported variable, even an empty one.
conflict=0
if [ "${WINMAC_UPSCALER_MODE+x}" ]; then
  echo "Unset WINMAC_UPSCALER_MODE or reset Render quality in the launcher before comparing presets." >&2
  conflict=1
fi
if [ "${WINMAC_FULL_SUN_SHADOWS+x}" ]; then
  echo "Unset WINMAC_FULL_SUN_SHADOWS or reset Full detail sun shadows in the launcher before comparing presets." >&2
  conflict=1
fi
if [ "$conflict" = 1 ]; then exit 2; fi

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
STAMP="$(date +%Y%m%d-%H%M%S)"
PREFIX="air-m5-$STAMP"

# Give each child its own process group. bench-native forwards TERM to its game and timer.
set -m
cancel() {
  trap '' INT TERM HUP
  local group
  for group in $(jobs -p); do
    kill -TERM -- "-$group" 2>/dev/null || true
  done
  wait
  exit 143
}
trap cancel INT TERM HUP

cool_down() {
  sleep 25 &
  wait "$!"
}

sample_system() {
  local log="$1" elapsed=0
  while :; do
    {
      echo "--- elapsed_seconds=$elapsed ---"
      date
      memory_pressure
      sysctl vm.swapusage
      pmset -g therm
    } >> "$log" 2>&1
    case "$elapsed" in
      0) sleep 300; elapsed=300 ;;
      300) sleep 600; elapsed=900 ;;
      *) return 0 ;;
    esac
  done
}

trial() {
  local preset="$1" mark="$2" tag="$PREFIX-$2"
  local system_log="$REPO/bench-logs/$tag.system.log" sampler status=0
  mkdir -p "$REPO/bench-logs"
  sample_system "$system_log" & sampler=$!
  "$REPO/tools/macos/bench-native.sh" "$exe" "$tag" "$duration" \
    "WINMAC_SET=$preset" \
    WINMAC_LOG=info WINMAC_METAL_STATS=1 WINMAC_PREWARM=auto \
    WINMAC_FSR4=0 WINMAC_METALFX_FG=1 WINMAC_METALFX_FG_SETTLE=1 \
    WINMAC_METALFX_FG_SCENE=1 WINMAC_METALFX_FG_SPACING=1 RAYS=0 &
  wait "$!" || status=$?
  kill -TERM -- "-$sampler" 2>/dev/null || true
  wait "$sampler" 2>/dev/null || true
  return "$status"
}

# A/B/B/A ordering reduces run-order and thermal drift. Let the GPU cool between runs.
trial 16gb a1
cool_down
trial air-m5-16gb b1
cool_down
trial air-m5-16gb b2
cool_down
trial 16gb a2

"$REPO/tools/macos/score-bench.sh" --buckets \
  "$REPO/bench-logs/$PREFIX-a1.log" \
  "$REPO/bench-logs/$PREFIX-b1.log" \
  "$REPO/bench-logs/$PREFIX-b2.log" \
  "$REPO/bench-logs/$PREFIX-a2.log" &
wait "$!"
echo "system snapshots: $REPO/bench-logs/$PREFIX-*.system.log"
