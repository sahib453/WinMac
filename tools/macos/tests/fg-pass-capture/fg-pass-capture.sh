#!/bin/sh
# Verifies Metal 3 render-pass depth/MV capture for MetalFX Frame Generation
# (WINMAC_METALFX_FG_PASS_CAPTURE=1): full bridge build + live Metal 3 pass-tracking
# and pre-overwrite detection test without title files.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

WINCC="${WINDOWS_CC:-$(command -v x86_64-w64-mingw32-gcc 2>/dev/null || echo /opt/homebrew/bin/x86_64-w64-mingw32-gcc)}"
if [ -x "$WINCC" ]; then
    sh "$ROOT/tools/macos/metal-bridge/metal-bridge.sh" "$TMP/out" "$WINCC"
fi

cat "$here/fg_pass_test.m" > "$TMP/fg_pass_test.m"

/usr/bin/clang -arch arm64 -mmacosx-version-min=15.0 -O2 -fobjc-arc -Wall -Wno-unused-function \
    -Werror=unguarded-availability-new -iquote "$ROOT/tools/metal/bridge" \
    -framework Foundation -framework Metal -x objective-c "$TMP/fg_pass_test.m" -o "$TMP/fg_pass_test"

WINMAC_METALFX_FG_PASS_CAPTURE=1 "$TMP/fg_pass_test"

/usr/bin/clang -arch arm64 -mmacosx-version-min=15.0 -DWINMAC_HAVE_MTL4=1 -O2 -fobjc-arc -Wall -Wno-unused-function \
    -Werror=unguarded-availability-new -iquote "$ROOT/tools/metal/bridge" \
    -framework Foundation -framework Metal -x objective-c "$TMP/fg_pass_test.m" -o "$TMP/fg_pass_test_m4"
WINMAC_METALFX_FG_PASS_CAPTURE=1 "$TMP/fg_pass_test_m4"
echo "FG render-pass capture checks passed"
