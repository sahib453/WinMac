#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cd "$(dirname "$0")/../../../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/winmac-drawable.XXXXXX")
trap 'rm -f "$work/check"; rmdir "$work"' EXIT
{
    cat "$here/check-prelude.m"
    sed -n '/^static BOOL fg_drawable_fallback(void)/,/^}/p' tools/macos/metal-bridge/bridge/present.m
    cat "$here/check-main-begin.m"
    sed -n '/id<CAMetalDrawable> drawable_interp = want_fg/,/^        if (!drawable) {$/ {
        /^        if (!drawable) {$/!p
    }' tools/macos/metal-bridge/bridge/present.m
    cat "$here/check-main-end.m"
} | /usr/bin/clang -arch x86_64 -fobjc-arc -framework Foundation -framework QuartzCore \
    -x objective-c - -o "$work/check"
unset WINMAC_METALFX_FG_FALLBACK
"$work/check" 0
WINMAC_METALFX_FG_FALLBACK=0 "$work/check" 0
WINMAC_METALFX_FG_FALLBACK=1 "$work/check" 1
WINMAC_METALFX_FG_FALLBACK=invalid "$work/check" 0
echo 'Drawable fallback checks passed'
