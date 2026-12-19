// Metal acceleration structures: their builds, the passes that decode their inputs, and the entry that makes one.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// WINMAC_METAL_RT: Metal acceleration structures beside the console's (crates/winmac-gpu/src/metal/rt.rs). Unlike
// D3D12 structures, which live at card addresses, a Metal structure is an object, built here from stream commands in
// the order the title's list has them.
//
// A bottom level's geometry, 13 words: vertex buffer, offset, stride, MTLAttributeFormat, index buffer, offset, index
// type (0 none, 1 16-bit, 2 32-bit), triangles, opaque, transform buffer (0: none), offset (48 bytes, row-major), the
// bytes the build reads of the vertex buffer from its offset, and of the index buffer.
//
// A geometry's buffers are title memory, resolved when its list is submitted. Title memory that is no longer mapped by
// then resolves to the layer's 1 MiB scratch buffer (`unmapped`, its handle; 0 where none is told): a build would read
// a whole vertex range out of it, or whatever indices lie in it. Such a geometry, and one whose buffer is shorter than
// what the build reads, is built with no triangle (it keeps its place, and so its index) and counted.
#define RT_GEOMETRY_WORDS 13
static _Atomic u64 rt_emptied;
static MTLPrimitiveAccelerationStructureDescriptor *rt_bottom(const u64 *g, u64 n, u64 usage, u64 unmapped)
{
    NSMutableArray *list = [NSMutableArray arrayWithCapacity:n];
    for (u64 i = 0; i < n; i++, g += RT_GEOMETRY_WORDS) {
        MTLAccelerationStructureTriangleGeometryDescriptor *d = [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
        u64 triangles = g[7];
        if (triangles) {
            int gone = unmapped && (g[0] == unmapped || (g[6] && g[4] == unmapped));
            __unsafe_unretained id<MTLBuffer> vb = g[0] ? OBJ(g[0]) : nil, ib = (g[6] && g[4]) ? OBJ(g[4]) : nil;
            int vshort = !vb || g[1] + g[11] > vb.length, ishort = g[6] && (!ib || g[5] + g[12] > ib.length);
            // (Usage bit 9: the descriptor is for the device's sizes alone and may name no buffer.)
            if (!(usage & 0x200) && (gone || vshort || ishort)) {
                u64 k = atomic_fetch_add(&rt_emptied, 1);
                if (k < 20 || k % 1000 == 0)
                    fprintf(stderr, "winmac_metal: a structure build's geometry is built with no triangle (%llu so far): %s (%llu triangles; "
                            "vertices: %llu bytes from %llu of %lu; indices: %llu bytes from %llu of %lu)\n", k + 1,
                            gone ? "its title memory is no longer mapped" : vshort ? "its vertex buffer is shorter than the build reads"
                            : "its index buffer is shorter than the build reads", triangles, g[11], g[1], (unsigned long)vb.length,
                            g[12], g[5], (unsigned long)ib.length);
                triangles = 0;
            }
        }
        d.vertexBuffer = g[0] ? OBJ(g[0]) : nil;
        d.vertexBufferOffset = g[1];
        d.vertexStride = g[2];
        d.vertexFormat = (MTLAttributeFormat)g[3];
        if (g[6]) {
            d.indexBuffer = g[4] ? OBJ(g[4]) : nil;
            d.indexBufferOffset = g[5];
            d.indexType = g[6] == 2 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16;
        }
        d.triangleCount = triangles;
        d.opaque = g[8] != 0;
        if (g[9]) {
            d.transformationMatrixBuffer = OBJ(g[9]);
            d.transformationMatrixBufferOffset = g[10];
            d.transformationMatrixLayout = MTLMatrixLayoutRowMajor;
        }
        [list addObject:d];
    }
    MTLPrimitiveAccelerationStructureDescriptor *p = [MTLPrimitiveAccelerationStructureDescriptor descriptor];
    p.geometryDescriptors = list;
    p.usage = (MTLAccelerationStructureUsage)(usage & 0xff);
    return p;
}
// A top level of indirect instances: 72-byte records that name their bottom level by resource ID, 3x4 transforms
// row-major as D3D12 has them, the count read from a buffer when the build runs.
static MTLIndirectInstanceAccelerationStructureDescriptor *rt_top(u64 instances, u64 instances_at, u64 count, u64 count_at, u64 most, u64 usage)
{
    MTLIndirectInstanceAccelerationStructureDescriptor *d = [MTLIndirectInstanceAccelerationStructureDescriptor descriptor];
    d.instanceDescriptorBuffer = instances ? OBJ(instances) : nil;
    d.instanceDescriptorBufferOffset = instances_at;
    d.instanceDescriptorStride = sizeof(MTLIndirectAccelerationStructureInstanceDescriptor);
    d.maxInstanceCount = most;
    d.instanceCountBuffer = count ? OBJ(count) : nil;
    d.instanceCountBufferOffset = count_at;
    d.instanceDescriptorType = MTLAccelerationStructureInstanceDescriptorTypeIndirect;
    d.instanceTransformationMatrixLayout = MTLMatrixLayoutRowMajor;
    d.usage = (MTLAccelerationStructureUsage)usage;
    return d;
}
// The builds of one submission take their scratch from one private buffer, each a range of its own (rounded to 256
// bytes); a submission that needs more than RT_SCRATCH_MOST ends its encoder (a fence) and starts at 0 again.
#define RT_SCRATCH_MOST (64ull << 20)

// WINMAC_METAL_RT_VIEW: a map of a top level. One ray a texel straight down (-z) from `top`, over a square
// of `span` to each side of the centre; a hit's colour is its instance's (a hash of the user ID) made brighter with
// its height between `low` and `high`, a miss is dark. `counts` gets the rays that hit and the sum of the hit
// instances' user IDs, for the test that compares them with a ray-triangle loop on the CPU.
struct rt_view_args { float cx, cy, span, top, low, high; uint32_t width, height; };
static const char *const RT_VIEW_SOURCE =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "using namespace raytracing;\n"
    "struct Args { float cx, cy, span, top, low, high; uint width, height; };\n"
    "kernel void rt_view(texture2d<float, access::write> out [[texture(0)]],\n"
    "                    instance_acceleration_structure scene [[buffer(0)]],\n"
    "                    constant Args &a [[buffer(1)]],\n"
    "                    device atomic_uint *counts [[buffer(2)]],\n"
    "                    uint2 at [[thread_position_in_grid]]) {\n"
    "    if (at.x >= a.width || at.y >= a.height) return;\n"
    "    float2 uv = (float2(at) + 0.5f) / float2(a.width, a.height) * 2.0f - 1.0f;\n"
    "    ray r;\n"
    "    r.origin = float3(a.cx + uv.x * a.span, a.cy - uv.y * a.span, a.top);\n"
    "    r.direction = float3(0.0f, 0.0f, -1.0f);\n"
    "    r.min_distance = 0.0f;\n"
    "    r.max_distance = INFINITY;\n"
    "    intersection_params params;\n"
    "    params.assume_geometry_type(geometry_type::triangle);\n"
    "    params.force_opacity(forced_opacity::opaque);\n"
    "    params.accept_any_intersection(false);\n"
    "    intersection_query<instancing, triangle_data> q;\n"
    "    q.reset(r, scene, 0xFFu, params);\n"
    "    q.next();\n"
    "    float4 colour = float4(0.02f, 0.02f, 0.04f, 1.0f);\n"
    "    if (q.get_committed_intersection_type() == intersection_type::triangle) {\n"
    "        uint id = q.get_committed_user_instance_id();\n"
    "        float z = a.top - q.get_committed_distance();\n"
    "        float h = saturate((z - a.low) / max(a.high - a.low, 1e-3f));\n"
    "        uint x = id * 2654435761u + 0x9e3779b9u;\n"
    "        x ^= x >> 15; x *= 2246822519u; x ^= x >> 13;\n"
    "        float3 tint = float3(float(x & 255u), float((x >> 8) & 255u), float((x >> 16) & 255u)) / 255.0f;\n"
    "        colour = float4((0.35f + 0.65f * tint) * (0.25f + 0.75f * h), 1.0f);\n"
    "        atomic_fetch_add_explicit(&counts[0], 1u, memory_order_relaxed);\n"
    "        atomic_fetch_add_explicit(&counts[1], id, memory_order_relaxed);\n"
    "    }\n"
    "    out.write(colour, at);\n"
    "}\n";
// Where a run of the view with no counts buffer counts (its texture, `rt_view_tex`, is drawn by `draw_panels`).
static id<MTLBuffer> rt_view_counts;
static id<MTLComputePipelineState> rt_view_pipeline(void)
{
    static id<MTLComputePipelineState> made;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSError *e = nil;
        id<MTLLibrary> l = [device newLibraryWithSource:[NSString stringWithUTF8String:RT_VIEW_SOURCE] options:nil error:&e];
        if (!l) fprintf(stderr, "winmac_metal: the structure view's library failed: %s\n", e.localizedDescription.UTF8String ?: "?");
        id<MTLFunction> f = [l newFunctionWithName:@"rt_view"];
        made = f ? [device newComputePipelineStateWithFunction:f error:&e] : nil;
        if (!made) fprintf(stderr, "winmac_metal: the structure view's pipeline failed: %s\n", e.localizedDescription.UTF8String ?: "?");
        rt_view_counts = [device newBufferWithLength:16 options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
        if (rt_view_counts) make_resident(rt_view_counts);
    });
    return made;
}
// A view of another size replaces the texture; the old one is kept in `keep` (the submission's, held until it has
// run): work encoded earlier may still name it, and command buffers retain nothing. (The game asks one size; the
// tests ask two, and one's texture was released under another's trace: an Invalid Resource error.)
static id<MTLTexture> rt_view_texture(NSUInteger w, NSUInteger h, NSMutableArray * __strong *keep)
{
    if (rt_view_tex && rt_view_tex.width == w && rt_view_tex.height == h) return rt_view_tex;
    if (rt_view_tex) {
        if (!*keep) *keep = [NSMutableArray new];
        [*keep addObject:rt_view_tex];
    }
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    d.storageMode = MTLStorageModePrivate;
    d.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    rt_view_tex = [device newTextureWithDescriptor:d];
    if (rt_view_tex) make_resident(rt_view_tex);
    return rt_view_tex;
}

// rt.rs allocates a private decode buffer per build call and a separate
// position pool. Only consecutive writes to the same private output can
// overlap in time. Keep a bounding interval for ALL writes since the last
// barrier, so a backwards allocation cannot overlap an earlier dispatch.
struct rt_write_run { u64 pass, buffer, lo, hi; };
static inline int rt_independent(struct rt_write_run *run, u64 pass, u64 buffer,
                                 u64 start, u64 end, int aliases)
{
    if (aliases || end <= start) {
        run->buffer = 0;
        return 0;
    }
    if (run->buffer == buffer && run->pass == pass && (start >= run->hi || end <= run->lo)) {
        if (start < run->lo) run->lo = start;
        if (end > run->hi) run->hi = end;
        return 1;
    }
    *run = (struct rt_write_run){pass, buffer, start, end};
    return 0;
}

static int rt_overlap_on(void)
{
    static int enabled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *v = getenv("WINMAC_METAL_RT_OVERLAP");
        enabled = !v || strcmp(v, "0") != 0;
    });
    return enabled;
}

// WINMAC_METAL_RT_DECODE: the console's two input formats no Metal build takes, decoded by a compute pass ahead of the
// build (K_RT_DECODE). The kernels are the HLSL passes DECODE and POSITIONS of a D3D12 builder in Metal shading
// language, thread for thread and store for store. Added here: a read past the source's `limit` words gives
// 0 (the source is title memory, and a block number or a count out of a damaged buffer must not read past its wrap),
// and an index of `most` or more makes its triangle 0 0 0 (the build must not read past the vertices; 0: none is).
//  - rt_indices: index format 53 as 16-bit indices, a pair of triangles a thread, 12 bytes a pair. At `bias` bytes:
//    a 12-byte header (dword 0 bits 16:0 the block records, dword 1 the triangle dwords), the 16-byte block records,
//    a dword a triangle (corners in bits 6:0, 13:7, 20:14, block in 31:21), then the 16-bit indices; a block's base
//    in indices is its record's dword 0 bit 14 << 16 | dword 1 bits 15:0. `arg`: corners 0 and 2 change places.
//  - rt_positions: vertex format 16 as packed float3, a vertex a thread. At `bias` bytes the 32-byte header (offset,
//    a mode dword, scale), then the vertices `arg` bytes apart: two dwords d0, d1; a = d0 >> 8, b = (d1 & 0xFFFF) << 8
//    | (d0 & 0xFF), c = d1 >> 16; p = (a, b, c) * scale + offset; the mode orders them: 0 (p2, p1, p0), 1 (p1, p2,
//    p0), any other (p0, p1, p2). The multiply and the add stay two operations, as the CPU reference has them.
struct rt_decode_args { uint32_t count, arg, bias, limit, most; };
static const char *const RT_DECODE_SOURCE =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "#pragma METAL fp contract(off)\n"
    "struct Args { uint count, arg, bias, limit, most; };\n"
    "static inline uint word(const device uint *src, constant Args &a, uint byte) {\n"
    "    uint i = (a.bias + byte) >> 2;\n"
    "    return i < a.limit ? src[i] : 0u;\n"
    "}\n"
    "static inline uint u16at(const device uint *src, constant Args &a, uint o) {\n"
    "    uint abs_b = a.bias + o;\n"
    "    uint i = abs_b >> 2;\n"
    "    uint w = i < a.limit ? src[i] : 0u;\n"
    "    return (w >> ((abs_b & 2u) * 8u)) & 0xFFFFu;\n"
    "}\n"
    "static uint3 corners(const device uint *src, constant Args &a, uint t, uint first, uint words, device atomic_uint *diag) {\n"
    "    if (t >= a.count || t >= words) return uint3(0u);\n"
    "    uint tri = word(src, a, first + 4u * t);\n"
    "    uint rec = 12u + 16u * (tri >> 21);\n"
    "    uint base = (((word(src, a, rec) >> 14) & 1u) << 16) | (word(src, a, rec + 4u) & 0xFFFFu);\n"
    "    uint at = first + 4u * words;\n"
    "    uint c0 = tri & 0x7Fu, c1 = (tri >> 7) & 0x7Fu, c2 = (tri >> 14) & 0x7Fu;\n"
    "    if (a.arg != 0u) { uint c = c0; c0 = c2; c2 = c; }\n"
    "    uint3 i = uint3(u16at(src, a, at + 2u * (base + c0)), u16at(src, a, at + 2u * (base + c1)), u16at(src, a, at + 2u * (base + c2)));\n"
    "    if (a.most != 0u && any(i >= uint3(a.most))) {\n"
    "        atomic_fetch_add_explicit(&diag[3], 1u, memory_order_relaxed);\n"
    "        return uint3(0u);\n"
    "    }\n"
    "    return i;\n"
    "}\n"
    "kernel void rt_indices(const device uint *src [[buffer(0)]], device uint *out [[buffer(1)]],\n"
    "                       constant Args &a [[buffer(2)]], device atomic_uint *diag [[buffer(3)]],\n"
    "                       uint p [[thread_position_in_grid]]) {\n"
    "    if (2u * p >= a.count) return;\n"
    "    uint blocks = word(src, a, 0u) & 0x1FFFFu;\n"
    "    uint words = word(src, a, 4u);\n"
    "    uint first = 12u + 16u * blocks;\n"
    "    uint3 x = corners(src, a, 2u * p, first, words, diag);\n"
    "    uint3 y = corners(src, a, 2u * p + 1u, first, words, diag);\n"
    "    out[3u * p] = x.x | (x.y << 16);\n"
    "    out[3u * p + 1u] = x.z | (y.x << 16);\n"
    "    out[3u * p + 2u] = y.y | (y.z << 16);\n"
    "}\n"
    "kernel void rt_positions(const device uint *src [[buffer(0)]], device uint *out [[buffer(1)]],\n"
    "                         constant Args &a [[buffer(2)]], device atomic_uint *diag [[buffer(3)]],\n"
    "                         uint v [[thread_position_in_grid]]) {\n"
    "    if (v >= a.count) return;\n"
    "    float3 offset = float3(as_type<float>(word(src, a, 0u)), as_type<float>(word(src, a, 4u)), as_type<float>(word(src, a, 8u)));\n"
    "    uint mode = word(src, a, 12u);\n"
    "    float3 scale = float3(as_type<float>(word(src, a, 16u)), as_type<float>(word(src, a, 20u)), as_type<float>(word(src, a, 24u)));\n"
    "    uint d0 = word(src, a, 32u + a.arg * v), d1 = word(src, a, 36u + a.arg * v);\n"
    "    float3 q = float3(float(d0 >> 8), float(((d1 & 0xFFFFu) << 8) | (d0 & 0xFFu)), float(d1 >> 16));\n"
    "    float3 m = q * scale;\n"
    "    float3 p = m + offset;\n"
    "    float3 o = mode == 0u ? p.zyx : (mode == 1u ? p.yzx : p);\n"
    "    if (!all(isfinite(o)) || any(abs(o) > 100000.0f)) {\n"
    "        atomic_fetch_add_explicit(&diag[2], 1u, memory_order_relaxed);\n"
    "        out[3u * v] = 0x7FC00000u;\n"
    "        out[3u * v + 1u] = 0x7FC00000u;\n"
    "        out[3u * v + 2u] = 0x7FC00000u;\n"
    "    } else {\n"
    "        out[3u * v] = as_type<uint>(o.x);\n"
    "        out[3u * v + 1u] = as_type<uint>(o.y);\n"
    "        out[3u * v + 2u] = as_type<uint>(o.z);\n"
    "    }\n"
    "}\n"
    "static uint3 plain16_tri(const device uint *src, constant Args &a, uint t, device atomic_uint *diag) {\n"
    "    if (t >= a.count) return uint3(0u);\n"
    "    uint o = 6u * t;\n"
    "    uint3 i = uint3(u16at(src, a, o), u16at(src, a, o + 2u), u16at(src, a, o + 4u));\n"
    "    if (a.most != 0u && any(i >= uint3(a.most))) {\n"
    "        atomic_fetch_add_explicit(&diag[0], 1u, memory_order_relaxed);\n"
    "        return uint3(0u);\n"
    "    }\n"
    "    return i;\n"
    "}\n"
    "kernel void rt_plain_indices16(const device uint *src [[buffer(0)]], device uint *out [[buffer(1)]],\n"
    "                               constant Args &a [[buffer(2)]], device atomic_uint *diag [[buffer(3)]],\n"
    "                               uint p [[thread_position_in_grid]]) {\n"
    "    if (2u * p >= a.count) return;\n"
    "    uint3 x = plain16_tri(src, a, 2u * p, diag);\n"
    "    uint3 y = plain16_tri(src, a, 2u * p + 1u, diag);\n"
    "    out[3u * p] = x.x | (x.y << 16);\n"
    "    out[3u * p + 1u] = x.z | (y.x << 16);\n"
    "    out[3u * p + 2u] = y.y | (y.z << 16);\n"
    "}\n"
    "kernel void rt_plain_indices32(const device uint *src [[buffer(0)]], device uint *out [[buffer(1)]],\n"
    "                               constant Args &a [[buffer(2)]], device atomic_uint *diag [[buffer(3)]],\n"
    "                               uint t [[thread_position_in_grid]]) {\n"
    "    if (t >= a.count) return;\n"
    "    uint o = 12u * t;\n"
    "    uint3 i = uint3(word(src, a, o), word(src, a, o + 4u), word(src, a, o + 8u));\n"
    "    if (a.most != 0u && any(i >= uint3(a.most))) {\n"
    "        atomic_fetch_add_explicit(&diag[1], 1u, memory_order_relaxed);\n"
    "        i = uint3(0u);\n"
    "    }\n"
    "    out[3u * t] = i.x;\n"
    "    out[3u * t + 1u] = i.y;\n"
    "    out[3u * t + 2u] = i.z;\n"
    "}\n"
    "kernel void rt_float3_positions(const device uint *src [[buffer(0)]], device uint *out [[buffer(1)]],\n"
    "                                constant Args &a [[buffer(2)]], device atomic_uint *diag [[buffer(3)]],\n"
    "                                uint v [[thread_position_in_grid]]) {\n"
    "    if (v >= a.count) return;\n"
    "    uint base = a.arg * v;\n"
    "    uint ux = word(src, a, base);\n"
    "    uint uy = word(src, a, base + 4u);\n"
    "    uint uz = word(src, a, base + 8u);\n"
    "    float3 p = float3(as_type<float>(ux), as_type<float>(uy), as_type<float>(uz));\n"
    "    if (!all(isfinite(p)) || any(abs(p) > 100000.0f)) {\n"
    "        atomic_fetch_add_explicit(&diag[4], 1u, memory_order_relaxed);\n"
    "        out[3u * v] = 0x7FC00000u;\n"
    "        out[3u * v + 1u] = 0x7FC00000u;\n"
    "        out[3u * v + 2u] = 0x7FC00000u;\n"
    "    } else {\n"
    "        out[3u * v] = ux;\n"
    "        out[3u * v + 1u] = uy;\n"
    "        out[3u * v + 2u] = uz;\n"
    "    }\n"
    "}\n";
#define WINMAC_HAVE_RT_DIAG 1
static id<MTLBuffer> rt_diag_buffer(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        rt_diag_buf = [device newBufferWithLength:64 options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
        if (rt_diag_buf) {
            memset(rt_diag_buf.contents, 0, 64);
            make_resident(rt_diag_buf);
        }
    });
    return rt_diag_buf;
}
static id<MTLComputePipelineState> rt_decode_pipeline(u64 pass)
{
    static id<MTLComputePipelineState> made[5];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSError *e = nil;
        MTLCompileOptions *opts = [MTLCompileOptions new];
        opts.mathMode = MTLMathModeSafe;
        id<MTLLibrary> l = [device newLibraryWithSource:[NSString stringWithUTF8String:RT_DECODE_SOURCE] options:opts error:&e];
        if (!l) fprintf(stderr, "winmac_metal: the structure inputs' decode library failed: %s\n", e.localizedDescription.UTF8String ?: "?");
        static const char *const names[5] = { "rt_indices", "rt_positions", "rt_plain_indices16", "rt_plain_indices32", "rt_float3_positions" };
        for (int i = 0; i < 5; i++) {
            id<MTLFunction> f = [l newFunctionWithName:[NSString stringWithUTF8String:names[i]]];
            made[i] = f ? [device newComputePipelineStateWithFunction:f error:&e] : nil;
            if (!made[i]) fprintf(stderr, "winmac_metal: the decode pipeline %s failed: %s\n", names[i], e.localizedDescription.UTF8String ?: "?");
        }
    });
    return pass < 5 ? made[pass] : nil;
}

// WINMAC_METAL_RT_POSITIONS_MB: a bottom level's copy of its triangles' positions for the replacements that read the
// hit triangle's vertices (K_RT_POSITIONS; crates/winmac-gpu/src/metal/rt.rs, the positions' pool). The kernel is
// the HLSL pass TRIANGLES of a D3D12 builder in Metal shading language: a thread a triangle (the HLSL pass's
// threads step over them), 36 bytes each at `area` + 36 (`first` + t) of the copy: its three vertices' float3 in the
// order of its indices, after the geometry's 3x4 transform. A vertex is decoded as the build reads its format (here
// by MTLAttributeFormat, the number the build is given): UNORM n / (2^b - 1), SNORM max(n / (2^(b-1) - 1), -1), a
// two-component format's z 0. An index past the vertices reads the last vertex. Added here: the copy's header is
// written on the CPU by the caller, and a read past a source's `limit` words gives 0 (as rt_decode).
struct rt_positions_args { uint32_t triangles, first, area, format, stride, vertices, vbias, vlimit, index_size, ibias, ilimit, transform; };
static const char *const RT_POSITIONS_SOURCE =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "#pragma METAL fp contract(off)\n"
    "struct Args { uint triangles, first, area, format, stride, vertices, vbias, vlimit, index_size, ibias, ilimit, transform; };\n"
    "static inline uint vword(const device uint *vb, constant Args &a, uint byte) {\n"
    "    uint i = (a.vbias + byte) >> 2;\n"
    "    return i < a.vlimit ? vb[i] : 0u;\n"
    "}\n"
    "static inline uint half_at(const device uint *vb, constant Args &a, uint b) { return (vword(vb, a, b & ~3u) >> ((b & 2u) * 8u)) & 0xFFFFu; }\n"
    "static inline uint byte_at(const device uint *vb, constant Args &a, uint b) { return (vword(vb, a, b & ~3u) >> ((b & 3u) * 8u)) & 0xFFu; }\n"
    "static inline float hf(uint h) { return float(as_type<half>(ushort(h))); }\n"
    "static inline float unorm16(uint h) { return float(h) / 65535.0f; }\n"
    "static inline float snorm16(uint h) { return max(float(int(h << 16) >> 16) / 32767.0f, -1.0f); }\n"
    "static inline float unorm8(uint b) { return float(b) / 255.0f; }\n"
    "static inline float snorm8(uint b) { return max(float(int(b << 24) >> 24) / 127.0f, -1.0f); }\n"
    "static float3 vertex_at(const device uint *vb, constant Args &a, uint v) {\n"
    "    uint b = a.stride * min(v, a.vertices - 1u);\n"
    "    switch (a.format) {\n"
    "    case 30u: return float3(as_type<float>(vword(vb, a, b)), as_type<float>(vword(vb, a, b + 4u)), as_type<float>(vword(vb, a, b + 8u)));\n"
    "    case 27u: return float3(hf(half_at(vb, a, b)), hf(half_at(vb, a, b + 2u)), hf(half_at(vb, a, b + 4u)));\n"
    "    case 25u: return float3(hf(half_at(vb, a, b)), hf(half_at(vb, a, b + 2u)), 0.0f);\n"
    "    case 24u: return float3(snorm16(half_at(vb, a, b)), snorm16(half_at(vb, a, b + 2u)), snorm16(half_at(vb, a, b + 4u)));\n"
    "    case 22u: return float3(snorm16(half_at(vb, a, b)), snorm16(half_at(vb, a, b + 2u)), 0.0f);\n"
    "    case 21u: return float3(unorm16(half_at(vb, a, b)), unorm16(half_at(vb, a, b + 2u)), unorm16(half_at(vb, a, b + 4u)));\n"
    "    case 19u: return float3(unorm16(half_at(vb, a, b)), unorm16(half_at(vb, a, b + 2u)), 0.0f);\n"
    "    case 41u: { uint w = vword(vb, a, b); return float3(float(w & 0x3FFu), float((w >> 10) & 0x3FFu), float((w >> 20) & 0x3FFu)) / 1023.0f; }\n"
    "    case 9u: return float3(unorm8(byte_at(vb, a, b)), unorm8(byte_at(vb, a, b + 1u)), unorm8(byte_at(vb, a, b + 2u)));\n"
    "    case 12u: return float3(snorm8(byte_at(vb, a, b)), snorm8(byte_at(vb, a, b + 1u)), snorm8(byte_at(vb, a, b + 2u)));\n"
    "    case 7u: return float3(unorm8(byte_at(vb, a, b)), unorm8(byte_at(vb, a, b + 1u)), 0.0f);\n"
    "    case 10u: return float3(snorm8(byte_at(vb, a, b)), snorm8(byte_at(vb, a, b + 1u)), 0.0f);\n"
    "    }\n"
    "    return float3(0.0f);\n"
    "}\n"
    "static uint index_of(const device uint *ib, constant Args &a, uint k) {\n"
    "    if (a.index_size == 0u) return k;\n"
    "    uint b = a.ibias + a.index_size * k, i = b >> 2;\n"
    "    uint w = i < a.ilimit ? ib[i] : 0u;\n"
    "    return a.index_size == 2u ? (w >> ((b & 2u) * 8u)) & 0xFFFFu : w;\n"
    "}\n"
    "kernel void rt_positions(const device uint *vb [[buffer(0)]], const device uint *ib [[buffer(1)]], const device float *tf [[buffer(2)]],\n"
    "                         device uint *out [[buffer(3)]], constant Args &a [[buffer(4)]], device atomic_uint *diag [[buffer(5)]],\n"
    "                         uint t [[thread_position_in_grid]]) {\n"
    "    if (t >= a.triangles) return;\n"
    "    uint at = (a.area + 36u * (a.first + t)) >> 2;\n"
    "    for (uint c = 0u; c < 3u; c++) {\n"
    "        float3 p = vertex_at(vb, a, index_of(ib, a, 3u * t + c));\n"
    "        if (a.transform != 0u) {\n"
    "            float3 q;\n"
    "            q.x = dot(float3(tf[0], tf[1], tf[2]), p) + tf[3];\n"
    "            q.y = dot(float3(tf[4], tf[5], tf[6]), p) + tf[7];\n"
    "            q.z = dot(float3(tf[8], tf[9], tf[10]), p) + tf[11];\n"
    "            p = q;\n"
    "        }\n"
    "        if (any(isinf(p)) || any(abs(p) > 100000.0f)) {\n"
    "            atomic_fetch_add_explicit(&diag[5], 1u, memory_order_relaxed);\n"
    "        }\n"
    "        out[at + 3u * c] = as_type<uint>(p.x);\n"
    "        out[at + 3u * c + 1u] = as_type<uint>(p.y);\n"
    "        out[at + 3u * c + 2u] = as_type<uint>(p.z);\n"
    "    }\n"
    "}\n";
static id<MTLComputePipelineState> rt_positions_pipeline(void)
{
    static id<MTLComputePipelineState> made;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSError *e = nil;
        MTLCompileOptions *opts = [MTLCompileOptions new];
        opts.mathMode = MTLMathModeSafe;
        id<MTLLibrary> l = [device newLibraryWithSource:[NSString stringWithUTF8String:RT_POSITIONS_SOURCE] options:opts error:&e];
        id<MTLFunction> f = [l newFunctionWithName:@"rt_positions"];
        made = f ? [device newComputePipelineStateWithFunction:f error:&e] : nil;
        if (!made) fprintf(stderr, "winmac_metal: the triangles' positions pipeline failed: %s\n", e.localizedDescription.UTF8String ?: "?");
    });
    return made;
}

// 22: Metal acceleration structures (WINMAC_METAL_RT, crates/winmac-gpu/src/metal/rt.rs). Original Mac work.
//   op 0: the sizes of `count` descriptions at `descs` (struct rt_desc each: a bottom level's `count` geometries of
//         RT_GEOMETRY_WORDS words at `geometries`, or a top level of at most `count` indirect instances): the
//         structure's bytes, its build's scratch and a refit's scratch. `ok` 0 on a device with no ray tracing.
//   op 1: a structure of `size` bytes, of its own (in no heap) and resident: `handle` and its `resource_id`, which an
//         indirect instance or a shader's header names it by. It is released by entry 5 like any handle.
struct rt_desc { u64 top, count, geometries, usage, size, scratch, refit_scratch; };
struct structure_args { u64 op, count, descs, size, ok, handle, resource_id; };
static NTSTATUS structure(void *p)
{
    struct structure_args *a = p;
    a->ok = 0;
    @autoreleasepool {
        if (!device || !device.supportsRaytracing) return 0;
        if (a->op == 0) {
            struct rt_desc *d = (struct rt_desc *)(uintptr_t)a->descs;
            for (u64 i = 0; i < a->count; i++) {
                MTLAccelerationStructureDescriptor *desc = d[i].top
                    ? (MTLAccelerationStructureDescriptor *)rt_top(0, 0, 0, 0, d[i].count, d[i].usage)
                    : (MTLAccelerationStructureDescriptor *)rt_bottom((const u64 *)(uintptr_t)d[i].geometries, d[i].count, d[i].usage | 0x200, 0);
                MTLAccelerationStructureSizes sizes = [device accelerationStructureSizesWithDescriptor:desc];
                d[i].size = sizes.accelerationStructureSize;
                d[i].scratch = sizes.buildScratchBufferSize;
                d[i].refit_scratch = sizes.refitScratchBufferSize;
            }
            a->ok = 1;
        } else if (a->op == 1 && a->size) {
            id<MTLAccelerationStructure> made = [device newAccelerationStructureWithSize:a->size];
            if (!made) return 0;
            make_resident(made);
            a->resource_id = made.gpuResourceID._impl;
            a->handle = hand_out(made);
            a->ok = 1;
        }
    }
    return 0;
}
