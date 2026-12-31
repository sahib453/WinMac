#!/bin/bash
# An FSR 4 bridge older than its source is built again by repro-native.sh, and needs validation again before use.
# No Wine, compiler or GPU: metal-bridge.sh, the compilers and the launcher are stand-ins.
set -euo pipefail
cd "$(dirname "$0")/../../.."
root=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$root"' EXIT
mkdir -p "$root"/{bin,home,runtime/src,tools/macos/fsr4,tools/metal/{fsr4,bridge,fg-projection,frame-replay},target/llvm-mingw/bin}
cp tools/macos/repro-native.sh "$root/tools/macos/"
touch "$root/tools/macos/fsr4/"{build.sh,simd_kernels.py} "$root/tools/metal/fg-projection/projected.h"
for cc in "$root/bin/x86_64-w64-mingw32-gcc" "$root/target/llvm-mingw/bin/arm64ec-w64-mingw32-clang"; do
    printf '#!/bin/sh\n' > "$cc"; chmod +x "$cc"
done
cat > "$root/tools/macos/metal-bridge.sh" <<'STUB'
echo "${1##*/} ${2##*/} arch=${WINMAC_BRIDGE_ARCH:-} fsr4=${WINMAC_BUILD_FSR4:-0} root=${WINMAC_FSR4_ROOT##*/}" >> "$BUILT"
[ "${FAIL:-0}" = 0 ] || exit 1
touch "$1"/*/winmac_metal.*
STUB
for f in play-main-mac.sh rays.sh rays-plus.sh rays-compute.sh; do
    echo exit > "$root/tools/macos/$f"
done
chmod +x "$root/tools/macos/"*.sh
start() { # arm64, age of the bridge
    local dir=metal-fsr4 kind=x86_64
    [ "$1" = 0 ] || { dir=metal-arm64-fsr4; kind=aarch64; }
    rm -rf "$root/target/$dir" "$root/built"
    mkdir -p "$root/target/$dir/$kind-windows" "$root/target/$dir/$kind-unix"
    echo x > "$root/target/$dir/$kind-windows/winmac_metal.dll"
    echo x > "$root/target/$dir/$kind-unix/winmac_metal.so"
    echo "$root/runtime" > "$root/target/$dir/fsr4-root"
    [ "$2" = new ] || touch -t 202001010000 "$root/target/$dir"/*/winmac_metal.*
    # Give the fallback a current bridge so its own build cannot mask the FSR build.
    local fallback=${dir%-fsr4}
    mkdir -p "$root/target/$fallback/$kind-windows" "$root/target/$fallback/$kind-unix"
    touch "$root/target/$fallback/$kind-windows/winmac_metal.dll" "$root/target/$fallback/$kind-unix/winmac_metal.so"
    env -i PATH="$root/bin:$PATH" HOME="$root/home" BUILT="$root/built" FAIL="${FAIL:-0}" \
        WINMAC_FSR4=1 WINMAC_WINE_ARM64="$1" bash "$root/tools/macos/repro-native.sh" game.exe > /dev/null 2> "$root/log" || true
}
start 0 new; test ! -e "$root/built"
start 0 old; test "$(cat "$root/built")" = 'metal-fsr4 x86_64-w64-mingw32-gcc arch= fsr4=1 root=runtime'
grep -q 'not validated.*MetalFX temporal upscales' "$root/log"
start 1 old; grep -qx 'metal-arm64-fsr4 arm64ec-w64-mingw32-clang arch=arm64 fsr4=1 root=runtime' "$root/built"
grep -q 'not validated.*MetalFX temporal upscales' "$root/log"
FAIL=1 start 0 old; grep -q 'MetalFX temporal upscales' "$root/log"
echo 'FSR 4 stale bridge tests passed'
