// Entries 4, 17 and 5: wrapping the title's memory, residency requests and releasing a handle.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// Wine implements MEM_WRITE_WATCH by keeping untouched pages at Mach
// VM_PROT_READ while VirtualQuery reports PAGE_READWRITE (and
// VirtualProtect(PAGE_READWRITE) leaves VPROT_WRITEWATCH pages
// VM_PROT_READ). On Apple Silicon, newBufferWithBytesNoCopy maps
// VM_PROT_READ pages read-only in the GPU MMU, so a GPU write there
// faults. Lift any writable-max read-only Mach subregions before
// wrapping so every page receives a read-write GPU mapping.
// Returns how many subregions it lifted.
static int lift_readonly(u64 va, u64 len)
{
    int lifted = 0;
    mach_vm_address_t cur = (mach_vm_address_t)va;
    mach_vm_address_t end = cur + (mach_vm_address_t)len;
    natural_t depth = 0;
    while (cur < end) {
        mach_vm_address_t reg_addr = cur;
        mach_vm_size_t reg_size = 0;
        vm_region_submap_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
        kern_return_t kr = mach_vm_region_recurse(mach_task_self(), &reg_addr, &reg_size, &depth,
                                                  (vm_region_recurse_info_t)&info, &count);
        if (kr != KERN_SUCCESS || reg_size == 0) break;
        if (info.is_submap) {
            depth++;
            continue;
        }
        if (reg_addr >= end) break;
        mach_vm_address_t seg_start = reg_addr > cur ? reg_addr : cur;
        mach_vm_address_t seg_end = reg_addr + reg_size;
        if (seg_end > end) seg_end = end;
        if (seg_end <= cur) break;
        if ((info.protection & VM_PROT_READ) && !(info.protection & VM_PROT_WRITE)
            && (info.max_protection & VM_PROT_WRITE)) {
            if (mach_vm_protect(mach_task_self(), seg_start, seg_end - seg_start, FALSE,
                                info.protection | VM_PROT_WRITE) == KERN_SUCCESS)
                lifted++;
        }
        cur = seg_end;
        depth = 0;
    }
    return lifted;
}

// 4: wraps PE memory [va, va + len) as a shared, untracked Metal buffer with
// no copy, and makes it resident. Both ends must be page-aligned. Called with
// `ok` 2 the buffer is made and not made resident: call 17 does that, before
// the first submission whose work reaches it (WINMAC_METAL_LAZY_RESIDENCY).
struct wrap_args { u64 va, len, ok, handle, gpu; };
enum { WRAP_RETRIES = 2 };
// WINMAC_METAL_CPU_TIMES=1: where a wrap's time goes (lifting the Mach protections, creating the buffer, making it resident).
static _Atomic u64 wrap_split_ns[3];
static NTSTATUS wrap(void *p)
{
    struct wrap_args *a = p;
    int deferred = a->ok == 2;
    a->ok = 0;
    const int split_on = ct_on();
    u64 wt0 = split_on ? now_ns() : 0, wt1 = 0, wt2 = 0;
    @autoreleasepool {
        lift_readonly(a->va, a->len);
        if (split_on) wt1 = now_ns();
        id<MTLBuffer> b = [device newBufferWithBytesNoCopy:(void *)(uintptr_t)a->va length:a->len
                                                    options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked
                                                deallocator:nil];
        // WINMAC_METAL_WRAP_RETRY=1: Wine's write watch can set pages read-only
        // again on another thread between the lift and the wrap, and newBufferWithBytesNoCopy then refuses the range,
        // whose views read nothing from then on. Lift again and retry, up to WRAP_RETRIES times, while a lift changes
        // something.
        static int retry_on = -1;
        if (retry_on < 0) { const char *e = getenv("WINMAC_METAL_WRAP_RETRY"); retry_on = e && atoi(e); }
        for (int k = 1; retry_on && !b && k <= WRAP_RETRIES; k++) {
            int lifted = lift_readonly(a->va, a->len);
            b = [device newBufferWithBytesNoCopy:(void *)(uintptr_t)a->va length:a->len
                                         options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked
                                     deallocator:nil];
            static _Atomic u64 retry_said;
            if (atomic_fetch_add(&retry_said, 1) < 16) {
                fprintf(stderr, "winmac_metal: wrap retry %d of %d (%d read-only subregions lifted again): %s\n",
                        k, WRAP_RETRIES, lifted, b ? "made" : "still refused");
            }
            if (!b && lifted == 0) break;
        }
        if (split_on) wt2 = now_ns();
        if (!b) {
            static _Atomic u64 refused;
            if (atomic_fetch_add(&refused, 1) < 4) say_memory("a refused wrap");
            return 0;
        }
        b.label = @"w";
        atomic_fetch_add(&mem_wrap, (long long)a->len);
        if (!deferred) make_resident(b);
        a->handle = hand_out(b);
        a->gpu = b.gpuAddress;
        a->ok = 1;
        if (split_on) {
            u64 wt3 = now_ns();
            atomic_fetch_add(&wrap_split_ns[0], wt1 - wt0);
            atomic_fetch_add(&wrap_split_ns[1], wt2 - wt1);
            atomic_fetch_add(&wrap_split_ns[2], wt3 - wt2);
        }
    }
    return 0;
}

// 17: makes a buffer wrapped without it (call 4 with `ok` 2) resident, and is back only when it is: the set is
// committed and asked to be resident here, not at the next submission. Work the GPU already has can reach the
// buffer the moment the caller names it (a page table entry is written in place), and one such submission failed
// with "Invalid Resource" when the buffer was only on the pending list. Making one resident that is already
// does nothing but that commit.
struct resident_args { u64 handle; };
static NTSTATUS resident(void *p)
{
    struct resident_args *a = p;
    @autoreleasepool {
        if (!a->handle) return 0;
        make_resident((id<MTLAllocation>)OBJ(a->handle));
        os_unfair_lock_lock(&residency_lock);
        drain_pending_residency();
        if (residency_dirty) {
            u64 began = commit_begin();
            pace_residency(residency);
            residency_dirty = 0;
            commit_took(began, "resident");
        }
        // Attached to the queue or not: what is in flight was prepared before this buffer was in the set.
        keep_resident();
        os_unfair_lock_unlock(&residency_lock);
    }
    return 0;
}

// 5: releases a handle (any object this library handed out); a buffer or
// texture also leaves the residency set.
static void prune_empty_tex_heaps(void);
static void keep_heaps(NSUInteger out[3]);
struct release_args { u64 handle; };
#include "shadow-blur.h"
// Bumped whenever a heap-backed texture is released or a texture heap is
// pruned, invalidating cached "heap too full" hints in `alloc_private_texture`.
static _Atomic u64 tex_heap_free_gen = 1;

static void conc_drop(u64 handle);
static NTSTATUS release_handle(void *p)
{
    struct release_args *a = p;
    conc_drop(a->handle);
    shadowRelease(a->handle);
    @autoreleasepool {
        id object = (__bridge_transfer id)(void *)(uintptr_t)a->handle;
        // Heap-backed resources stay resident via their owning MTLHeap and are
        // never added to or removed from the residency set individually.
        int from_heap = [object conformsToProtocol:@protocol(MTLResource)] && [(id<MTLResource>)object heap] != nil;
        int is_tex = [object conformsToProtocol:@protocol(MTLTexture)];
        if (!from_heap && [object conformsToProtocol:@protocol(MTLAllocation)]) {
            unresident(object);
        }
        if ([object conformsToProtocol:@protocol(MTLHeap)] && ((id<MTLHeap>)object).type == MTLHeapTypePlacement) {
            atomic_fetch_sub(&placed_heaps, 1);
            atomic_fetch_sub(&placed_heap_bytes, (long long)((id<MTLHeap>)object).size);
        }
        if (!from_heap) {
            if ([object conformsToProtocol:@protocol(MTLBuffer)]) {
                u64 n = ((id<MTLBuffer>)object).length;
                atomic_fetch_sub([((id<MTLBuffer>)object).label isEqualToString:@"w"] ? &mem_wrap : &mem_buf, (long long)n);
            } else if (is_tex && ((id<MTLTexture>)object).parentTexture == nil && ((id<MTLTexture>)object).buffer == nil) {
                atomic_fetch_sub(&mem_tex, (long long)((id<MTLTexture>)object).allocatedSize);
            }
        }
        object = nil;
        if (from_heap && is_tex) {
            atomic_fetch_add_explicit(&tex_heap_free_gen, 1, memory_order_release);
        }
        if (from_heap) {
            static _Atomic u64 heap_releases = 0;
            static _Atomic u64 last_prune_ns = 0;
            u64 now = now_ns(), last = atomic_load(&last_prune_ns);
            if ((atomic_fetch_add(&heap_releases, 1) & 255) == 255 || now - last > 1000000000ull) {
                atomic_store(&last_prune_ns, now);
                prune_empty_tex_heaps();
            }
        }
    }
    return 0;
}
