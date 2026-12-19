#!/bin/sh
# Check the Metal bridge's presentation rectangle without launching a game.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root="$(cd "$(dirname "$0")/../../../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/winmac-viewport.XXXXXX")"
trap 'rm -f "$tmp/check.m" "$tmp/check"; rmdir "$tmp"' EXIT

{
    printf '%s\n' '#import <Metal/Metal.h>' '#include <assert.h>' '#include <math.h>'
    # The bridge's own Objective-C source.
    sed -n '/^static BOOL picture_fit_enabled(/,/^}/p; /^static MTLViewport picture_viewport(/,/^}/p' "$root/tools/macos/metal-bridge/bridge/picture-viewport.m"
    cat "$here/check-main.m"
} > "$tmp/check.m"

/usr/bin/clang -Wall -Wextra -Werror "$tmp/check.m" -o "$tmp/check"
"$tmp/check"
echo "Metal picture viewport tests passed"
