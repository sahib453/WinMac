#!/bin/zsh
# Exercise just the native bridge step with a recording compiler script.
set -eu
cd "${0:A:h:h:h:h}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sed -n '/^# 9\. Build native ARM64 Metal bridge/,/^fsr_noted=/{ /^fsr_noted=/!p; }' \
  tools/macos/setup-arm64.sh > "$work/step"
grep -q 'WINMAC_BRIDGE_ARCH=arm64' "$work/step"
ROOT="$work/setup fixture"
LLVM_MINGW="$work/compiler"
mkdir -p "$ROOT"
cd "$ROOT"
mkdir -p tools/macos tools/metal/{bridge,frame-replay,fg-projection}
cat > tools/macos/metal-bridge.sh <<'STUB'
set -eu
test "$WINMAC_BRIDGE_ARCH" = arm64
test "$1" = "$PWD/target/metal-arm64"
echo build >> calls
STUB
bridge=target/metal-arm64
dll=$bridge/aarch64-windows/winmac_metal.dll
so=$bridge/aarch64-unix/winmac_metal.so
dylib=$bridge/arm64-unix/winmac_metal.dylib
mkdir -p "${dll:h}" "${so:h}" "${dylib:h}"
say() { :; }
die() { print -u2 -- "$*"; exit 1; }

check() {
  local label=$1 expected=$2
  : > calls
  source "$work/step"
  [[ $(<calls) == "$expected" ]] || die "$label failed, expected '${expected}', got '$(<calls)'"
  print "ok $label"
}
inputs=(tools/macos/metal-bridge.sh tools/metal/bridge/{arm64-wine.h,residency-defer.h,dualsense.m,dualsense-volume.m}
        tools/metal/fg-projection/projected.h tools/metal/frame-replay/frame-capture.h)
touch -t 202001010000 "$inputs[@]"
for output in "$dll" "$so" "$dylib"; do print stub > "$output"; done
touch -t 202101010000 "$dll" "$so" "$dylib"
check current ''
touch -t 202201010000 tools/metal/bridge/{test-dualsense.m,msc-worker.c}
check unrelated ''
for file in "$inputs[@]"; do
  touch -t 202201010000 "$file"
  check "$file" build
  touch -t 202001010000 "$file"
done
for output in "$dll" "$so" "$dylib"; do
  touch -t 201901010000 "$output"
  check "stale $output" build
  : > "$output"
  check "empty $output" build
  rm "$output"
  check "missing $output" build
  print stub > "$output"
  touch -t 202101010000 "$output"
done
