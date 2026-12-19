// What every part uses: the clock, handles, the PE words for errors and GPU time, and the memory summary.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

static _Atomic u64 *error_word;
// Nanoseconds the GPU spent running command buffers, summed.
static _Atomic u64 *gpu_word;

static u64 now_ns(void)
{
    static mach_timebase_info_data_t base;
    if (!base.denom) mach_timebase_info(&base);
    return mach_absolute_time() * base.numer / base.denom;
}

#define SAY(field, ...) snprintf(field, sizeof(field), __VA_ARGS__)
#define OBJ(handle) ((__bridge id)(void *)(uintptr_t)(handle))

static u64 hand_out(id object) { return (u64)(uintptr_t)(__bridge_retained void *)object; }

// Bytes held outside the heap pools, by kind: wrapped title memory, standalone
// buffers and standalone textures. Printed by say_memory.
static _Atomic long long mem_wrap, mem_buf, mem_tex;
static NSMutableArray<id<MTLHeap>> *tex_heaps, *rt_heaps, *buf_heaps;
static double pool_used;
static double pool_gib(NSMutableArray<id<MTLHeap>> *pool, int *n)
{
    double t = 0, u = 0;
    *n = (int)pool.count;
    for (id<MTLHeap> h in pool) { t += h.size; u += h.usedSize; }
    pool_used = u / 1073741824.0;
    return t / 1073741824.0;
}

// GPU memory and residency summary, reported on GPU errors and refused wraps.
// The alias pool's placement heaps alive now and their bytes (entry 21; WINMAC_METAL_ALIAS_SHARE).
static _Atomic long long placed_heaps, placed_heap_bytes;
static id<MTLBuffer> rt_diag_buf;
static void say_memory(const char *when)
{
    int nt = 0, nr = 0, nb = 0;
    double gt = pool_gib(tex_heaps, &nt), ut = pool_used, gr = pool_gib(rt_heaps, &nr), ur = pool_used, gb = pool_gib(buf_heaps, &nb), ub = pool_used;
    fprintf(stderr, "winmac_metal: by kind: wraps %.2f GiB, buffers %.2f GiB, textures %.2f GiB, tex heaps %d (%.2f GiB, %.2f used), rt heaps %d (%.2f GiB, %.2f used), buf heaps %d (%.2f GiB, %.2f used)\n",
            mem_wrap / 1073741824.0, mem_buf / 1073741824.0, mem_tex / 1073741824.0, nt, gt, ut, nr, gr, ur, nb, gb, ub);
    if (atomic_load(&placed_heaps))
        fprintf(stderr, "winmac_metal: alias pool heaps %lld (%.2f GiB)\n", atomic_load(&placed_heaps), atomic_load(&placed_heap_bytes) / 1073741824.0);
    os_unfair_lock_lock(&residency_lock);
    u64 resident = residency.allocatedSize, count = residency.allocationCount;
    os_unfair_lock_unlock(&residency_lock);
    fprintf(stderr, "winmac_metal: memory at %s: device %.1f GiB allocated of %.1f GiB working set; residency set %.1f GiB in %llu allocations\n",
            when, device.currentAllocatedSize / 1073741824.0, device.recommendedMaxWorkingSetSize / 1073741824.0,
            resident / 1073741824.0, count);
    if (rt_diag_buf) {
        const uint32_t *rd = (const uint32_t *)rt_diag_buf.contents;
        if (rd[0] || rd[1] || rd[2] || rd[3] || rd[4] || rd[5]) {
            fprintf(stderr, "winmac_metal: rt sanitize (total): plain16_oob=%u plain32_oob=%u bad_quant=%u packed_oob=%u bad_float3=%u bad_tri_inf_huge=%u\n",
                    rd[0], rd[1], rd[2], rd[3], rd[4], rd[5]);
        }
    }
}

// WINMAC_METAL_CPU_TIMES=1: time spent waiting for the residency lock and adding in make_resident, and committing the set in submit.
static _Atomic u64 rs_ns[4], rs_n[4];
static int ct_on(void)
{
    static dispatch_once_t once;
    static int on;
    dispatch_once(&once, ^{ on = getenv("WINMAC_METAL_CPU_TIMES") != NULL; });
    return on;
}
