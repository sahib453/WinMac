#!/bin/sh
# WINMAC_METALFX_FG_ON_STEP (tools/metal/bridge/fg-on-step.h): frames every 33.3 ms that are ready close to one of the screen's
# steps, a little sooner or later each: shown when ready they stand 25 and 42 ms apart, kept on their step 33.3.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/fg-on-step.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/test.c" <<'C'
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include "fg-on-step.h"
// 3,000 frames ready every 33.3 ms, `at` ms after a step, each up to `off` ms sooner or later; every 100th 6 ms late.
// `lag`: the screen shows a picture so many steps after the first one behind the moment asked for.
// The share of made pictures a whole frame after the last, percent, and the mean time from ready to the screen, ms.
static double drive(int on, double at, double off, int lag, double *way)
{
    OnStep s = {0};
    double last = 0, sum = 0, least = 0.0165; int even = 0, n = 0;
    srand(7);
    for (int i = 1; i <= 3000; i++) {
        double ready = 10 + i * 4 * ON_STEP + (at + off * (rand() / (double)RAND_MAX * 2 - 1) + (i % 100 == 0 ? 6 : 0)) / 1000;
        double when = on ? on_step_at(&s, (unsigned long long)i, ready, 1.0 / 30) : 0;
        double shown = fmax(ceil((ready + least) / ON_STEP - 1e-9), when > 0 ? ceil(when / ON_STEP) + lag : 0) * ON_STEP;
        if (on) on_step_shown(&s, (unsigned long long)i, ready, shown, when > 0);
        if (i > 100) { even += fabs(shown - last - 4 * ON_STEP) < 1e-4; n++; sum += shown - ready; }
        last = shown;
    }
    *way = 1000 * sum / n;
    return 100.0 * even / n;
}
int main(void)
{
    assert(on_step_steps(1.0 / 30) == 4 && on_step_steps(1.0 / 40) == 3 && on_step_steps(1.0 / 60) == 2 && on_step_steps(1.0 / 35) == 0 && on_step_steps(0) == 0);
    double worst = 100, was = 100;
    for (double at = 0; at < 8.3; at += 0.5) {
        double w0, w1, a = drive(0, at, 1.5, 1, &w0), b = drive(1, at, 1.5, 1, &w1);
        printf("ready %.1f ms after a step: %3.0f %% even, %.1f ms to the screen; on its step %3.0f %%, %.1f ms\n", at, a, w0, b, w1);
        assert(b >= 95 && b >= a - 1 && w1 < w0 + 1000 * ON_STEP);
        for (int lag = 0; lag < 3; lag += 2) assert(drive(1, at, 1.5, lag, &w1) >= 95 && w1 < w0 + 1000 * ON_STEP + 0.5);
        worst = fmin(worst, b); was = fmin(was, a);
    }
    assert(was < 60); // so it does show what it is about
    // Frames that take longer than the limit: nothing is held.
    OnStep s = {0};
    for (int i = 1; i < 200; i++) {
        double ready = 10 + i * 0.040, when = on_step_at(&s, (unsigned long long)i, ready, 1.0 / 30);
        assert(when == 0);
        on_step_shown(&s, (unsigned long long)i, ready, ceil((ready + 0.0165) / ON_STEP) * ON_STEP, 0);
    }
    printf("fg-on-step: PASS, never under %.0f %% (was %.0f)\n", worst, was);
    return 0;
}
C
/usr/bin/clang -Wall -Werror -O1 -iquote "$ROOT/tools/metal/bridge" "$TMP/test.c" -o "$TMP/test"
"$TMP/test"
