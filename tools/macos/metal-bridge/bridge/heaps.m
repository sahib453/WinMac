// The heap pools private textures and buffers come from, the memory budget, and the entries that report memory and place resources.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// Private texture heap pools: separate long-lived render/depth targets (64 MiB
// heaps) from streamed CPU-fed textures (32 MiB heaps) so transient loading
// textures never pin render-target heaps and empty heaps reclaim cleanly.
static os_unfair_lock tex_heap_lock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock buf_heap_lock = OS_UNFAIR_LOCK_INIT;
// Smaller texture heaps fragment less: a heap goes back to the system once its
// last texture dies, so 16 MiB heaps empty out far more often than 64 MiB ones.
// WINMAC_METAL_TEX_HEAP_MB overrides (default 16).
static NSUInteger tex_heap_bytes(void)
{
    static NSUInteger v;
    if (!v) { const char *e = getenv("WINMAC_METAL_TEX_HEAP_MB"); int mb = e ? atoi(e) : 16; v = (NSUInteger)(mb < 4 ? 4 : mb > 64 ? 64 : mb) << 20; }
    return v;
}
static const NSUInteger RT_HEAP_BYTES = 64ull << 20;
static const NSUInteger TEX_HEAP_MAX_ALLOC = 64ull << 20;

// Bytes of empty heaps given back since the start (the governor's line, entry 20).
static _Atomic u64 pruned_bytes;
static void prune_heap_pool_locked(NSMutableArray<id<MTLHeap>> *pool, NSUInteger keep)
{
    if (!pool || pool.count <= keep) return;
    int removed = 0;
    for (NSInteger k = (NSInteger)pool.count - 1; k >= 0 && pool.count > keep; k--) {
        id<MTLHeap> eh = pool[(NSUInteger)k];
        if (eh.usedSize == 0) {
            atomic_fetch_add(&pruned_bytes, (u64)eh.size);
            unresident(eh);
            [pool removeObjectAtIndex:(NSUInteger)k];
            removed = 1;
        }
    }
    if (removed && (pool == tex_heaps || pool == rt_heaps)) {
        atomic_fetch_add_explicit(&tex_heap_free_gen, 1, memory_order_release);
    }
}

// Memory policy (24 GB Macs): WINMAC_METAL_BUDGET_GB caps the device's
// allocated size. Above it, empty heaps are given back at once (keep 0) instead
// of staying resident. WINMAC_METAL_KEEP_HEAPS=<tex>,<rt>,<buf> sets how many
// empty heaps each pool keeps below the budget (default 2,1,2).
static double budget_gb(void)
{
    static double v = -1;
    if (v < 0) { const char *e = getenv("WINMAC_METAL_BUDGET_GB"); v = e ? atof(e) : 0; }
    return v;
}
// WINMAC_METAL_GOVERNOR=1: the target the layer aims to keep the device's allocated size under, in bytes, as the
// caller last gave it (entry 20); 0: none. Above it empty heaps are given back at once, as above the budget.
static _Atomic u64 governor_target;
static int over_budget(void)
{
    double b = budget_gb();
    u64 t = atomic_load(&governor_target);
    if (b <= 0 && !t) return 0;
    u64 now = device.currentAllocatedSize;
    return (b > 0 && now / 1073741824.0 > b) || (t && now > t);
}
static void keep_heaps(NSUInteger out[3])
{
    static NSUInteger k[3] = {2, 1, 2};
    static int init;
    if (!init) {
        init = 1;
        const char *e = getenv("WINMAC_METAL_KEEP_HEAPS");
        if (e) sscanf(e, "%lu,%lu,%lu", (unsigned long *)&k[0], (unsigned long *)&k[1], (unsigned long *)&k[2]);
    }
    int over = over_budget();
    for (int i = 0; i < 3; i++) out[i] = over ? 0 : k[i];
}

static void prune_empty_tex_heaps(void)
{
    static _Atomic u64 last_say;
    if (getenv("WINMAC_METAL_MEMLOG")) {
        u64 n = now_ns(), l = atomic_load(&last_say);
        if (n - l > 5000000000ull) { atomic_store(&last_say, n); say_memory("periodic"); }
    }
    NSUInteger keep[3];
    keep_heaps(keep);
    os_unfair_lock_lock(&tex_heap_lock);
    prune_heap_pool_locked(tex_heaps, keep[0]);
    prune_heap_pool_locked(rt_heaps, keep[1]);
    os_unfair_lock_unlock(&tex_heap_lock);
    os_unfair_lock_lock(&buf_heap_lock);
    prune_heap_pool_locked(buf_heaps, keep[2]);
    os_unfair_lock_unlock(&buf_heap_lock);
}

// WINMAC_METAL_TEX_HEAP_CACHE (default off; "1" enables): 512-slot 2-way cache
// of per-heap `maxAvailableSizeWithAlignment:` upper bounds, invalidated by
// `tex_heap_free_gen` when any heap-backed texture is released or pruned, plus
// unlocked new-heap creation.
static int tex_heap_cache_on(void)
{
    static int v = -1;
    if (v < 0) {
        const char *e = getenv("WINMAC_METAL_TEX_HEAP_CACHE");
        v = (e && strcmp(e, "1") == 0) ? 1 : 0;
    }
    return v;
}

#define TEX_HINT_SLOTS 512u
struct tex_heap_hint {
    uintptr_t heap_ptr;
    NSUInteger align;
    u64 free_gen;
    NSUInteger max_avail;
};
static struct tex_heap_hint tex_hints[TEX_HINT_SLOTS];

static inline NSUInteger tex_hint_idx(uintptr_t heap_ptr, NSUInteger align)
{
    return ((NSUInteger)(heap_ptr >> 6) ^ (NSUInteger)(heap_ptr >> 15) ^ (align * 2654435761u)) & (TEX_HINT_SLOTS - 1u);
}

static inline int tex_hint_skip_locked(uintptr_t heap_ptr, NSUInteger align, u64 cur_gen, NSUInteger need_size)
{
    NSUInteger idx = tex_hint_idx(heap_ptr, align);
    for (NSUInteger w = 0; w < 2; w++) {
        struct tex_heap_hint *e = &tex_hints[idx ^ w];
        if (e->heap_ptr == heap_ptr && e->align == align && e->free_gen == cur_gen) {
            return e->max_avail < need_size;
        }
    }
    return 0;
}

static inline void tex_hint_record_locked(uintptr_t heap_ptr, NSUInteger align, u64 cur_gen, NSUInteger avail)
{
    NSUInteger idx = tex_hint_idx(heap_ptr, align);
    struct tex_heap_hint *a = &tex_hints[idx];
    struct tex_heap_hint *b = &tex_hints[idx ^ 1u];
    struct tex_heap_hint *dst;
    if (a->heap_ptr == heap_ptr && a->align == align) {
        dst = a;
    } else if (b->heap_ptr == heap_ptr && b->align == align) {
        dst = b;
    } else if (a->free_gen != cur_gen) {
        dst = a;
    } else if (b->free_gen != cur_gen) {
        dst = b;
    } else {
        dst = a;
    }
    dst->heap_ptr = heap_ptr;
    dst->align = align;
    dst->free_gen = cur_gen;
    dst->max_avail = avail;
}

static inline void tex_hint_invalidate_locked(uintptr_t heap_ptr, NSUInteger align)
{
    NSUInteger idx = tex_hint_idx(heap_ptr, align);
    for (NSUInteger w = 0; w < 2; w++) {
        struct tex_heap_hint *e = &tex_hints[idx ^ w];
        if (e->heap_ptr == heap_ptr && e->align == align) {
            e->free_gen = 0;
        }
    }
}

static id<MTLTexture> alloc_private_texture(MTLTextureDescriptor *d)
{
    MTLSizeAndAlign sa = [device heapTextureSizeAndAlignWithDescriptor:d];
    if (sa.size == 0 || sa.size > TEX_HEAP_MAX_ALLOC) return nil;
    int is_rt = (d.usage & MTLTextureUsageRenderTarget) != 0;
    int use_cache = tex_heap_cache_on();
    os_unfair_lock_lock(&tex_heap_lock);
    if (!tex_heaps) tex_heaps = [NSMutableArray new];
    if (!rt_heaps) rt_heaps = [NSMutableArray new];
    NSMutableArray<id<MTLHeap>> *pool = is_rt ? rt_heaps : tex_heaps;
    NSUInteger heap_bytes = is_rt ? RT_HEAP_BYTES : tex_heap_bytes();
    id<MTLTexture> t = nil;
    NSUInteger count = pool.count;
    u64 cur_gen = use_cache ? atomic_load_explicit(&tex_heap_free_gen, memory_order_acquire) : 0;
    // First-fit from oldest heap so long-lived textures pack into early heaps
    // and newer heaps empty out cleanly after loading bursts.
    for (NSUInteger k = 0; k < count; k++) {
        id<MTLHeap> h = pool[k];
        uintptr_t hp = (uintptr_t)(__bridge void *)h;
        if (use_cache && tex_hint_skip_locked(hp, sa.align, cur_gen, sa.size)) {
            continue;
        }
        NSUInteger avail = [h maxAvailableSizeWithAlignment:sa.align];
        if (avail >= sa.size) {
            t = [h newTextureWithDescriptor:d];
            if (t) {
                if (use_cache) tex_hint_invalidate_locked(hp, sa.align);
                break;
            }
            if (use_cache) tex_hint_record_locked(hp, sa.align, cur_gen, sa.size - 1);
        } else if (use_cache) {
            tex_hint_record_locked(hp, sa.align, cur_gen, avail);
        }
    }
    if (t) {
        os_unfair_lock_unlock(&tex_heap_lock);
        return t;
    }
    { NSUInteger kp[3]; keep_heaps(kp); prune_heap_pool_locked(pool, is_rt ? kp[1] : kp[0]); }
    NSUInteger new_size = sa.size > heap_bytes ? sa.size : heap_bytes;
    if (!use_cache) {
        MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
        hd.type = MTLHeapTypeAutomatic;
        hd.storageMode = MTLStorageModePrivate;
        hd.cpuCacheMode = MTLCPUCacheModeDefaultCache;
        hd.hazardTrackingMode = MTLHazardTrackingModeUntracked;
        hd.size = new_size;
        id<MTLHeap> h = [device newHeapWithDescriptor:hd];
        if (h) {
            make_resident(h);
            [pool addObject:h];
            t = [h newTextureWithDescriptor:d];
        }
        os_unfair_lock_unlock(&tex_heap_lock);
        return t;
    }
    os_unfair_lock_unlock(&tex_heap_lock);

    // Allocate the new Metal heap and make it resident outside `tex_heap_lock`
    // so concurrent texture allocations on other threads do not stall.
    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.type = MTLHeapTypeAutomatic;
    hd.storageMode = MTLStorageModePrivate;
    hd.cpuCacheMode = MTLCPUCacheModeDefaultCache;
    hd.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    hd.size = new_size;
    id<MTLHeap> h = [device newHeapWithDescriptor:hd];
    if (h) {
        make_resident(h);
        t = [h newTextureWithDescriptor:d];
        os_unfair_lock_lock(&tex_heap_lock);
        [pool addObject:h];
        os_unfair_lock_unlock(&tex_heap_lock);
    }
    return t;
}

// 20: the device's memory, asked once a frame by the governor (WINMAC_METAL_GOVERNOR=1, winmac-gpu
// metal/governor.rs): what is allocated now and the working set macOS recommends. `target` (in) is what the caller
// aims to stay under, 0 for none: above it the empty heaps of every pool are given back here and at every release.
// With `detail` set the pools' sizes and what is used of them are counted too (a walk of every heap: the caller
// asks for it once a minute), and `resident` is the residency set's allocated size: what of `allocated` is outside it
// (wrapped title memory nothing has used yet, and what the set leaves out) is said in the governor's line and still
// counted as use. `pruned` is the bytes of empty heaps given back since the start.
struct memory_args { u64 target, detail, allocated, working_set, pruned, tex, tex_used, rt, rt_used, buf, buf_used, resident; };
static void pool_bytes_locked(NSMutableArray<id<MTLHeap>> *pool, u64 *size, u64 *used)
{
    u64 t = 0, u = 0;
    for (id<MTLHeap> h in pool) { t += h.size; u += h.usedSize; }
    *size = t;
    *used = u;
}
static NTSTATUS memory(void *p)
{
    struct memory_args *a = p;
    @autoreleasepool {
        if (!device) return 0;
        atomic_store(&governor_target, a->target);
        a->allocated = device.currentAllocatedSize;
        a->working_set = device.recommendedMaxWorkingSetSize;
        if (a->target && a->allocated > a->target) prune_empty_tex_heaps();
        a->pruned = atomic_load(&pruned_bytes);
        if (a->detail) {
            os_unfair_lock_lock(&tex_heap_lock);
            pool_bytes_locked(tex_heaps, &a->tex, &a->tex_used);
            pool_bytes_locked(rt_heaps, &a->rt, &a->rt_used);
            os_unfair_lock_unlock(&tex_heap_lock);
            os_unfair_lock_lock(&buf_heap_lock);
            pool_bytes_locked(buf_heaps, &a->buf, &a->buf_used);
            os_unfair_lock_unlock(&buf_heap_lock);
            os_unfair_lock_lock(&residency_lock);
            a->resident = residency.allocatedSize;
            os_unfair_lock_unlock(&residency_lock);
        }
    }
    return 0;
}

// 21: the title's alias pool as a placement heap (WINMAC_METAL_ALIAS_SHARE=1, winmac-gpu metal/poolheap.rs). By `op`:
// 0: the size and alignment a private texture of the description takes in a heap (`size`, `align` out; size 0: not
//    one a heap can hold);
// 1: a private placement heap of `size` bytes, made resident (`handle` out), given back when its handle and the
//    handles of every texture in it are released;
// 2: a texture of the description placed in `heap` at `offset` (`handle`, `resource_id` out). Metal has two textures
//    whose ranges overlap share that memory ("implicitly aliased"): what one holds is undefined once the other is
//    written. The caller keeps the offset on `align` and the range inside the heap.
static int format_supports_shader_atomic(MTLPixelFormat fmt)
{
    switch (fmt) {
    case MTLPixelFormatR32Uint:
    case MTLPixelFormatR32Sint:
        return 1;
    case MTLPixelFormatRG32Uint:
    case MTLPixelFormatRG32Sint:
        return winmac_family(device) >= 1009;
    default:
        return 0;
    }
}

static MTLTextureUsage sanitize_texture_usage(MTLTextureUsage u, MTLPixelFormat fmt, NSUInteger samples)
{
    const MTLTextureUsage kAtomic = (MTLTextureUsage)0x20;
    if (u & kAtomic) {
        int ok_atomic = 0;
        if (@available(macOS 14.0, *)) {
            ok_atomic = samples == 1 && format_supports_shader_atomic(fmt);
        }
        if (!ok_atomic) u &= ~kAtomic;
    }
    return u;
}

struct placed_args { u64 op, heap, offset, size, align, type, format, width, height, depth, layers, levels, samples, usage, ok, handle, resource_id; };
static NTSTATUS placed(void *p)
{
    struct placed_args *a = p;
    @autoreleasepool {
        if (!device) return 0;
        if (a->op == 1) {
            MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
            hd.type = MTLHeapTypePlacement;
            hd.storageMode = MTLStorageModePrivate;
            hd.cpuCacheMode = MTLCPUCacheModeDefaultCache;
            hd.hazardTrackingMode = MTLHazardTrackingModeUntracked;
            hd.size = a->size;
            id<MTLHeap> h = [device newHeapWithDescriptor:hd];
            if (!h) return 0;
            h.label = @"alias pool";
            atomic_fetch_add(&placed_heaps, 1);
            atomic_fetch_add(&placed_heap_bytes, (long long)h.size);
            make_resident(h);
            a->size = h.size;
            a->handle = hand_out(h);
            a->ok = 1;
            return 0;
        }
        MTLTextureDescriptor *d = [MTLTextureDescriptor new];
        d.textureType = (MTLTextureType)a->type;
        d.pixelFormat = (MTLPixelFormat)a->format;
        d.width = a->width;
        d.height = a->height;
        d.depth = a->depth ? a->depth : 1;
        d.arrayLength = a->layers ? a->layers : 1;
        d.mipmapLevelCount = a->levels ? a->levels : 1;
        d.sampleCount = a->samples ? a->samples : 1;
        d.usage = sanitize_texture_usage((MTLTextureUsage)a->usage, d.pixelFormat, d.sampleCount);
        d.storageMode = MTLStorageModePrivate;
        d.cpuCacheMode = MTLCPUCacheModeDefaultCache;
        d.hazardTrackingMode = MTLHazardTrackingModeUntracked;
        MTLSizeAndAlign sa = [device heapTextureSizeAndAlignWithDescriptor:d];
        a->size = sa.size;
        a->align = sa.align;
        if (a->op == 0) { a->ok = sa.size != 0; return 0; }
        if (a->op != 2 || !a->heap || sa.size == 0 || sa.align == 0) return 0;
        id<MTLHeap> h = OBJ(a->heap);
        if (h.type != MTLHeapTypePlacement || a->offset % sa.align || a->offset + sa.size > h.size) return 0;
        id<MTLTexture> t = [h newTextureWithDescriptor:d offset:a->offset];
        if (!t) return 0;
        a->resource_id = t.gpuResourceID._impl;
        a->handle = hand_out(t);
        a->ok = 1;
    }
    return 0;
}
