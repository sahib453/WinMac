#!/bin/sh
# Exercise the bridge's private output range checks without a game or Metal device.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root="$(cd "$(dirname "$0")/../../../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/winmac-rt-overlap.XXXXXX")"
trap 'rm -f "$tmp/check.c" "$tmp/check"; rmdir "$tmp"' EXIT
{
    printf '%s\n' '#include <assert.h>' '#include <stdint.h>' 'typedef uint64_t u64;'
    sed -n '/^struct rt_write_run {/,/^}/p' "$root/tools/macos/metal-bridge/bridge/ray-tracing.m"
    cat "$here/check-main.c"
} > "$tmp/check.c"
cc -std=c11 -O2 -Wall -Wextra -Werror "$tmp/check.c" -o "$tmp/check"
"$tmp/check"
echo "RT output range checks passed"
