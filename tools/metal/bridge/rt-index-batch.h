#ifndef WINMAC_RT_INDEX_BATCH_H
#define WINMAC_RT_INDEX_BATCH_H
#include <stdint.h>

// One row of the grid per geometry. Offsets are bytes from the two bound buffers.
// Each thread writes three words, including the zero half of a final odd pair.
enum { RT_INDEX_CAP = 64, RT_INDEX_MAX_GROUPS = 16384, RT_INDEX_LIMIT = RT_INDEX_MAX_GROUPS * 256 };
typedef struct { uint32_t src, dst, count, most; } RtIndexJob;
_Static_assert(sizeof(RtIndexJob) == 16, "MSL index job stride");
typedef struct { unsigned jobs, width, groups; uint64_t end; } RtIndexPlan;

static inline RtIndexPlan rt_index_plan(const uint64_t *w, uint64_t words, uint64_t src_bytes,
                                        uint64_t dst_bytes, uint64_t available, RtIndexJob *out)
{
    RtIndexPlan p = {0};
    if (words < 20 || (w[1] != 2 && w[1] != 3) || !w[2] || !w[4] || w[2] == w[4]) return p;
    const uint64_t *first = w;
    unsigned pair = w[1] == 2, peak = 0, total = 0;
    while (words >= 10 && p.jobs < RT_INDEX_CAP && available >= sizeof(*out)) {
        if (w[0] != (32u | (10u << 16)) || w[1] != first[1] || w[2] != first[2] || w[4] != first[4] ||
            w[2] == w[9] || w[4] == w[9] || w[3] > UINT32_MAX || w[5] > UINT32_MAX ||
            !w[6] || w[6] > RT_INDEX_LIMIT || w[7] > UINT32_MAX || w[8] > UINT32_MAX ||
            w[3] % (4u >> pair) || w[5] % 4 || w[5] < p.end) break;
        unsigned units = ((unsigned)w[6] + pair) >> pair;
        // A partial last source word reads as zero in the original shader. Leave it there.
        uint64_t read = (w[3] + (12u >> pair) * w[6] + 3) & ~3ull;
        uint64_t end = w[5] + 12u * units;
        if (read > src_bytes || read > UINT32_MAX || end > dst_bytes || end > UINT32_MAX) break;
        unsigned next = units > peak ? units : peak;
        // Bound the whole grid so short runs can still include long rows.
        // Before group rounding, keep at least a quarter of a wide grid busy.
        if (next > 256) {
            unsigned rows = p.jobs + 1;
            if (rows * ((next + 255) / 256) > RT_INDEX_MAX_GROUPS ||
                rows * next > 4u * (total + units)) break;
        }
        total += units;
        out[p.jobs++] = (RtIndexJob){(uint32_t)w[3], (uint32_t)w[5], (uint32_t)w[6], (uint32_t)w[8]};
        p.end = end;
        peak = next;
        available -= sizeof(*out);
        words -= 10;
        w += 10;
    }
    if (p.jobs < 2) return (RtIndexPlan){0};
    // Round to a SIMD group. Long rows use multiple groups without extra descriptors.
    p.width = peak > 256 ? 256 : (peak + 31u) & ~31u;
    p.groups = (peak + p.width - 1) / p.width;
    return p;
}

static const char *const RT_INDEX_BATCH_SOURCE =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct Job { uint src, dst, count, most; };\n"
    "static inline uint3 checked(uint3 v, uint most, device atomic_uint *d) {\n"
    "    if (most && any(v >= uint3(most))) {\n"
    "        atomic_fetch_add_explicit(d, 1u, memory_order_relaxed);\n"
    "        return uint3(0);\n"
    "    }\n"
    "    return v;\n"
    "}\n"
    "kernel void rt_index_batch16(const device uchar *src [[buffer(0)]], device uchar *out [[buffer(1)]],\n"
    "    constant Job *jobs [[buffer(2)]], device atomic_uint *diag [[buffer(3)]], uint2 p [[thread_position_in_grid]]) {\n"
    "    Job j = jobs[p.y];\n"
    "    uint t = 2 * p.x;\n"
    "    if (t >= j.count) return;\n"
    "    const device packed_ushort3 *in = (const device packed_ushort3 *)(src + j.src);\n"
    "    uint3 a = checked(uint3(in[t]), j.most, diag), b = 0;\n"
    "    if (t + 1 < j.count) b = checked(uint3(in[t + 1]), j.most, diag);\n"
    "    device uint *dst = (device uint *)(out + j.dst) + 3 * p.x;\n"
    "    dst[0] = a.x | (a.y << 16);\n"
    "    dst[1] = a.z | (b.x << 16);\n"
    "    dst[2] = b.y | (b.z << 16);\n"
    "}\n"
    "kernel void rt_index_batch32(const device uchar *src [[buffer(0)]], device uchar *out [[buffer(1)]],\n"
    "    constant Job *jobs [[buffer(2)]], device atomic_uint *diag [[buffer(3)]], uint2 p [[thread_position_in_grid]]) {\n"
    "    Job j = jobs[p.y];\n"
    "    if (p.x >= j.count) return;\n"
    "    uint3 v = uint3(((const device packed_uint3 *)(src + j.src))[p.x]);\n"
    "    ((device packed_uint3 *)(out + j.dst))[p.x] = packed_uint3(checked(v, j.most, diag + 1));\n"
    "}\n";

#ifdef WINMAC_HAVE_RT_DIAG
_Static_assert(K_RT_DECODE == 32, "index batch stream header");

static int rt_index_batch_on(void)
{
    static dispatch_once_t once;
    static int enabled;
    dispatch_once(&once, ^{
        const char *v = getenv("WINMAC_METAL_RT_INDEX_BATCH");
        if (!v || strcmp(v, "1")) return;
        const char *plain = getenv("WINMAC_METAL_RT_CLAMP_PLAIN");
        enabled = (!plain || strcmp(plain, "0")) && device.hasUnifiedMemory && device.supportsRaytracing &&
                  !getenv("WINMAC_METAL_CAPTURE") && !getenv("MTL_CAPTURE_ENABLED") && !error_encoders();
    });
    return enabled;
}

static id<MTLComputePipelineState> rt_index_pipeline(unsigned pass)
{
    static dispatch_once_t once;
    static id<MTLComputePipelineState> pipelines[2];
    dispatch_once(&once, ^{
        NSError *e = nil;
        NSString *source = [NSString stringWithUTF8String:RT_INDEX_BATCH_SOURCE];
        MTLCompileOptions *options = [MTLCompileOptions new];
        options.mathMode = MTLMathModeSafe;
        id<MTLLibrary> lib = [device newLibraryWithSource:source options:options error:&e];
        for (unsigned i = 0; i < 2; i++) {
            id<MTLFunction> fn = [lib newFunctionWithName:i ? @"rt_index_batch32" : @"rt_index_batch16"];
            if (fn) pipelines[i] = [device newComputePipelineStateWithFunction:fn error:&e];
        }
    });
    return pipelines[pass - 2];
}

// The stream binds a title input and a separate, live decode allocation (record_jobs).
// Reject aliasable heaps and overlapping address ranges even for different handles.
static int rt_index_disjoint(id<MTLBuffer> a, id<MTLBuffer> b)
{
    if ((a.heap && (a.heap.type != MTLHeapTypeAutomatic || a.isAliasable)) ||
        (b.heap && (b.heap.type != MTLHeapTypeAutomatic || b.isAliasable))) return 0;
    uint64_t x = a.gpuAddress, y = b.gpuAddress, n = a.length, m = b.length;
    if (!x || !y || ((x | y) & 3) || n > UINT64_MAX - x || m > UINT64_MAX - y) return 0;
    if (x < y + m && y < x + n) return 0;
    x = (uintptr_t)a.contents;
    y = (uintptr_t)b.contents;
    return x && y && (x <= y ? y - x >= n : x - y >= m);
}

// Keep descriptor storage off the ordinary submit stack. The table fits the current
// ring slot in full before touching the encoder, so a batch never needs a spill.
static __attribute__((noinline)) RtIndexPlan rt_index_prepare(
    const uint64_t *w, uint64_t words, id<MTLBuffer> src, id<MTLBuffer> dst,
    uint8_t *ptr, uint64_t gpu, size_t capacity, size_t *used, uint64_t *address,
    id<MTLComputePipelineState> *pipeline, unsigned *blocked)
{
    if (!ptr || !gpu || capacity > UINT64_MAX - gpu || *used > capacity ||
        capacity - *used < 2 * sizeof(RtIndexJob)) return (RtIndexPlan){0};
    RtIndexJob jobs[RT_INDEX_CAP];
    RtIndexPlan p = rt_index_plan(w, words, src.length, dst.length, capacity - *used, jobs);
    if (!p.jobs || !rt_index_disjoint(src, dst)) return (RtIndexPlan){0};
    id<MTLComputePipelineState> ps = rt_index_pipeline((unsigned)w[1]);
    if (!ps || ps.threadExecutionWidth != 32 || ps.maxTotalThreadsPerThreadgroup < p.width) {
        *blocked |= 1u << w[1]; // Do not re-plan the same suffix after a pipeline failure.
        return (RtIndexPlan){0};
    }
    // Jobs are already 16-byte aligned in size. No spill or retain list is needed.
    *address = mtl4_tlab_push(ptr, gpu, capacity, used, jobs, p.jobs * sizeof(*jobs), NULL, NULL);
    *pipeline = ps;
    return p;
}
#endif
#endif
