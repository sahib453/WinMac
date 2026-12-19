// Entries 12 and 13: render pipelines and depth-stencil states.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// 12: a render pipeline: kind 1, a vertex and a fragment program; kind 2, a
// mesh and a fragment program (no object stage); kind 3, a vertex, a
// geometry and a fragment program, through the converter's geometry
// emulation (the vertex program as an object function, the geometry
// program as a mesh function). `fragment` may be 0 (depth only). Formats are MTLPixelFormat values; each `blend` word packs
// one target's state: enabled (bit 0), source and destination factors and
// operation for colour (bits 1-5, 6-10, 11-13) and alpha (14-18, 19-23,
// 24-26), and the MTLColorWriteMask (27-30). `topology` is the input
// MTLPrimitiveTopologyClass of a vertex pipeline. `threads` returns a mesh
// program's thread-group size; for kind 3, the vertices an object thread
// group runs (whole triangles whose outputs fit the payload), the input
// triangles a mesh thread group takes and the geometry program's instances.
// A vertex input of an input layout: the converter's name for it (the
// semantic in lower case and its index), MTLVertexFormat, byte offset, the
// title's vertex buffer slot, per instance, instance step rate.
struct vertex_input { char name[40]; u64 format, offset, slot, instanced, step_rate; };
struct graphics_args {
    u64 kind, first, first_len, geometry, geometry_len, fragment, fragment_len;
    u64 colors[8], depth, stencil, samples, alpha_to_coverage, topology, blend[8];
    u64 inputs;
    struct vertex_input input[16];
    u64 ok, handle, threads[3], convert_us, build_us;
    char err[256];
};
// Premultiplied RGBA over a loaded target: one, one minus source alpha,
// add, for both colour and alpha. This says nothing about the shader's identity.
static BOOL fg_composite_blend(const struct graphics_args *a)
{
    if (a->kind != 1 || !a->fragment || a->depth || a->stencil || a->samples != 1 || a->alpha_to_coverage)
        return NO;
    for (int i = 1; i < 8; ++i) if (a->colors[i]) return NO;
    const u64 over = 1 | (MTLBlendFactorOne << 1) | (MTLBlendFactorOneMinusSourceAlpha << 6)
        | (MTLBlendFactorOne << 14) | (MTLBlendFactorOneMinusSourceAlpha << 19)
        | ((u64)MTLColorWriteMaskAll << 27);
    return a->colors[0] == MTLPixelFormatRGBA8Unorm && a->blend[0] == over;
}

#if WINMAC_HAVE_MTL4
API_AVAILABLE(macos(26.0))
static void mtl4_fill_color_attachments(MTL4RenderPipelineColorAttachmentDescriptorArray *colors, const struct graphics_args *a)
{
    for (int i = 0; i < 8; i++) {
        if (!a->colors[i]) continue;
        MTL4RenderPipelineColorAttachmentDescriptor *c = colors[i];
        u64 b = a->blend[i];
        c.pixelFormat = (MTLPixelFormat)a->colors[i];
        c.blendingState = (b & 1) ? MTL4BlendStateEnabled : MTL4BlendStateDisabled;
        c.sourceRGBBlendFactor = (MTLBlendFactor)(b >> 1 & 31);
        c.destinationRGBBlendFactor = (MTLBlendFactor)(b >> 6 & 31);
        c.rgbBlendOperation = (MTLBlendOperation)(b >> 11 & 7);
        c.sourceAlphaBlendFactor = (MTLBlendFactor)(b >> 14 & 31);
        c.destinationAlphaBlendFactor = (MTLBlendFactor)(b >> 19 & 31);
        c.alphaBlendOperation = (MTLBlendOperation)(b >> 24 & 7);
        c.writeMask = (MTLColorWriteMask)(b >> 27 & 15);
    }
}
#endif
static NTSTATUS make_graphics(void *p)
{
    struct graphics_args *a = p;
    only_cached = (a->kind & ONLY_CACHED) != 0;
    not_cached = 0;
    a->kind &= ~ONLY_CACHED;
    @autoreleasepool {
        u64 t = now_ns();
        NSString *json = nil;
        long vertex_output = 0;
        struct converted_fn first_fn = {0}, geom_fn = {0}, frag_fn = {0};
        id<MTLFunction> first = a->kind == 3
            ? convert_as_ex(a->first, a->first_len, EMULATED_VERTEX, &vertex_output, 0, a->err, sizeof(a->err), NULL, &first_fn)
            : convert_as_ex(a->first, a->first_len, PLAIN, NULL, 0, a->err, sizeof(a->err), &json, &first_fn);
        id<MTLFunction> geometry = first && a->kind == 3
            ? convert_as_ex(a->geometry, a->geometry_len, EMULATED_GEOMETRY, &vertex_output, 0, a->err, sizeof(a->err), &json, &geom_fn)
            : nil;
        // Dual-source blending: the first target's blending reads the
        // second source (MTLBlendFactorSource1Color to
        // OneMinusSource1Alpha, 15 to 18).
        static const int factors_at[] = {1, 6, 14, 19};
        int dual = 0;
        for (int i = 0; i < 4 && (a->blend[0] & 1); i++) {
            u64 factor = a->blend[0] >> factors_at[i] & 31;
            dual |= factor >= 15 && factor <= 18;
        }
        id<MTLFunction> fragment = first && (a->kind != 3 || geometry) && a->fragment
            ? convert_as_ex(a->fragment, a->fragment_len, PLAIN, NULL, dual, a->err, sizeof(a->err), NULL, &frag_fn) : nil;
        a->convert_us = (now_ns() - t) / 1000;
        if (!first || (a->kind == 3 && !geometry) || (a->fragment && !fragment)) {
            a->ok = not_cached ? 2 : 0;
            return 0;
        }
            t = now_ns();
            NSError *error = nil;
            id<MTLRenderPipelineState> pipeline = nil;
            void (^targets)(MTLRenderPipelineColorAttachmentDescriptorArray *) = ^(MTLRenderPipelineColorAttachmentDescriptorArray *colors) {
                for (int i = 0; i < 8; i++) {
                    if (!a->colors[i]) continue;
                    MTLRenderPipelineColorAttachmentDescriptor *c = colors[i];
                    u64 b = a->blend[i];
                    c.pixelFormat = (MTLPixelFormat)a->colors[i];
                    c.blendingEnabled = b & 1;
                    c.sourceRGBBlendFactor = (MTLBlendFactor)(b >> 1 & 31);
                    c.destinationRGBBlendFactor = (MTLBlendFactor)(b >> 6 & 31);
                    c.rgbBlendOperation = (MTLBlendOperation)(b >> 11 & 7);
                    c.sourceAlphaBlendFactor = (MTLBlendFactor)(b >> 14 & 31);
                    c.destinationAlphaBlendFactor = (MTLBlendFactor)(b >> 19 & 31);
                    c.alphaBlendOperation = (MTLBlendOperation)(b >> 24 & 7);
                    c.writeMask = (MTLColorWriteMask)(b >> 27 & 15);
                }
            };
            if (a->kind == 1) {
                MTLVertexDescriptor *vdesc = nil;
                if (a->inputs) {
                    vdesc = [MTLVertexDescriptor vertexDescriptor];
                    for (u64 i = 0; i < a->inputs && i < 16; i++) {
                        const struct vertex_input *e = &a->input[i];
                        char name[41];
                        memcpy(name, e->name, 40);
                        name[40] = 0;
                        long index = vertex_input_index(json, name);
                        if (index < 0) continue;
                        MTLVertexAttributeDescriptor *at = vdesc.attributes[11 + index];
                        at.format = (MTLVertexFormat)e->format;
                        at.offset = e->offset;
                        at.bufferIndex = 6 + e->slot;
                        MTLVertexBufferLayoutDescriptor *l = vdesc.layouts[6 + e->slot];
                        l.stride = MTLBufferLayoutStrideDynamic;
                        if (!e->instanced) {
                            l.stepFunction = MTLVertexStepFunctionPerVertex;
                        } else if (e->step_rate) {
                            l.stepFunction = MTLVertexStepFunctionPerInstance;
                            l.stepRate = e->step_rate;
                        } else {
                            l.stepFunction = MTLVertexStepFunctionConstant;
                            l.stepRate = 0;
                        }
                    }
                }
#if WINMAC_HAVE_MTL4
                if (mtl4_compiler_active && mtl4_compilers[ARCHIVE_KIND_RENDER][0]) {
                    if (@available(macOS 26.0, *)) {
                        MTL4RenderPipelineDescriptor *d4 = [MTL4RenderPipelineDescriptor new];
                        d4.vertexFunctionDescriptor = mtl4_fn_desc(&first_fn);
                        d4.fragmentFunctionDescriptor = fragment ? mtl4_fn_desc(&frag_fn) : nil;
                        mtl4_fill_color_attachments(d4.colorAttachments, a);
                        d4.rasterSampleCount = a->samples ? a->samples : 1;
                        d4.alphaToCoverageState = a->alpha_to_coverage ? MTL4AlphaToCoverageStateEnabled : MTL4AlphaToCoverageStateDisabled;
                        d4.rasterizationEnabled = YES;
                        d4.inputPrimitiveTopology = (MTLPrimitiveTopologyClass)a->topology;
                        if (vdesc) d4.vertexDescriptor = vdesc;
                        pipeline = mtl4_build_render_pipeline(ARCHIVE_KIND_RENDER, "render-mtl4", d4, &error);
                        if (pipeline && prebuild_mode()) {
                            a->build_us = (now_ns() - t) / 1000;
                            a->handle = 0;
                            a->ok = 1;
                            return 0;
                        }
                        if (!pipeline && is_transient_compiler_error(error)) {
                            a->build_us = (now_ns() - t) / 1000;
                            SAY(a->err, "pipeline: %s", error.localizedDescription.UTF8String ?: "?");
                            return 0;
                        }
                        if (!pipeline) error = nil;
                    }
                }
#endif
                if (!pipeline) {
                    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
                    d.vertexFunction = first;
                    d.fragmentFunction = fragment;
                    targets(d.colorAttachments);
                    d.depthAttachmentPixelFormat = (MTLPixelFormat)a->depth;
                    d.stencilAttachmentPixelFormat = (MTLPixelFormat)a->stencil;
                    d.rasterSampleCount = a->samples ? a->samples : 1;
                    d.alphaToCoverageEnabled = a->alpha_to_coverage != 0;
                    d.inputPrimitiveTopology = (MTLPrimitiveTopologyClass)a->topology;
                    if (vdesc) d.vertexDescriptor = vdesc;
                    if (!mtl4_compiler_active && use_binary_archive_kind(ARCHIVE_KIND_RENDER)) {
                        d.binaryArchives = read_archives_by_kind[ARCHIVE_KIND_RENDER];
                        pipeline = [device newRenderPipelineStateWithDescriptor:d options:MTLPipelineOptionFailOnBinaryArchiveMiss reflection:nil error:nil];
                    }
                    if (pipeline) {
                        atomic_fetch_add(&archive_hits, 1);
                    } else {
                        if (!mtl4_compiler_active && use_binary_archive_kind(ARCHIVE_KIND_RENDER)) atomic_fetch_add(&archive_misses, 1);
                        d.binaryArchives = nil;
                        int has_color = 0;
                        for (int ci = 0; ci < 8; ci++) if (a->colors[ci] && ((a->blend[ci] >> 27) & 15)) has_color = 1;
                        if (!mtl4_compiler_active && prebuild_mode() && archive_write_enabled() && fragment && has_color) {
                            if (!prebuild_archive_add(ARCHIVE_KIND_RENDER, "render",
                                ^BOOL(id<MTLBinaryArchive> wa, NSError **e) {
                                    return [wa addRenderPipelineFunctionsWithDescriptor:d error:e];
                                }, &error)) {
                                SAY(a->err, "pipeline: %s", error.localizedDescription.UTF8String ?: "?");
                                return 0;
                            }
                            a->build_us = (now_ns() - t) / 1000;
                            a->handle = 0;
                            a->ok = 1;
                            return 0;
                        }
                        pipeline = compile_with_retry("render", &error, ^id(NSError **e) {
                            return [device newRenderPipelineStateWithDescriptor:d error:e];
                        });
                        if (pipeline && fragment && has_color && !mtl4_compiler_active) {
                            atomic_fetch_add(&archive_added, 1);
                            enqueue_archive_add(ARCHIVE_KIND_RENDER, ^(id<MTLBinaryArchive> wa, NSString *wp) {
                                NSError *e = nil;
                                if (![wa addRenderPipelineFunctionsWithDescriptor:d error:&e])
                                    archive_warn(&archive_add_failures, "render pipeline registration", wp, e.localizedDescription.UTF8String);
                            });
                        }
                    }
                }
            } else if (a->kind == 2) {
                three(json, "num_threads", a->threads);
                u64 mx = a->threads[0], my = a->threads[1] ? a->threads[1] : 1, mz = a->threads[2] ? a->threads[2] : 1;
                u64 threads = mx * my * mz;
#if WINMAC_HAVE_MTL4
                if (mtl4_compiler_active && mtl4_compilers[ARCHIVE_KIND_MESH][0]) {
                    if (@available(macOS 26.0, *)) {
                        MTL4MeshRenderPipelineDescriptor *d4 = [MTL4MeshRenderPipelineDescriptor new];
                        d4.meshFunctionDescriptor = mtl4_fn_desc(&first_fn);
                        d4.fragmentFunctionDescriptor = fragment ? mtl4_fn_desc(&frag_fn) : nil;
                        mtl4_fill_color_attachments(d4.colorAttachments, a);
                        d4.rasterSampleCount = a->samples ? a->samples : 1;
                        d4.alphaToCoverageState = a->alpha_to_coverage ? MTL4AlphaToCoverageStateEnabled : MTL4AlphaToCoverageStateDisabled;
                        d4.rasterizationEnabled = YES;
                        if (threads) {
                            d4.maxTotalThreadsPerMeshThreadgroup = threads;
                            if ((threads & 31) == 0) d4.meshThreadgroupSizeIsMultipleOfThreadExecutionWidth = YES;
                            apply_mesh_req_tpg(d4, mx, my, mz);
                        }
                        pipeline = mtl4_build_render_pipeline(ARCHIVE_KIND_MESH, "mesh-mtl4", d4, &error);
                        if (pipeline && prebuild_mode()) {
                            a->build_us = (now_ns() - t) / 1000;
                            a->handle = 0;
                            a->ok = 1;
                            return 0;
                        }
                        if (!pipeline && is_transient_compiler_error(error)) {
                            a->build_us = (now_ns() - t) / 1000;
                            SAY(a->err, "pipeline: %s", error.localizedDescription.UTF8String ?: "?");
                            return 0;
                        }
                        if (!pipeline) error = nil;
                    }
                }
#endif
                if (!pipeline) {
                    MTLMeshRenderPipelineDescriptor *d = [MTLMeshRenderPipelineDescriptor new];
                    d.meshFunction = first;
                    d.fragmentFunction = fragment;
                    targets(d.colorAttachments);
                    d.depthAttachmentPixelFormat = (MTLPixelFormat)a->depth;
                    d.stencilAttachmentPixelFormat = (MTLPixelFormat)a->stencil;
                    d.rasterSampleCount = a->samples ? a->samples : 1;
                    d.alphaToCoverageEnabled = a->alpha_to_coverage != 0;
                    if (threads) {
                        d.maxTotalThreadsPerMeshThreadgroup = threads;
                        if ((threads & 31) == 0) d.meshThreadgroupSizeIsMultipleOfThreadExecutionWidth = YES;
                        apply_mesh_req_tpg(d, mx, my, mz);
                    }
                    if (!mtl4_compiler_active && use_binary_archive_kind(ARCHIVE_KIND_MESH)) {
                        d.binaryArchives = read_archives_by_kind[ARCHIVE_KIND_MESH];
                        pipeline = [device newRenderPipelineStateWithMeshDescriptor:d options:MTLPipelineOptionFailOnBinaryArchiveMiss reflection:nil error:nil];
                    }
                    if (pipeline) {
                        atomic_fetch_add(&archive_hits, 1);
                    } else {
                        if (!mtl4_compiler_active && use_binary_archive_kind(ARCHIVE_KIND_MESH)) atomic_fetch_add(&archive_misses, 1);
                        d.binaryArchives = nil;
                        int has_color = 0;
                        for (int ci = 0; ci < 8; ci++) if (a->colors[ci] && ((a->blend[ci] >> 27) & 15)) has_color = 1;
                        if (!mtl4_compiler_active && prebuild_mode() && archive_write_enabled() && fragment && has_color) {
                            if (!prebuild_archive_add(ARCHIVE_KIND_MESH, "mesh",
                                ^BOOL(id<MTLBinaryArchive> wa, NSError **e) {
                                    return [wa addMeshRenderPipelineFunctionsWithDescriptor:d error:e];
                                }, &error)) {
                                SAY(a->err, "pipeline: %s", error.localizedDescription.UTF8String ?: "?");
                                return 0;
                            }
                            a->build_us = (now_ns() - t) / 1000;
                            a->handle = 0;
                            a->ok = 1;
                            return 0;
                        }
                        pipeline = compile_with_retry("mesh", &error, ^id(NSError **e) {
                            return [device newRenderPipelineStateWithMeshDescriptor:d options:MTLPipelineOptionNone reflection:nil error:e];
                        });
                        if (pipeline && fragment && has_color && !mtl4_compiler_active) {
                            atomic_fetch_add(&archive_added, 1);
                            enqueue_archive_add(ARCHIVE_KIND_MESH, ^(id<MTLBinaryArchive> wa, NSString *wp) {
                                NSError *e = nil;
                                if (![wa addMeshRenderPipelineFunctionsWithDescriptor:d error:&e])
                                    archive_warn(&archive_add_failures, "mesh pipeline registration", wp, e.localizedDescription.UTF8String);
                            });
                        }
                    }
                }
            } else if (a->kind == 3) {
                long payload = number(json, "max_payload_size_in_bytes", 0);
                long prims = number(json, "max_input_primitives_per_mesh_threadgroup", 0);
                if (vertex_output <= 0 || payload <= 0 || prims <= 0) {
                    SAY(a->err, "geometry emulation sizes: vertex output %ld, payload %ld, primitives %ld", vertex_output, payload, prims);
                    return 0;
                }
#if WINMAC_HAVE_MTL4
                if (mtl4_compiler_active && mtl4_compilers[ARCHIVE_KIND_GEOM][0]) {
                    if (@available(macOS 26.0, *)) {
                        MTL4MeshRenderPipelineDescriptor *d4 = [MTL4MeshRenderPipelineDescriptor new];
                        d4.objectFunctionDescriptor = mtl4_fn_desc(&first_fn);
                        d4.meshFunctionDescriptor = mtl4_fn_desc(&geom_fn);
                        d4.fragmentFunctionDescriptor = fragment ? mtl4_fn_desc(&frag_fn) : nil;
                        mtl4_fill_color_attachments(d4.colorAttachments, a);
                        d4.rasterSampleCount = a->samples ? a->samples : 1;
                        d4.alphaToCoverageState = a->alpha_to_coverage ? MTL4AlphaToCoverageStateEnabled : MTL4AlphaToCoverageStateDisabled;
                        d4.rasterizationEnabled = YES;
                        pipeline = mtl4_build_render_pipeline(ARCHIVE_KIND_GEOM, "geom-mtl4", d4, &error);
                        if (pipeline && prebuild_mode()) {
                            a->build_us = (now_ns() - t) / 1000;
                            a->handle = 0;
                            a->ok = 1;
                            return 0;
                        }
                        if (!pipeline && is_transient_compiler_error(error)) {
                            a->build_us = (now_ns() - t) / 1000;
                            SAY(a->err, "pipeline: %s", error.localizedDescription.UTF8String ?: "?");
                            return 0;
                        }
                        if (!pipeline) error = nil;
                    }
                }
#endif
                if (!pipeline) {
                    MTLMeshRenderPipelineDescriptor *d = [MTLMeshRenderPipelineDescriptor new];
                    d.objectFunction = first;
                    d.meshFunction = geometry;
                    d.fragmentFunction = fragment;
                    targets(d.colorAttachments);
                    d.depthAttachmentPixelFormat = (MTLPixelFormat)a->depth;
                    d.stencilAttachmentPixelFormat = (MTLPixelFormat)a->stencil;
                    d.rasterSampleCount = a->samples ? a->samples : 1;
                    d.alphaToCoverageEnabled = a->alpha_to_coverage != 0;
                    if (!mtl4_compiler_active && use_binary_archive_kind(ARCHIVE_KIND_GEOM)) {
                        d.binaryArchives = read_archives_by_kind[ARCHIVE_KIND_GEOM];
                        pipeline = [device newRenderPipelineStateWithMeshDescriptor:d options:MTLPipelineOptionFailOnBinaryArchiveMiss reflection:nil error:nil];
                    }
                    if (pipeline) {
                        atomic_fetch_add(&archive_hits, 1);
                    } else {
                        if (!mtl4_compiler_active && use_binary_archive_kind(ARCHIVE_KIND_GEOM)) atomic_fetch_add(&archive_misses, 1);
                        d.binaryArchives = nil;
                        int has_color = 0;
                        for (int ci = 0; ci < 8; ci++) if (a->colors[ci] && ((a->blend[ci] >> 27) & 15)) has_color = 1;
                        if (!mtl4_compiler_active && prebuild_mode() && archive_write_enabled() && fragment && has_color) {
                            if (!prebuild_archive_add(ARCHIVE_KIND_GEOM, "geom",
                                ^BOOL(id<MTLBinaryArchive> wa, NSError **e) {
                                    return [wa addMeshRenderPipelineFunctionsWithDescriptor:d error:e];
                                }, &error)) {
                                SAY(a->err, "pipeline: %s", error.localizedDescription.UTF8String ?: "?");
                                return 0;
                            }
                            a->build_us = (now_ns() - t) / 1000;
                            a->handle = 0;
                            a->ok = 1;
                            return 0;
                        }
                        pipeline = compile_with_retry("geom", &error, ^id(NSError **e) {
                            return [device newRenderPipelineStateWithMeshDescriptor:d options:MTLPipelineOptionNone reflection:nil error:e];
                        });
                        if (pipeline && fragment && has_color && !mtl4_compiler_active) {
                            atomic_fetch_add(&archive_added, 1);
                            enqueue_archive_add(ARCHIVE_KIND_GEOM, ^(id<MTLBinaryArchive> wa, NSString *wp) {
                                NSError *e = nil;
                                if (![wa addMeshRenderPipelineFunctionsWithDescriptor:d error:&e])
                                    archive_warn(&archive_add_failures, "geom pipeline registration", wp, e.localizedDescription.UTF8String);
                            });
                        }
                    }
                }
                // Whole triangles: as many as the payload holds and an
                // object thread group runs.
                long most = pipeline ? (long)pipeline.maxTotalThreadsPerObjectThreadgroup : 0;
                long vertices = payload / vertex_output / 3 * 3;
                if (vertices > most / 3 * 3) vertices = most / 3 * 3;
                if (pipeline && vertices < 3) {
                    SAY(a->err, "geometry emulation: a %ld-byte vertex leaves no triangle in %ld payload bytes", vertex_output, payload);
                    return 0;
                }
                a->threads[0] = (u64)vertices;
                a->threads[1] = (u64)prims;
                a->threads[2] = (u64)number(json, "instance_count", 1);
            } else {
                SAY(a->err, "graphics kind %llu unknown", a->kind);
                return 0;
            }
            a->build_us = (now_ns() - t) / 1000;
            if (!pipeline) {
                SAY(a->err, "pipeline: %s", error.localizedDescription.UTF8String ?: "?");
                return 0;
            }
            if (prebuild_mode()) {
                a->handle = 0;
                a->ok = 1;
                return 0;
            }
            // Attach the hint to the PSO itself. Reused handle addresses and
            // parallel pipeline creation cannot leave a stale HUD match.
            if (fg_ui_split_enabled && fg_composite_blend(a))
                objc_setAssociatedObject(pipeline, &fg_composite_tag, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (fg_pass_capture_enabled() && a->fragment) {
                unsigned cwrites = 0;
                for (int ci = 0; ci < 8; ci++) {
                    if (a->colors[ci] && ((a->blend[ci] >> 27) & 15)) cwrites |= (1u << ci);
                }
                if (cwrites) {
                    objc_setAssociatedObject(pipeline, &fg_color_writes_key, @(cwrites), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
            }
            a->handle = hand_out(pipeline);
            a->ok = 1;
        }
    return 0;
}

// 13: a depth-stencil state. Compares are MTLCompareFunction values, the
// stencil operations MTLStencilOperation values (front, then back face:
// fail, depth fail, pass, compare).
struct depth_args { u64 compare, write, stencil, front[4], back[4], read_mask, write_mask, ok, handle; };
static NTSTATUS make_depth(void *p)
{
    struct depth_args *a = p;
    @autoreleasepool {
        MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
        d.depthCompareFunction = (MTLCompareFunction)a->compare;
        d.depthWriteEnabled = a->write != 0;
        if (a->stencil) {
            MTLStencilDescriptor *faces[2] = {[MTLStencilDescriptor new], [MTLStencilDescriptor new]};
            const u64 *ops[2] = {a->front, a->back};
            for (int f = 0; f < 2; f++) {
                faces[f].stencilFailureOperation = (MTLStencilOperation)ops[f][0];
                faces[f].depthFailureOperation = (MTLStencilOperation)ops[f][1];
                faces[f].depthStencilPassOperation = (MTLStencilOperation)ops[f][2];
                faces[f].stencilCompareFunction = (MTLCompareFunction)ops[f][3];
                faces[f].readMask = (uint32_t)a->read_mask;
                faces[f].writeMask = (uint32_t)a->write_mask;
            }
            d.frontFaceStencil = faces[0];
            d.backFaceStencil = faces[1];
        }
        id<MTLDepthStencilState> state = [device newDepthStencilStateWithDescriptor:d];
        if (!state) return 0;
        if (fg_pass_capture_enabled() && a->write && (MTLCompareFunction)a->compare != MTLCompareFunctionNever) {
            objc_setAssociatedObject(state, &fg_depth_compare_key, @((unsigned)a->compare), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        a->handle = hand_out(state);
        a->ok = 1;
    }
    return 0;
}
