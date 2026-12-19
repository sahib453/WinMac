// Entry 6: compute pipelines.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// 6: a compute pipeline from a DXIL container that carries its root
// signature; `threads` is its thread-group size.
struct pipeline_args { u64 kind, dxil, len, ok, handle, threads_x, threads_y, threads_z, convert_us, build_us; char err[256]; };
// The blit option that moves a combined depth-stencil texture's depth plane
// to or from a buffer (Metal refuses such a blit without one); none for any
// other texture (WINMAC_METAL_DEPTH_PLANE_COPY).
static MTLBlitOption depth_plane_option(id<MTLTexture> t)
{
    switch (t.pixelFormat) {
    case MTLPixelFormatDepth32Float_Stencil8:
    case MTLPixelFormatDepth24Unorm_Stencil8:
        return MTLBlitOptionDepthFromDepthStencil;
    default:
        return MTLBlitOptionNone;
    }
}

// WINMAC_METAL_CONCURRENT_PIPES=<fnv,fnv,...> (the FNV-1a hashes `WINMAC_METAL_GPU_TIMES=1` logs for each
// compute pipeline): runs of dispatches of these pipelines go to a concurrent encoder instead of the serial one
// (their dispatches may overlap; the title's own barriers still apply, and the encoders stay ordered by fences).
// Only for pipelines whose dispatches write independent cells; off by default.
// A released handle's address is reused by later objects, so release drops it from the list.
static u64 conc_handles[64];
static int conc_n;
static os_unfair_lock conc_lock = OS_UNFAIR_LOCK_INIT;
static int conc_pipe(u64 handle)
{
    int found = 0;
    os_unfair_lock_lock(&conc_lock);
    for (int i = 0; i < conc_n; i++) if (conc_handles[i] == handle) found = 1;
    os_unfair_lock_unlock(&conc_lock);
    return found;
}
static void conc_drop(u64 handle)
{
    if (!conc_n) return;
    os_unfair_lock_lock(&conc_lock);
    for (int i = 0; i < conc_n; i++) if (conc_handles[i] == handle) { conc_handles[i] = conc_handles[--conc_n]; break; }
    os_unfair_lock_unlock(&conc_lock);
}

#include "hair-exchange.h"

static NTSTATUS make_pipeline(void *p)
{
    struct pipeline_args *a = p;
    only_cached = (a->kind & ONLY_CACHED) != 0;
    int warm_ir = (a->kind & WARM_IR_ONLY) != 0;
    not_cached = 0;
    a->kind &= ~(ONLY_CACHED | WARM_IR_ONLY);
    if (a->kind != 0) {
        SAY(a->err, "pipeline kind %llu: use the graphics entry", a->kind);
        return 0;
    }
    @autoreleasepool {
        u64 t = now_ns();
        NSString *json = nil;
        struct converted_fn cfn = {0};
        id<MTLFunction> function = convert_as_ex(a->dxil, a->len, PLAIN, NULL, 0, a->err, sizeof(a->err), &json, &cfn);
        a->convert_us = (now_ns() - t) / 1000;
        if (!function) {
            a->ok = not_cached ? 2 : 0;
            return 0;
        }
        if (warm_ir) {
            a->handle = 0;
            a->ok = 1;
            return 0;
        }
        three(json, "tg_size", &a->threads_x);
        t = now_ns();
        NSError *error = nil;
        id<MTLComputePipelineState> pipeline = nil;
        if (@available(macOS 26.0, *)) {
            if (!prebuild_mode() && a->len == 281460 && a->threads_x == 8 && a->threads_y == 8 && a->threads_z == 1) {
                pipeline = exchangePipeline((const void *)(uintptr_t)a->dxil);
                // A cache-only probe must leave the variant pending for first use.
                if (not_cached) {
                    a->ok = 2;
                    return 0;
                }
            }
        }
        u64 tx = a->threads_x, ty = a->threads_y ? a->threads_y : 1, tz = a->threads_z ? a->threads_z : 1;
        u64 cthreads = tx * ty * tz;
        int mtl4_transient_fail = 0;
#if WINMAC_HAVE_MTL4
        if (!pipeline && mtl4_compiler_active && mtl4_compilers[ARCHIVE_KIND_COMPUTE][0]) {
            if (@available(macOS 26.0, *)) {
                MTL4ComputePipelineDescriptor *d4 = [MTL4ComputePipelineDescriptor new];
                d4.computeFunctionDescriptor = mtl4_fn_desc(&cfn);
                if (cthreads > 0 && cthreads <= 1024) {
                    d4.maxTotalThreadsPerThreadgroup = (NSUInteger)cthreads;
                    if ((cthreads & 31) == 0) d4.threadGroupSizeIsMultipleOfThreadExecutionWidth = YES;
                }
                apply_compute_hints(d4, tx, ty, tz);
                int has_arc = use_mtl4_archive_kind(ARCHIVE_KIND_COMPUTE);
                if (has_arc) pipeline = mtl4_lookup_compute_archive(d4);
                if (pipeline) {
                    atomic_fetch_add(&archive_hits, 1);
                } else {
                    if (has_arc) atomic_fetch_add(&archive_misses, 1);
                    MTL4CompilerTaskOptions *opts4 = nil;
                    if (has_arc) {
                        opts4 = [MTL4CompilerTaskOptions new];
                        opts4.lookupArchives = read_mtl4_archives_by_kind[ARCHIVE_KIND_COMPUTE];
                    }
                    __block int compiled_slot = 0;
                    __block u64 dirty_after = 0;
                    pipeline = compile_with_retry("compute-mtl4", &error, ^id(NSError **e) {
                        int s = mtl4_acquire_slot_rdlock(ARCHIVE_KIND_COMPUTE);
                        id<MTL4Compiler> comp4 = mtl4_compilers[ARCHIVE_KIND_COMPUTE][s];
                        id<MTLComputePipelineState> pso = [comp4 newComputePipelineStateWithDescriptor:d4 compilerTaskOptions:opts4 error:e];
                        if (pso && mtl4_serializers[ARCHIVE_KIND_COMPUTE][s]) {
                            compiled_slot = s;
                            dirty_after = atomic_fetch_add_explicit(&mtl4_slot_dirty[ARCHIVE_KIND_COMPUTE][s], 1, memory_order_acq_rel) + 1;
                        }
                        pthread_rwlock_unlock(&mtl4_slot_rwlock[ARCHIVE_KIND_COMPUTE][s]);
                        return pso;
                    });
                    if (pipeline) {
                        atomic_fetch_add(&archive_added, 1);
                        if (dirty_after) schedule_mtl4_archive_flush(ARCHIVE_KIND_COMPUTE, compiled_slot, dirty_after);
                    } else if (is_transient_compiler_error(error)) {
                        mtl4_transient_fail = 1;
                    } else {
                        static _Atomic u64 mtl4_c_fb;
                        if (atomic_fetch_add(&mtl4_c_fb, 1) < 8)
                            fprintf(stderr, "winmac_metal: MTL4Compiler compute failed (%s); falling back to Metal 3\n",
                                    error.localizedDescription.UTF8String ?: "?");
                        error = nil;
                    }
                }
            }
        }
#endif
        if (!pipeline && !mtl4_transient_fail) {
            MTLComputePipelineDescriptor *cd = [MTLComputePipelineDescriptor new];
            cd.computeFunction = function;
            if (cthreads > 0 && cthreads <= 1024) {
                cd.maxTotalThreadsPerThreadgroup = (NSUInteger)cthreads;
                if ((cthreads & 31) == 0) cd.threadGroupSizeIsMultipleOfThreadExecutionWidth = YES;
            }
            apply_compute_hints(cd, tx, ty, tz);
            if (!mtl4_compiler_active && use_binary_archive_kind(ARCHIVE_KIND_COMPUTE)) {
                cd.binaryArchives = read_archives_by_kind[ARCHIVE_KIND_COMPUTE];
                pipeline = [device newComputePipelineStateWithDescriptor:cd options:MTLPipelineOptionFailOnBinaryArchiveMiss reflection:nil error:nil];
            }
            if (pipeline) {
                atomic_fetch_add(&archive_hits, 1);
            } else {
                if (!mtl4_compiler_active && use_binary_archive_kind(ARCHIVE_KIND_COMPUTE)) atomic_fetch_add(&archive_misses, 1);
                cd.binaryArchives = nil;
                if (!mtl4_compiler_active && prebuild_mode() && archive_write_enabled()) {
                    if (!prebuild_archive_add(ARCHIVE_KIND_COMPUTE, "compute",
                        ^BOOL(id<MTLBinaryArchive> wa, NSError **e) {
                            return [wa addComputePipelineFunctionsWithDescriptor:cd error:e];
                        }, &error)) {
                        SAY(a->err, "pipeline: %s", error.localizedDescription.UTF8String ?: "?");
                        return 0;
                    }
                    a->build_us = (now_ns() - t) / 1000;
                    a->handle = 0;
                    a->ok = 1;
                    return 0;
                }
                pipeline = compile_with_retry("compute", &error, ^id(NSError **e) {
                    return [device newComputePipelineStateWithDescriptor:cd options:MTLPipelineOptionNone reflection:nil error:e];
                });
                if (pipeline && !mtl4_compiler_active) {
                    atomic_fetch_add(&archive_added, 1);
                    enqueue_archive_add(ARCHIVE_KIND_COMPUTE, ^(id<MTLBinaryArchive> wa, NSString *wp) {
                        NSError *e = nil;
                        if (![wa addComputePipelineFunctionsWithDescriptor:cd error:&e])
                            archive_warn(&archive_add_failures, "compute pipeline registration", wp, e.localizedDescription.UTF8String);
                    });
                }
            }
        }
        a->build_us = (now_ns() - t) / 1000;
        if (!pipeline) {
            SAY(a->err, "pipeline: %s", error.localizedDescription.UTF8String ?: "?");
            return 0;
        }
        if (mtl4_compiler_active && prebuild_mode()) {
            a->handle = 0;
            a->ok = 1;
            return 0;
        }
        a->handle = hand_out(pipeline);
        const char *conc_list = getenv("WINMAC_METAL_CONCURRENT_PIPES");
        const char *shadow = a->len == 3860 && a->threads_x == 8 && a->threads_y == 8 &&
                             a->threads_z == 1 ? getenv("WINMAC_SHADOW_26") : NULL;
        BOOL blur = shadow && !strcmp(shadow, "1");
        if (blur || conc_list || getenv("WINMAC_METAL_GPU_TIMES")) {
            u64 h = 1469598103934665603ull;
            for (u64 i = 0; i < a->len; i++) h = (h ^ ((const unsigned char *)(uintptr_t)a->dxil)[i]) * 1099511628211ull;
            if (blur) shadowPrepare(device, a->handle, h);
            if (getenv("WINMAC_METAL_GPU_TIMES"))
                fprintf(stderr, "winmac_metal: compute pipeline %#llx dxil %llu bytes fnv %016llx\n", a->handle, a->len, h);
            char hex[17];
            snprintf(hex, sizeof hex, "%016llx", h);
            if (conc_list && strcasestr(conc_list, hex) && conc_n < 64) {
                os_unfair_lock_lock(&conc_lock);
                conc_handles[conc_n++] = a->handle;
                os_unfair_lock_unlock(&conc_lock);
                fprintf(stderr, "winmac_metal: pipeline %#llx (fnv %s) dispatches concurrently (WINMAC_METAL_CONCURRENT_PIPES)\n", a->handle, hex);
            }
        }
        a->ok = 1;
    }
    return 0;
}
