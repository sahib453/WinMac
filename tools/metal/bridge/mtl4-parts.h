// A submission can be cut into several command buffers (M4_FLUSH_MID_CB). What it made for itself alone, such as a
// scratch buffer when every pooled one is busy, may be used by any part behind the one it was made for: it stays in the
// residency set, and alive, until the last part has ended. The parts may end in any order, each on a thread of Metal's.
// Included by mtl4-cmd-submit.h; needs unresident().
#pragma once
typedef struct { _Atomic int left; } M4Parts; // parts committed and not ended, plus one for the part being written

static M4Parts *m4_parts_begin(void)
{
    M4Parts *p = calloc(1, sizeof *p);
    if (p) atomic_init(&p->left, 1);
    return p;
}

// Before a part is committed that another one follows.
static void m4_parts_cut(M4Parts *p) { if (p) atomic_fetch_add(&p->left, 1); }

// A part has ended, or is never committed. The last one lets go of `alone`. Without memory for the count (p is NULL)
// nobody knows which is the last: it all stays in the set.
static void m4_parts_end(M4Parts *p, NSArray *alone)
{
    if (!p || atomic_fetch_sub(&p->left, 1) != 1) return;
    for (id<MTLAllocation> one in alone) unresident(one);
    free(p);
}
