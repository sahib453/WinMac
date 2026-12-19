#!/bin/sh
# Test the sizing helpers from the bridge without a Metal device or game files.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root="$(cd "$(dirname "$0")/../../../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/winmac-scratch.XXXXXX")"
trap 'rm -f "$tmp/check.c" "$tmp/check"; rmdir "$tmp"' EXIT
{
    printf '%s\n' '#include <assert.h>' '#include <stdint.h>' 'typedef uint64_t u64;'
    sed -n '/^struct clamp_job {/,/^_Static_assert/p; /^static inline int direct_dispatch(/,/^}/p; /^enum indirect_fence {/,/^}/p; /^static inline u64 clamp_bytes(/,/^}/p' "$root/tools/macos/metal-bridge/bridge/indirect-clamp.m"
    cat "$here/check-main.c"
} > "$tmp/check.c"
cc -std=c11 -O2 -Wall -Wextra -Werror "$tmp/check.c" -o "$tmp/check"
"$tmp/check"
echo "Indirect scratch sizing passed"
