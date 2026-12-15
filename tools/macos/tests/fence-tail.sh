#!/bin/sh
# Exercise the bridge's lookahead without a Metal device or title data.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -f "$tmp/check"; rmdir "$tmp"' EXIT
{
    printf '%s\n' '#include <assert.h>' '#include <stdint.h>' 'typedef uint64_t u64;'
    sed -n '/^\/\/ The command stream:/,/^};/p; /^static int ends_after_barrier(/,/^}/p' metal-bridge.sh
    cat <<'C'
int main(void)
{
    assert(ends_after_barrier(0, 0, 0, 1));
    for (int render = 0; render <= 1; render++)
    for (int indirect = 0; indirect <= 1; indirect++)
    for (u64 op = 0; op <= 64; op++)
    for (u64 len = 0; len <= 64; len++) {
        u64 header = op | (len << 16);
        int blit = (len == 6 && op == K_COPY) || (len == 5 && op == K_FILL)
            || (len == 14 && (op == K_DOWNLOAD || op == K_UPLOAD))
            || (len == 16 && op == K_COPY_TEXTURE);
        int end = blit || (len == 7 && op == K_RESOLVE)
            || (render && len == 1 && op == K_END_PASS)
            || ((render || !indirect) && len == 53 && op == K_PASS);
        assert(ends_after_barrier(&header, 64, render, indirect) == end);
        if (len > 1) assert(!ends_after_barrier(&header, len - 1, render, indirect));
    }
}
C
} | clang -x c -Wall -Wextra -Werror -o "$tmp/check" -
"$tmp/check"
