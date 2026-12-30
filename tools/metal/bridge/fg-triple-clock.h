// When each picture of an interval is due with WINMAC_METALFX_FG_FACTOR=3 (fg-triple.h). Plain C, so that
// tools/macos/tests/fg-triple.sh can try it without a display. All times are seconds on one clock.
#pragma once
#include <math.h>

typedef struct {
    double next;       // when the next interval's first picture is due if it comes in time; 0: start afresh
    double step;       // from the last picture of the interval before to `next`
    double hist[5];    // rolling dt history for single-outlier median filtering
    double last_dt;    // previous raw dt to detect sustained regime changes quickly
    double smooth_dt;  // active interval after outlier rejection
    int hist_n;
    int hist_i;
} FG3Clock;

// From now to the first picture. Lowered from 6 ms to 4 ms for ~2 ms less latency on steady frames.
#define FG3_LEAD 0.004
#define FG3_SLACK 0.003 // what a picture may come early by and be left alone, against uneven frame times

static double fg3_median_dt(const double *h, int n)
{
    double tmp[5];
    for (int i = 0; i < n; i++) tmp[i] = h[i];
    for (int i = 1; i < n; i++) {
        double v = tmp[i];
        int j = i - 1;
        while (j >= 0 && tmp[j] > v) { tmp[j + 1] = tmp[j]; j--; }
        tmp[j + 1] = v;
    }
    return tmp[n / 2];
}

// Fills due[0..count) for a picture whose `count` presents (made ones, then the real one) are ready at `ready`, spread
// evenly over `dt` (with single-spike median rejection that still snaps immediately on sustained changes).
// A late picture moves the clock back at once. One that comes early keeps the cadence, and the wait for it shrinks by a
// thirtieth each time. A longer wait, such as a hitch leaves behind, shrinks by a third of a step each time: gone within
// a second, and no picture is ever due before the one shown last (the display would drop one of the two).
static void fg3_plan(FG3Clock *c, double ready, double dt, int count, double *due)
{
    if (!(dt > 0.004)) dt = 0.004;
    if (dt > 0.125) dt = 0.125;
    if (count < 1) count = 1;

    // Single-outlier filter: keep a 5-sample median against isolated spikes, but snap
    // straight to the new interval as soon as two consecutive samples agree within 20%.
    // This keeps 2x/3x responsive on sharp drops (e.g. 50 ms -> 16 ms) with no drag.
    double prev_raw = c->last_dt;
    c->last_dt = dt;
    c->hist[c->hist_i] = dt;
    c->hist_i = (c->hist_i + 1) % 5;
    if (c->hist_n < 5) c->hist_n++;
    int sustained = (prev_raw > 0.0) && (fabs(dt - prev_raw) <= 0.20 * (dt > prev_raw ? dt : prev_raw));
    if (!(c->smooth_dt > 0.0) || sustained) {
        c->smooth_dt = dt;
    } else {
        c->smooth_dt = fg3_median_dt(c->hist, c->hist_n);
    }
    dt = c->smooth_dt;

    double soonest = ready + FG3_LEAD, start = c->next, step = dt / count;
    if (!(start > soonest)) start = soonest;
    else if (start > soonest + 0.5) start = soonest; // no wait of ours: the clock itself jumped
    else if (start > soonest + FG3_SLACK) {
        double more = start - soonest - FG3_SLACK;
        // (of the shorter step: one picture after three would otherwise be due with the last of them)
        start -= more > step ? (c->step > 0 && c->step < step ? c->step : step) / 3 : more / 30;
    }
    for (int i = 0; i < count; i++) due[i] = start + i * step;
    c->next = start + count * step;
    c->step = step;
}

// A made picture whose time has gone by 0.75 of a step only delays those after it.
static int fg3_stale(double now, double due, double dt, int count) { return now > due + 0.75 * (dt / count); }
