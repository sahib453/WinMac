#!/bin/bash
# Starts the title on the native Metal backend. Use WINMAC_UPSCALER_MODE=quality
# for the original M5 Pro measurements (docs/REPRODUCE.md).
#   tools/macos/repro-native.sh <full path of the title's executable> [more winmac arguments]
# Any WINMAC_* switch you set before running this wins over the values below (play-main-mac.sh sets the rest).
set -u
[ -n "${1:-}" ] || { echo "usage: $0 <the game's executable> [winmac arguments]" >&2; exit 2; }
exe="$1"; shift
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
# WINMAC_FSR4=1 (or 412): FSR 4.1.2 INT8 Lite upscales in MetalFX temporal's place (tools/macos/fsr4/README.md). It
# needs the optional bridge in target/metal-fsr4 and its runtime folder, which sh tools/macos/fsr4/install.sh makes.
# WINMAC_FSR4_MODE picks the model (lite, lite-pixfix, full, full-exact, full-lossy). An explicit BRIDGE_DIR or
# WINMAC_METAL_DLL still wins.
case "${WINMAC_FSR4:-0}" in
    1|412)
        if [ -z "${BRIDGE_DIR:-}" ] && [ -z "${WINMAC_METAL_DLL:-}" ]; then
            fsr_dll="$REPO/target/metal-fsr4/x86_64-windows/winmac_metal.dll"
            if [ -s "$fsr_dll" ] && { [ "$REPO/tools/macos/metal-bridge.sh" -nt "$fsr_dll" ] ||
                                      [ "$REPO/tools/macos/fsr4/build.sh" -nt "$fsr_dll" ]; }; then
                # A bridge older than the program reads the wrong fields (docs/tuning.md, "When something is wrong").
                echo "repro-native: the FSR 4 bridge is older than its source (sh tools/macos/fsr4/install.sh builds it again); MetalFX temporal upscales" >&2
            elif [ -s "$REPO/target/metal-fsr4/x86_64-unix/winmac_metal.so" ] && [ -s "$fsr_dll" ]; then
                BRIDGE_DIR=metal-fsr4
            else
                echo "repro-native: FSR 4 is not installed (WinMac.app: System, FSR 4 upscaler; or sh tools/macos/fsr4/install.sh); MetalFX temporal upscales" >&2
            fi
        fi
        # The runtime folder install.sh built the bridge against (an install from before it noted one used the
        # folder below).
        fsr_root=$(cat "$REPO/target/metal-fsr4/fsr4-root" 2>/dev/null || true)
        export WINMAC_FSR4_ROOT="${WINMAC_FSR4_ROOT:-${fsr_root:-$HOME/Library/Application Support/fsr4-native-macos}}"
        ;;
esac
BRIDGE_DIR="${BRIDGE_DIR:-metal}"                       # a folder under target/ made by tools/macos/metal-bridge.sh
d() { eval "[ -n \"\${$1+x}\" ]" || export "$1=$2"; }
d WINMAC_GPU metal
d WINMAC_METAL_DLL "Z:$(echo "$REPO" | tr '/' '\\')\\target\\$BRIDGE_DIR\\x86_64-windows\\winmac_metal.dll"
export WINEDLLPATH="$REPO/target/$BRIDGE_DIR:${WINEDLLPATH:-}"
d WINMAC_MSC_LIB "$REPO/target/wine-cx/lib/external/D3DMetal.framework/Versions/A/Resources/libmetalirconverter.dylib"
d WINMAC_NATIVE_CLEAR_LOOPS 1
d WINMAC_NATIVE_SSE4A 1
d WINMAC_METAL_MEMLOG 1
# Memory: 24 GB Macs get a 10.8 GB Metal budget; play-main-mac.sh derives the budget for other sizes (45 % of the
# memory). No mip level is left out (see play-main-mac.sh). The step limit is empty (the title's own
# 1/15 s limit applies).
d WINMAC_TIME_STEP_MAX ""
if [ "${WINMAC_APPLE78:-0}" = 1 ] && [ "$WINMAC_GPU" = metal ]; then
    family=$("$REPO/target/$BRIDGE_DIR/gpu-family") || family=0
    case "$family" in
        1007|1008)
            d WINMAC_OUTPUT 1280x720
            d WINMAC_METAL_RETINA 0
            # On M2, fence indirect arguments after a possible GPU write.
            if [ "$family" = 1008 ]; then d WINMAC_METAL_DIRECT_INDIRECT_COMPUTE 2; fi
            echo "WinMac: Apple GPU family $family, M1/M2 profile enabled" >&2 ;;
        0|'') echo "WinMac: GPU family unavailable, skipping M1/M2 profile. Rebuild the Metal bridge." >&2 ;;
    esac
fi
d WINMAC_METAL_TEX_MIP_DROP 0
cd "$REPO" || exit 1
# WINMAC_CONSOLE=series-x plays the Series X profile (more memory and GPU load; not measured on 24 GB).
exec bash tools/macos/play-main-mac.sh "$exe" --console "${WINMAC_CONSOLE:-series-s}" "$@"
