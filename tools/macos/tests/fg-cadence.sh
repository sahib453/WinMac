#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/winmac-cadence.XXXXXX")
trap 'rm -f "$work/check"; rmdir "$work"' EXIT
{
    sed -n '/^#import <AppKit\/AppKit.h>/,/^OBJC$/ { /^OBJC$/!p; }' tools/macos/metal-bridge.sh
    cat <<'TEST'
#include <assert.h>
int main(int argc, char **argv)
{
    assert(argc == 2 && cadence_enabled() == atoi(argv[1]));
    const double targets[] = {14, 13, 12, 11, 11.5, 12, 12.5, 13, 13.5, 14};
    for (int index = 0; index < 10; index++) {
        double base = 0.014;
        u64 wait = index < 4 ? 8000000 : 1000000;
        double actual = cadence_enabled() ? cadence_interval(&fg_cadence, base, wait, NO) : base;
        assert(fabs(actual * 1000 - (cadence_enabled() ? targets[index] : 14)) < 1e-8);
    }
    for (int step = 4; step <= 14; step++) {
        FGCadence state = {0};
        double base = step / 1000.0;
        assert(cadence_interval(&state, base, 6000000, NO) == base);
        assert(cadence_interval(&state, base, 5999999, NO) == base);
        assert(cadence_interval(&state, base, 6000000, NO) == base);
        for (int sample = 0; sample < 20; sample++) {
            double target = cadence_interval(&state, base, 7000000, NO);
            assert(target >= 0.004 && target <= base && target >= base * 0.75 - 1e-10);
            assert(base - target <= 0.003000001);
        }
        assert(fabs(state.discount - 0.003) < 1e-10);
        cadence_interval(&state, base, 2000001, NO);
        assert(fabs(state.discount - 0.00275) < 1e-10);
        cadence_interval(&state, base, 2000000, NO);
        assert(fabs(state.discount - 0.00225) < 1e-10);
        assert(cadence_interval(&state, base, 9000000, YES) == base);
        assert(!state.pressure && state.discount == 0);
    }
}
TEST
} | /usr/bin/clang -arch x86_64 -mmacosx-version-min=15.0 -fobjc-arc -x objective-c - \
    -iquote tools/metal/frame-replay -iquote tools/metal/bridge \
    -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -o "$work/check"
unset WINMAC_METALFX_FG_ADAPTIVE
"$work/check" 0
WINMAC_METALFX_FG_ADAPTIVE=0 "$work/check" 0
WINMAC_METALFX_FG_ADAPTIVE=invalid "$work/check" 0
WINMAC_METALFX_FG_ADAPTIVE=1 "$work/check" 1
echo 'Adaptive cadence checks passed'
