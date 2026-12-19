// The residency set: adding and removing allocations, and the worker threads that commit and keep them.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// WINMAC_METAL_ASYNC_RESIDENCY=1: new allocations are committed to the residency set by a background thread about 2 ms after
// they were added (several adds share one commit), so submit usually finds the set committed. A commit costs per added
// allocation (about 0.35 ms for wrapped memory in the 160-185 s scene change of the boat run) and ran on the submit
// thread with the residency lock held. Off by default.
// WINMAC_METAL_RESIDENCY_QUEUE=1: threads that add or remove an allocation put it on a pending list under a lock of
// its own instead of taking the residency lock, which a commit holds for as long as it runs. In the city streaming
// bursts of a 24 GB M5 Pro, commits held it 775 ms in 5 s and the threads mapping new title memory waited 692 ms on
// it (46 ms in smooth windows). Whoever commits (submit, or the worker with WINMAC_METAL_ASYNC_RESIDENCY=1) moves
// the pending changes into the set first, with the residency lock held, so a submission still finds every allocation
// added before it. An allocation removed before its add was moved is simply dropped from the list. Off by default.
static os_unfair_lock pend_lock = OS_UNFAIR_LOCK_INIT;
static NSMutableSet *pend_add;
static NSMutableArray *pend_remove;
static int res_queue_on(void)
{
    static int on = -1;
    if (on < 0) { const char *e = getenv("WINMAC_METAL_RESIDENCY_QUEUE"); on = e && strcmp(e, "1") == 0; }
    return on;
}
// WINMAC_METAL_HITCH_MS set: what the commit that follows a drain takes in (allocations added, their bytes,
// allocations removed), for the line a commit of 20 ms or more writes (commit_took).
static unsigned long drained_adds, drained_removes; static unsigned long long drained_bytes;
// With WINMAC_METAL_COMMIT_LOG=1 too: the submissions the GPU has not finished, and when the last was handed over and
// the last finished, as a commit begins (whether the long commits are the ones that meet GPU work).
static _Atomic int cb_inflight; static _Atomic u64 cb_last_commit_ns, cb_last_done_ns;
static int began_inflight; static u64 began_since_commit, began_since_done;
static int commit_lines_on(void)
{
    static int on = -1;
    if (on < 0) { const char *e = getenv("WINMAC_METAL_HITCH_MS"); on = e && atoi(e) > 0; }
    return on;
}
// WINMAC_METAL_RESIDENCY_KEEP=1: the set is asked to be resident again after each commit, and with a number of
// milliseconds above 1 also by a thread of its own that often. The one request at init was made of an empty set.
// macOS's GPU driver has a collector of wired memory (sysctl iogpu.disable_wired_collector, iogpu.wired_lwm_mb): above
// its low water mark each submission's prepare tries to free wired memory (the kernel log's "FAILED To Free" lines,
// one a submission here), and when nothing in flight holds the set it does: 8 to 12 GiB unwired, which the next
// submission wires again for 100 to 240 ms with the GPU idle, and a commit of the set waits for that. Off by default.
static int keep_ms(void)
{
    static int ms = -1;
    if (ms < 0) { const char *e = getenv("WINMAC_METAL_RESIDENCY_KEEP"); ms = e ? atoi(e) : 0; if (ms < 0) ms = 0; }
    return ms;
}
// WINMAC_METAL_RESIDENCY_DETACH=1: the set is not attached to the queue; it is asked to be resident after each of
// its commits instead. The driver's prepare of a submission tries to free wired memory when what is wired plus what
// the submission requires passes its limit (17.8 GiB on a 24 GB Mac), and with the set attached every submission
// requires all of it, wired or not: from 8.9 GiB in the set on, that is every submission. Off by default.
static int detach_on(void)
{
    static int on = -1;
    if (on < 0) { const char *e = getenv("WINMAC_METAL_RESIDENCY_DETACH"); on = e && strcmp(e, "0") != 0; }
    return on;
}
static _Atomic u64 keep_ns, keep_n, keep_worst;
// Called with residency_lock held.
static void keep_resident(void)
{
    u64 t = now_ns();
    [residency requestResidency];
    u64 d = now_ns() - t;
    atomic_fetch_add(&keep_ns, d); atomic_fetch_add(&keep_n, 1);
    u64 w = atomic_load(&keep_worst);
    while (d > w && !atomic_compare_exchange_weak(&keep_worst, &w, d)) {}
    if (commit_lines_on() && d >= 20000000ull) fprintf(stderr, "winmac_metal: residency request %.0f ms\n", d / 1e6);
}
static void *keep_worker(void *arg)
{
    (void)arg;
    pthread_setname_np("winmac-resident");
    u64 said = now_ns();
    for (;;) {
        usleep((useconds_t)keep_ms() * 1000);
        @autoreleasepool {
            os_unfair_lock_lock(&residency_lock);
            keep_resident();
            os_unfair_lock_unlock(&residency_lock);
        }
        if (commit_lines_on() && now_ns() - said > 5000000000ull) {
            said = now_ns();
            u64 n = atomic_exchange(&keep_n, 0), ns = atomic_exchange(&keep_ns, 0), w = atomic_exchange(&keep_worst, 0);
            fprintf(stderr, "winmac_metal: residency requests (5 s): %llu, %.1f ms in all, longest %.1f ms\n", n, ns / 1e6, w / 1e6);
        }
    }
    return NULL;
}
// Called with residency_lock held, before a commit: when it began (0 with the lines off).
static u64 commit_begin(void)
{
    if (!commit_lines_on()) return 0;
    u64 now = now_ns();
    began_inflight = atomic_load(&cb_inflight);
    began_since_commit = now - atomic_load(&cb_last_commit_ns);
    began_since_done = now - atomic_load(&cb_last_done_ns);
    return now;
}
// Called with residency_lock held, after a commit that began at `began`: a line for a long one.
static void commit_took(u64 began, const char *where)
{
    if (!commit_lines_on()) return;
    u64 ns = now_ns() - began;
    // WINMAC_METAL_COMMIT_LOG=1: every commit, in a short form (ms, added, their KiB, removed, in the set, s or b).
    static int all = -1;
    if (all < 0) all = getenv("WINMAC_METAL_COMMIT_LOG") != NULL;
    if (all)
        fprintf(stderr, "winmac_metal: rc %.2f %lu %llu %lu %lu %c %d %.1f %.1f %d %.2f\n", ns / 1e6, drained_adds, drained_bytes >> 10, drained_removes,
                (unsigned long)residency.allocationCount, where[0], began_inflight, began_since_commit / 1e6, began_since_done / 1e6,
                atomic_load(&cb_inflight), tl_now() * 1e3);
    if (ns >= 20000000ull)
        fprintf(stderr, "winmac_metal: residency commit %.0f ms (%s): %lu added (%.1f MiB), %lu removed, %lu in the set\n", ns / 1e6, where,
                drained_adds, drained_bytes / 1048576.0, drained_removes, (unsigned long)residency.allocationCount);
    drained_adds = drained_removes = 0; drained_bytes = 0;
}
// Called with residency_lock held: applies the pending changes to the set.
static void drain_pending_residency(void)
{
    if (!res_queue_on()) return;
    NSMutableSet *adds; NSMutableArray *removes;
    os_unfair_lock_lock(&pend_lock);
    adds = pend_add; removes = pend_remove;
    pend_add = nil; pend_remove = nil;
    os_unfair_lock_unlock(&pend_lock);
    for (id<MTLAllocation> a in removes) [residency removeAllocation:a];
    for (id<MTLAllocation> a in adds) [residency addAllocation:a];
    if (adds.count || removes.count) residency_dirty = 1;
    if (commit_lines_on()) {
        drained_adds += adds.count; drained_removes += removes.count;
        for (id<MTLAllocation> a in adds) drained_bytes += a.allocatedSize;
    }
}
// Takes `allocation` out of the residency set (or out of the pending adds).
static void unresident(id<MTLAllocation> allocation)
{
    if (res_queue_on()) {
        os_unfair_lock_lock(&pend_lock);
        if ([pend_add containsObject:allocation]) {
            [pend_add removeObject:allocation];
        } else {
            if (!pend_remove) pend_remove = [NSMutableArray new];
            [pend_remove addObject:allocation];
        }
        os_unfair_lock_unlock(&pend_lock);
        return;
    }
    os_unfair_lock_lock(&residency_lock);
    [residency removeAllocation:allocation];
    residency_dirty = 1;
    os_unfair_lock_unlock(&residency_lock);
}
static dispatch_semaphore_t res_sem;
static _Atomic int res_pending, res_ready;
static void *res_worker(void *arg)
{
    (void)arg;
    pthread_setname_np("winmac-residency");
    for (;;) {
        dispatch_semaphore_wait(res_sem, DISPATCH_TIME_FOREVER);
        usleep(2000);
        atomic_store(&res_pending, 0);
        @autoreleasepool {
            os_unfair_lock_lock(&residency_lock);
            drain_pending_residency();
            if (residency_dirty) {
                u64 rc0 = ct_on() ? now_ns() : 0;
                u64 began = commit_begin();
                pace_residency(residency);
                if (keep_ms() || detach_on()) keep_resident();
                residency_dirty = 0;
                if (rc0) { atomic_fetch_add(&rs_ns[3], now_ns() - rc0); atomic_fetch_add(&rs_n[3], 1); }
                commit_took(began, "background");
            }
            os_unfair_lock_unlock(&residency_lock);
        }
    }
    return NULL;
}
static void res_kick(void)
{
    static int async = -1;
    if (async < 0) { const char *e = getenv("WINMAC_METAL_ASYNC_RESIDENCY"); async = e && strcmp(e, "0") != 0; }
    if (!async) return;
    if (atomic_exchange(&res_pending, 1)) return;
    static _Atomic int started;
    if (!atomic_exchange(&started, 1)) {
        res_sem = dispatch_semaphore_create(0);
        atomic_store(&res_ready, 1);
        pthread_t th;
        pthread_create(&th, NULL, res_worker, NULL);
        pthread_detach(th);
    }
    while (!atomic_load(&res_ready)) sched_yield();
    dispatch_semaphore_signal(res_sem);
}
static void make_resident(id<MTLAllocation> allocation)
{
    u64 t0 = ct_on() ? now_ns() : 0;
    if (res_queue_on()) {
        os_unfair_lock_lock(&pend_lock);
        u64 t1 = t0 ? now_ns() : 0;
        if (!pend_add) pend_add = [NSMutableSet new];
        [pend_add addObject:allocation];
        os_unfair_lock_unlock(&pend_lock);
        if (t0) {
            atomic_fetch_add(&rs_ns[0], t1 - t0); atomic_fetch_add(&rs_n[0], 1);
            atomic_fetch_add(&rs_ns[1], now_ns() - t1); atomic_fetch_add(&rs_n[1], 1);
        }
        res_kick();
        return;
    }
    os_unfair_lock_lock(&residency_lock);
    u64 t1 = t0 ? now_ns() : 0;
    [residency addAllocation:allocation];
    residency_dirty = 1;
    os_unfair_lock_unlock(&residency_lock);
    if (t0) {
        atomic_fetch_add(&rs_ns[0], t1 - t0); atomic_fetch_add(&rs_n[0], 1);
        atomic_fetch_add(&rs_ns[1], now_ns() - t1); atomic_fetch_add(&rs_n[1], 1);
    }
    res_kick();
}
