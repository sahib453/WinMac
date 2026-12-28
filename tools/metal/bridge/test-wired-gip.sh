#!/bin/sh
# Run from the checkout. Only --live opens the USB device (no game required).
set -eu
cd "$(dirname "$0")/../../.."
mkdir -p target
/usr/bin/clang -arch arm64 -arch x86_64 -mmacosx-version-min=15.0 -fobjc-arc -O2 \
    -Wall -Werror -Wno-unused-function tools/metal/bridge/test-wired-gip.m \
    -framework Foundation -framework IOKit -o target/test-wired-gip
/usr/bin/arch -arm64 target/test-wired-gip
/usr/bin/arch -x86_64 target/test-wired-gip
if [ "${1:-}" = --live ]; then
    export WINMAC_WIRED_GIP="${WINMAC_WIRED_GIP:-1}"
    bridge="$PWD/target/metal"
    export WINMAC_GPU=metal WINEDLLPATH="$bridge${WINEDLLPATH:+:$WINEDLLPATH}"
    export WINMAC_METAL_DLL="Z:$(printf '%s' "$bridge/x86_64-windows/winmac_metal.dll" | tr / '\\\\')"
    export WINMAC_MSC_LIB="${WINMAC_MSC_LIB:-$PWD/target/wine-cx/lib/external/D3DMetal.framework/Versions/A/Resources/libmetalirconverter.dylib}"
    export WINEDLLOVERRIDES="d3d12,d3d12core,dxgi=b"
    result=target/wired-gip-live.log
    if ! tools/macos/test-wine.sh -p winmac-gpu --lib -- --ignored --exact \
        dualsense::tests::live_wired_gip_over_wine --nocapture >"$result"; then
        cat "$result"
        exit 1
    fi
    cat "$result"
    grep -q 'test result: ok. 1 passed' "$result"
fi
