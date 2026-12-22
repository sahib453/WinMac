// Display completion can lag a later render signal. Keep its timeline
// independent when requested. Called under the submission lock.
static id<MTLSharedEvent> mtl4_display_event;
static u64 mtl4_display_value;
static u64 mtl4_display_handoff;

static void mtl4_signal_display(id<MTL4CommandQueue> queue, u64 *pending) API_AVAILABLE(macos(26.0))
{
    mtl4_display_handoff = mtl4_xval;
    *pending = mtl4_display_event ? ++mtl4_display_value : ++mtl4_xval;
    [queue signalEvent:mtl4_display_event ?: mtl4_xev value:*pending];
}

static void mtl4_wait_display(id<MTL4CommandQueue> queue, u64 *pending) API_AVAILABLE(macos(26.0))
{
    if (!*pending) return;
    // Sample in this order: a later render signal followed by an unfinished
    // display proves that the old shared timeline could release this wait.
    if (mtl4_display_event && mtl4_xval > mtl4_display_handoff &&
        mtl4_xev.signaledValue > mtl4_display_handoff && mtl4_display_event.signaledValue < *pending) {
        static unsigned reports;
        if (reports++ < 4)
            fprintf(stderr, "winmac_metal: render signal overtook display completion %llu\n",
                    (unsigned long long)*pending);
    }
    [queue waitForEvent:mtl4_display_event ?: mtl4_xev value:*pending];
    *pending = 0;
}

static void mtl4_release_display(void)
{
    if (mtl4_display_event && mtl4_display_value > mtl4_display_event.signaledValue)
        mtl4_display_event.signaledValue = mtl4_display_value;
}
