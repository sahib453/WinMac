#pragma once

#define PRESENTER_SLOTS 2u

// A display with no reported interval, or a variable refresh range, stays on the direct path.
static int presenter_fixed(double shortest, double longest)
{
    return shortest > 0 && longest >= shortest && longest - shortest <= shortest * 0.01;
}

static int presenter_wanted(int enabled, int fixed, int fg, int spacing)
{
    return enabled && fixed && fg && !spacing;
}

// The worker releases slots in submission order, so the next slot is always the oldest.
static unsigned presenter_next_slot(unsigned slot)
{
    return (slot + 1) % PRESENTER_SLOTS;
}
