// The command stream: its kinds and the small types its commands carry.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// The command stream: 64-bit words, each command a header word (kind in
// bits 0-15, its length in words, header included, in bits 16-31) and its
// operands. Kinds (crates/winmac-gpu/src/metal/stream.rs keeps the same):
enum {
    K_DISPATCH = 1,  // pipeline, resource heap, sampler heap, tlab address, tlab bytes, groups x y z, threads x y z
    K_BARRIER = 2,   // (nothing): earlier writes are visible to later commands
    K_COPY = 3,      // source buffer, source offset, destination buffer, destination offset, bytes
    K_FILL = 4,      // buffer, offset, bytes, byte value
    K_PASS = 5,      // a render pass: 8 colours (texture, level | slice << 16, load | store << 8,
                     // clear red | green << 32, clear blue | alpha << 32, as float bits), depth
                     // (texture, level | slice << 16, load | store << 8, clear depth bits), stencil
                     // (texture, level | slice << 16, load | store << 8, clear value), width,
                     // height, samples, layers. Load: 0 load, 1 clear, 2 don't care. Store: 0
                     // store, 1 don't care.
    K_END_PASS = 6,  // (nothing)
    K_RENDER_PIPELINE = 7, // pipeline, depth-stencil state (0: none)
    K_RASTER = 8,    // cull, winding, fill, depth bias, slope, clamp (float bits), depth clip mode
    K_VIEWPORTS = 9, // count, then x | y << 32, width | height << 32, near | far << 32 (float bits) each
    K_SCISSORS = 10, // count, then x | y << 32, width | height << 32 each
    K_BLEND_COLOR = 11, // red | green << 32, blue | alpha << 32 (float bits)
    K_STENCIL_REF = 12, // front, back
    K_ARGS = 13,     // stage (0 vertex, 1 fragment, 2 mesh, 3 object), tlab address, tlab bytes, resource heap, sampler heap
    K_DRAW = 14,     // primitive, vertex start, vertex count, instances, base instance
    K_DRAW_INDEXED = 15, // primitive, index count, index type (0 16-bit, 1 32-bit), index buffer,
                     // index offset, instances, base vertex, base instance
    K_DRAW_MESH = 16, // groups x y z, threads per mesh group x y z
    K_UPLOAD = 17,   // buffer, offset, row bytes, image bytes, texture, level, slice, x, y, z, width, height, depth
    K_DOWNLOAD = 18, // texture, level, slice, x, y, z, width, height, depth, buffer, offset, row bytes, image bytes
    K_DRAW_GEOMETRY = 19, // through a kind 3 pipeline: index type (0 none, 1 16-bit, 2 32-bit), index
                     // buffer GPU address, count, instances, first vertex or index, base vertex,
                     // base instance, vertices per object group, triangles per mesh group, instances
                     // of the geometry program
    K_COPY_TEXTURE = 20, // source texture, slice, level, x, y, z, width, height, depth, destination
                     // texture, slice, level, x, y, z
    K_VERTEX_BUFFERS = 22, // count, then per buffer: the title's slot, buffer, offset, stride
    K_INDIRECT = 21, // ExecuteIndirect of one argument: kind (0 draw, 1 indexed draw, 2 dispatch, 3 mesh
                     // dispatch), records buffer, offset, stride, most records, count buffer (0: none),
                     // offset, the most groups in x; then a draw's primitive, an indexed draw's primitive,
                     // index type (0 16-bit, 1 32-bit), index buffer and offset, a dispatch's pipeline,
                     // resource heap, sampler heap, tlab address, tlab bytes, threads x y z, a mesh
                     // dispatch's threads x y z (16 operands in all)
    K_SYNC_DEPTH = 23, // mode (0 u16->d, 1 d->u16, 2 u32->d, 3 d->u32, 4 u8->s, 5 s->u8), src tex, dst tex, w, h
    K_AMBIENT = 24, // pass (0 keep..6 hold), uav tex, srv tex, sky tex, gx, gy, gz, const_ptr, const_len
    K_CLEAR_UAV = 25, // mode (0 buf, 1..9 tex), handle, p2, p3, p4, v0|v1, v2|v3
    K_EXPAND_RECTS_INDIRECT = 26,
    K_SPATIAL_UPSCALE = 27, // src tex, dst tex, in w, in h, out w, out h
    K_TEMPORAL_UPSCALE = 28, // color, depth, motion, exposure, reactive, dst, in w|h, out w|h, max render w|h, jitter x|y, mv scale x|y, pre-exposure|sharpness, flags, 0
    // WINMAC_METAL_RT (crates/winmac-gpu/src/metal/rt.rs): Metal acceleration structures, built in list order.
    K_BUILD_BOTTOM = 29, // (usage bit 8: a refit in place, its scratch the refit's) structure, usage, scratch bytes, geometry count, the buffer unmapped title memory resolves to (0: none),
                         // then per geometry 13 words (rt_bottom)
    K_BUILD_TOP = 30, // structure, usage, scratch bytes, instance buffer, offset, count buffer, offset, most instances
    K_RT_VIEW = 31, // top-level structure, counts buffer (0: none), offset, width | height << 32, centre x | y, half span | top z,
                    // low z | high z (float bits): the map of WINMAC_METAL_RT_VIEW into the view texture
    K_RT_DECODE = 32, // pass (0: packed indices, 1: quantised positions, 2: plain 16-bit indices, 3: plain 32-bit indices, 4: float3 positions), source buffer, offset, output buffer, offset,
                      // count (triangles, vertices), argument (corner swap, stride), most (the vertices an index may name; 0: any),
                      // the buffer unmapped title memory resolves to (0: none; from such a source every read is 0):
                      // a console input format decoded for the build that follows (rt_decode)
    K_RT_COPY = 34, // structure to, structure from, compact (0: a clone of the same size; 1: copied and compacted): Stage 3's copies
    K_RT_SIZE = 35, // structure, buffer, offset: the structure's compacted size as a dword into the buffer, once it is built
    K_RT_POSITIONS = 33, // the pool's buffer, a copy's offset in it, the bytes of its header, the geometry's first triangle
                         // in the copy, its vertices, the buffer unmapped title memory resolves to (0: none), then the
                         // geometry's 13 words as the build has them (rt_bottom): its triangles' positions into the copy
    K_DRAIN = 42,    // WINMAC_DRAIN_BEFORE: commit the command buffer here; 1: and wait until the GPU has run it
    K_RESOLVE = 43,  // ResolveSubresource: multisample texture, slice, level, single-sample texture, slice, level
    K_CLEAR_RECT = 44, // target, first slice, level, slices, type (0 float, 1 unsigned, 2 signed), x|y, w|h, v0|v1, v2|v3
 // slot, src_buf, src_off, stride, max_rects, elems_len, elems...
};

#include "fg-ui-split.h"

// What the converter's emulated stages read at buffer 5 (object and mesh).
struct __attribute__((packed)) draw_info {
    uint16_t index_type;
    uint8_t topology, threads_per_patch;
    uint16_t primitives_per_mesh_group, object_group_vertices, mesh_group_primitives;
    uint16_t geometry_instances, patches_per_object_group, control_points;
    uint64_t index_buffer;
};
_Static_assert(sizeof(struct draw_info) == 24, "the converter's draw info is 24 bytes");

static float as_float(u64 bits)
{
    uint32_t b = (uint32_t)bits;
    float f;
    memcpy(&f, &b, 4);
    return f;
}

// The stages a fence or barrier waits for or covers in a render pass.
static const MTLRenderStages ALL_RENDER = MTLRenderStageVertex | MTLRenderStageFragment | MTLRenderStageObject | MTLRenderStageMesh;
