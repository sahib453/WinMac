#!/bin/sh
# The fixed-refresh presenter only needs a display when it is actually presenting.
set -eu
cd "$(dirname "$0")/../../.."
check=$(mktemp "${TMPDIR:-/tmp}/winmac-presenter.XXXXXX")
trap 'rm -f "$check"' EXIT
clang -std=c11 -Wall -Wextra -Werror -x c -o "$check" - <<'C'
#include <assert.h>
#include "tools/metal/bridge/fg-presenter-logic.h"

int main(void)
{
    assert(presenter_fixed(1.0 / 60, 1.0 / 60));
    assert(presenter_fixed(1.0 / 120, 1.0 / 119.9));
    assert(!presenter_fixed(0, 0));
    assert(!presenter_fixed(1.0 / 120, 1.0 / 48));
    assert(!presenter_fixed(1.0 / 60, 1.0 / 120));

    for (unsigned mask = 0; mask < 16; mask++)
        assert(presenter_wanted(mask & 1, mask & 2, mask & 4, mask & 8) == (mask == 7));

    unsigned slot = 0;
    assert(PRESENTER_SLOTS == 2);
    for (unsigned i = 0; i < 100; i++) {
        assert(slot == i % PRESENTER_SLOTS);
        slot = presenter_next_slot(slot);
    }
}
C
"$check"
echo 'Fixed-refresh presenter checks passed'
