enum { sustain_size = 256 };
typedef struct {
    unsigned count, valid;
    u64 wait[sustain_size], gpu[sustain_size], callback[sustain_size], total[sustain_size];
    u64 peak, first_ns, last_ns;
} SustainWindow;

static int sustain_on(void)
{
    static dispatch_once_t once;
    static int enabled;
    dispatch_once(&once, ^{
        const char *value = getenv("WINMAC_METAL_TIMING_WINDOWS");
        enabled = value && !strcmp(value, "1");
    });
    return enabled;
}

static int sustain_compare(const void *left, const void *right)
{
    u64 lhs = *(const u64 *)left, rhs = *(const u64 *)right;
    return (lhs > rhs) - (lhs < rhs);
}

static void sustain_print(SustainWindow *window)
{
    unsigned valid = window->valid;
    u64 *columns[] = {window->wait, window->gpu, window->callback, window->total};
    for (unsigned column = 0; column < 4; column++)
        qsort(columns[column], valid, sizeof(u64), sustain_compare);
    unsigned last = valid ? valid-1 : 0, tail = last*99/100;
    fprintf(stderr, "sustain40 window first_ns=%llu last_ns=%llu count=%u valid=%u peak=%llu"
            " wait_p99_us=%llu gpu_p99_us=%llu callback_p99_us=%llu"
            " total_p50_us=%llu total_p99_us=%llu total_max_us=%llu\n",
            window->first_ns, window->last_ns, window->count, valid, window->peak,
            window->wait[tail], window->gpu[tail], window->callback[tail],
            (window->total[last/2]+window->total[valid/2])/2, window->total[tail], window->total[last]);
}

static void sustain_record(double submit, double start, double end, double callback, u64 depth)
{
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    static SustainWindow active;
    os_unfair_lock_lock(&lock);
    u64 stamp = (u64)(callback * 1e9);
    if (!active.count || stamp < active.first_ns) active.first_ns = stamp;
    if (stamp > active.last_ns) active.last_ns = stamp;
    if (depth > active.peak) active.peak = depth;
    if (submit > 0 && submit <= start && start <= end && end <= callback) {
        unsigned index = active.valid++;
        active.wait[index] = llround((start-submit)*1e6);
        active.gpu[index] = llround((end-start)*1e6);
        active.callback[index] = llround((callback-end)*1e6);
        active.total[index] = llround((callback-submit)*1e6);
    }
    if (++active.count < sustain_size) {
        os_unfair_lock_unlock(&lock);
        return;
    }
    SustainWindow completed = active;
    active = (SustainWindow){0};
    os_unfair_lock_unlock(&lock);
    sustain_print(&completed);
}
