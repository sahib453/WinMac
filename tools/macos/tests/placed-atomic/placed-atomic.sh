#!/bin/sh
# Inspect the descriptor the alias pool passes to Metal, before any allocation.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root="$(cd "$(dirname "$0")/../../../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/winmac-placed.XXXXXX")"
trap 'rm -f "$tmp/check.m" "$tmp/check"; rmdir "$tmp"' EXIT
{
    cat "$here/check-prelude.m"
    bridge="$root/tools/macos/metal-bridge/bridge/heaps.m"
    sed -n '/^static int format_supports_shader_atomic(/,/^}/p
            /^static MTLTextureUsage sanitize_texture_usage(/,/^}/p
            /^struct placed_args {/,/^}/p' "$bridge"
    cat "$here/check-main.m"
} > "$tmp/check.m"
/usr/bin/clang -fobjc-arc -framework Metal -framework Foundation "$tmp/check.m" -o "$tmp/check"
"$tmp/check"
