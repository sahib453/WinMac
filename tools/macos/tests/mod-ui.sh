#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."
work=$(mktemp -d)
trap 'rm -f "$work/test" "$work/mod-ui-real.h" "$work/mod-ui-interpolated.h"; rmdir "$work"' EXIT
sed -n '/^[[:space:]]*draw_mod_ui_mtl4(cb_r4,/p' tools/metal/bridge/mtl4-fx.h > "$work/mod-ui-real.h"
sed -n '/^[[:space:]]*draw_mod_ui_mtl4(cb_i4,/p' tools/metal/bridge/mtl4-fx.h > "$work/mod-ui-interpolated.h"
clang -arch x86_64 -mmacosx-version-min=15.0 -fobjc-arc -Wall -Wextra -Werror -I"$work" \
    tools/metal/bridge/test-mod-ui.m -framework Metal -framework AppKit -framework QuartzCore -o "$work/test"
WINMAC_HDR=0 "$work/test" "$@"
WINMAC_HDR=1 "$work/test" --hdr
WINMAC_HDR=1 WINMAC_HDR_PAPER_WHITE=400 "$work/test" --hdr
if [ -n "${WINMAC_TEST_BRIDGE:-}" ]; then
    abi=$(awk '/^#define ABI / { print $3; exit }' tools/macos/metal-bridge.sh)
    WINMAC_HDR=0 "$work/test" --bridge "$WINMAC_TEST_BRIDGE" "$abi"
fi
