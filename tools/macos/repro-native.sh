#!/bin/bash
# Starts the title on the native Metal backend. Use WINMAC_UPSCALER_MODE=quality
# for the original M5 Pro measurements (docs/REPRODUCE.md).
#   tools/macos/repro-native.sh <full path of the title's executable> [more winmac arguments]
# Any WINMAC_* switch you set before running this wins over the values below (play-main-mac.sh sets the rest).
set -u
[ -n "${1:-}" ] || { echo "usage: $0 <the game's executable> [winmac arguments]" >&2; exit 2; }
exe="$1"; shift
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
# Match setup.sh for both halves of the optional bridge. The controller and
# capture code are compiled into the same library as the upscaler adapter.
fsr_stale() {
    local input
    for input in "$REPO/tools/macos/metal-bridge.sh" "$REPO/tools/macos/fsr4/build.sh" \
                 "$REPO/tools/metal/bridge"/dualsense*.m "$REPO/tools/metal/bridge"/*.h \
                 "$REPO/tools/metal/fg-projection/projected.h" "$REPO/tools/metal/frame-replay"/*capture.h; do
        [[ $input -nt $1 || $input -nt $2 ]] && return 0
    done
    return 1
}
# Read the complete record so a damaged list cannot enable even an otherwise known mode.
fsr_validated() {
    local root mode found=0 seen=""
    IFS= read -r root && [[ $root == "$WINMAC_FSR4_ROOT" ]] || return 1
    while IFS= read -r mode; do
        case "$mode" in lite|lite-pixfix|full|full-exact|full-lossy|lite-rg|full-rg) ;; *) return 1 ;; esac
        [[ " $seen " != *" $mode "* ]] || return 1
        seen="$seen $mode"
        [[ $mode != "$1" ]] || found=1
    done
    [[ -z $mode && $found = 1 ]]
}
# WINMAC_FSR4=1 (or 412): FSR 4.1.2 INT8 Lite upscales in MetalFX temporal's place (tools/macos/fsr4/README.md). It
# needs the optional bridge in target/metal-fsr4 and its runtime folder, which sh tools/macos/fsr4/install.sh makes.
# WINMAC_FSR4_MODE picks the model (lite, lite-pixfix, full, full-exact, full-lossy,
# plus lite-rg and full-rg with the port's v4.7 release).
# The launcher's wired speaker bridge is the fallback for an unavailable
# FSR build. Explicit custom bridge directories and DLL overrides still win.
case "${WINMAC_FSR4:-0}" in
    1|412)
        # The runtime folder install.sh built the bridge against (an install from before it noted one used the
        # folder below).
        fsr_root=
        if [ -r "$REPO/target/metal-fsr4/fsr4-root" ]; then
            IFS= read -r fsr_root < "$REPO/target/metal-fsr4/fsr4-root" || true
            [[ $fsr_root == /* ]] || fsr_root=
        fi
        export WINMAC_FSR4_ROOT="${WINMAC_FSR4_ROOT:-${fsr_root:-$HOME/Library/Application Support/fsr4-native-macos}}"
        if [ -z "${WINMAC_METAL_DLL:-}" ] && {
            [ -z "${BRIDGE_DIR:-}" ] || [ "${BRIDGE_DIR:-}" = metal-fsr4 ] ||
            { [ "${BRIDGE_DIR:-}" = metal-speaker-trial ] && [ "${WINMAC_DUALSENSE_SPEAKER:-0}" = 1 ]; }
        }; then
            fsr_dll="$REPO/target/metal-fsr4/x86_64-windows/winmac_metal.dll"
            fsr_so="$REPO/target/metal-fsr4/x86_64-unix/winmac_metal.so"
            fsr_selected=0
            validation="$REPO/target/metal-fsr4/validated-modes"
            mode="${WINMAC_FSR4_MODE:-lite}"
            if [ -s "$fsr_dll" ] && fsr_stale "$fsr_dll" "$fsr_so"; then
                # A bridge older than the program reads the wrong fields (docs/tuning.md, "When something is wrong").
                echo "repro-native: the FSR 4 bridge is older than its source (sh tools/macos/fsr4/install.sh builds it again); MetalFX temporal upscales" >&2
            elif [[ -s $fsr_so && -s $fsr_dll && -d $WINMAC_FSR4_ROOT/build && -s $validation &&
                     ! $fsr_so -nt $validation && ! $fsr_dll -nt $validation ]] &&
                 fsr_validated "$mode" < "$validation"; then
                BRIDGE_DIR=metal-fsr4
                fsr_selected=1
            else
                echo "repro-native: FSR 4 mode $mode is not validated (System, FSR 4 upscaler; or sh tools/macos/fsr4/install.sh); MetalFX temporal upscales" >&2
            fi
            if [ $fsr_selected = 0 ]; then
                [ "${BRIDGE_DIR:-}" != metal-fsr4 ] || unset BRIDGE_DIR
                export WINMAC_FSR4=0
            fi
        fi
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
            # On M2, keep fences across barriers but batch indirect reads of the same buffer.
            if [ "$family" = 1008 ]; then d WINMAC_METAL_DIRECT_INDIRECT_COMPUTE 4; fi
            echo "WinMac: Apple GPU family $family, M1/M2 profile enabled" >&2 ;;
        0|'') echo "WinMac: GPU family unavailable, skipping M1/M2 profile. Rebuild the Metal bridge." >&2 ;;
    esac
fi
d WINMAC_METAL_TEX_MIP_DROP 0
cd "$REPO" || exit 1
# WINMAC_CONSOLE=series-x plays the Series X profile (more memory and GPU load; not measured on 24 GB).
exec bash tools/macos/play-main-mac.sh "$exe" --console "${WINMAC_CONSOLE:-series-s}" "$@"
