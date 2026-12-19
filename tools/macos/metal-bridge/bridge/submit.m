// Entries 7 and 8: encoding a stream into a command buffer, and waiting for a serial.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// 7: encodes one stream into one command buffer and commits it. `serial`
// gets the number the completion word reaches when the GPU has finished it.
// `bad` names the word where decoding stopped, when it did.
struct submit_args { u64 stream, words, ok, serial, bad; };
struct wait_args { u64 serial, timeout_ms, done; };

static int bindings_enabled(void)
{
    static dispatch_once_t once;
    static int enabled;
    dispatch_once(&once, ^{
        const char *setting = getenv("WINMAC_BIND_REUSE");
        enabled = setting && !strcmp(setting, "1");
    });
    return enabled;
}

struct bound_args {
    const uint8_t *bytes;
    u64 length;
};

static inline bool same_args(struct bound_args bound, const void *bytes, u64 length, u64 limit)
{
    return length && length <= limit && bound.length == length && !memcmp(bound.bytes, bytes, length);
}

static inline void bind_compute_args(id<MTLComputeCommandEncoder> encoder, const void *bytes, u64 length,
                                     id<MTLBuffer> tlab, uint8_t *base, u64 capacity, u64 *used,
                                     int *bound, struct bound_args *cache)
{
    if (cache && *bound && same_args(*cache, bytes, length, 1024)) return;
    if (base && length && *used + length <= capacity) {
        u64 offset = *used;
        memcpy(base + offset, bytes, length);
        if (cache) *cache = (struct bound_args){base + offset, length};
        *used += (length + 15) & ~15ull;
        if (*bound) [encoder setBufferOffset:offset atIndex:2];
        else [encoder setBuffer:tlab offset:offset atIndex:2];
        *bound = 1;
    } else {
        [encoder setBytes:bytes length:length atIndex:2];
        *bound = 0;
    }
}

#include "mtl4-cmd-state.h"
#include "mtl4-fx.h"
#include "mtl4-cmd-submit.h"

static NTSTATUS submit(void *p)
{
    struct submit_args *a = p;
    if (mtl4_cmd_active()) return submit_mtl4(a);
    @autoreleasepool {
        const u64 *w = (const u64 *)(uintptr_t)a->stream;
        // Encoded and committed under the submit lock, in one piece: fence
        // waits are ordered as encoded (see `present`).
        pthread_mutex_lock(&submit_lock);
        if (fg_composite_target && fg_tail_target_write_op(fg_composite_target, w, 0, a->words)) fg_composite_target = nil;
        id<MTLCommandBuffer> commands = nil;
        // WINMAC_METAL_ERROR_ENCODERS: the encoders' states kept for an error, and what is noted for a labelled one.
        NSMutableDictionary<NSString *, NSMutableString *> *enc_notes = nil;
        NSMutableString *enc_note = nil;
        struct rt_write_run rt_run = {0};
        const int rt_overlap = rt_overlap_on();
        int enc_is_decode = 0;
        MTLCommandBufferDescriptor *cd = nil;
        if (error_encoders()) {
            cd = [MTLCommandBufferDescriptor new];
            cd.retainedReferences = NO;
            cd.errorOptions = MTLCommandBufferErrorOptionEncoderExecutionStatus;
            commands = [queue commandBufferWithDescriptor:cd];
            enc_notes = [NSMutableDictionary new];
        } else {
            commands = [queue commandBufferWithUnretainedReferences];
        }
#define ENC_LABEL(e, letter) if (enc_notes) { (e).label = [NSString stringWithFormat:@"%c%llu k%llu", letter, at, kind]; }
#define ENC_NOTED(e, letter) if (enc_notes) { ENC_LABEL(e, letter) enc_note = [NSMutableString new]; enc_notes[(e).label] = enc_note; }
        id<MTLCounterSampleBuffer> gt_sb = nil;
        struct gt_rec gt_rec[GT_MAX];
        int gt_n = 0;
        struct gt_rec *gt_cur = NULL;
        uint32_t gt_pre[3] = {0, 0, 0}; u64 gt_pre_bytes = 0;
#define GT_PRE() do { gt_cur->pre_copies = gt_pre[0]; gt_cur->pre_fills = gt_pre[1]; gt_cur->pre_tex = gt_pre[2]; gt_cur->pre_bytes = gt_pre_bytes; \
                      gt_pre[0] = gt_pre[1] = gt_pre[2] = 0; gt_pre_bytes = 0; } while (0)
        if (gt_enabled()) {
            MTLCounterSampleBufferDescriptor *sd = [MTLCounterSampleBufferDescriptor new];
            sd.counterSet = gt_set;
            sd.storageMode = MTLStorageModeShared;
            sd.sampleCount = 2 * GT_MAX;
            gt_sb = [device newCounterSampleBufferWithDescriptor:sd error:nil];
        }
        id<MTLComputeCommandEncoder> compute = nil;
        id<MTLBlitCommandEncoder> blit = nil;
        id<MTLRenderCommandEncoder> render = nil;
        // WINMAC_METAL_RT: the encoder of a run of structure builds, ended with the run (END_ACCEL), and their scratch.
        id<MTLAccelerationStructureCommandEncoder> accel = nil;
        id<MTLBuffer> rt_scratch = nil;
        u64 rt_scratch_used = 0;
        int rt_scratch_slot = -1;
        u64 cur_cpipe = 0, cur_ch0 = 0, cur_ch1 = 0;
        int cur_ctlab = 0, cur_rtlab[4] = {0, 0, 0, 0};
        const bool reuse_args = bindings_enabled();
        struct bound_args compute_args = {0}, render_args[4] = {0};
        const u64 *vertex_slots[25] = {0};
        struct draw_info last_info = {0};
        bool has_info = false, object_scratch = false;
        u64 cur_rpipe = 0, cur_rdstate = ~0ull, cur_rh[4][2] = {{0}};
        u64 cur_raster[7] = {0}, cur_blend[2] = {0}, cur_sref[2] = {0};
        int cur_has_raster = 0, cur_has_blend = 0, cur_has_sref = 0;
        const int profile_cpu = ct_on();
        int compute_dirty = 0, compute_need_barrier = 0, render_dirty = 0, render_need_barrier = 0, rect_expanded_next = 0;
        int compute_conc = 0, want_conc = 0;
        // Serial compute encoders match D3DMetal (`[commands computeCommandEncoder]`)
        // and prevent races when a title dispatches back-to-back compute passes
        // on the same UAV without an intervening UAV barrier.
        // `WINMAC_METAL_SERIAL_COMPUTE` (unset is 1 here):
        // - `1`: `MTLDispatchTypeSerial`, each dispatch after the one before it.
        // - `pipeline` (2): concurrent encoders, and a memory barrier of the bridge's own wherever the
        //   compute pipeline changes, so dispatches of one pipeline overlap and passes stay ordered.
        // - `direct` (3): as `pipeline`, but only a direct dispatch (`K_DISPATCH`) of another pipeline
        //   gets that barrier; indirect dispatches overlap until the title's own barrier.
        // - `0`: concurrent encoders ordered by the title's barriers alone.
        static int serial_compute = -1;
        if (serial_compute < 0) {
            const char *v = getenv("WINMAC_METAL_SERIAL_COMPUTE");
            if (!v || !v[0]) serial_compute = 1;
            else if (strcmp(v, "pipeline") == 0) serial_compute = 2;
            else if (strcmp(v, "direct") == 0) serial_compute = 3;
            else if (strcmp(v, "0") == 0) serial_compute = 0;
            else serial_compute = 1;
            if (serial_compute != 1)
                fprintf(stderr, "winmac_metal: compute encoders are concurrent (WINMAC_METAL_SERIAL_COMPUTE=%s): %s\n", v,
                        serial_compute == 2 ? "a barrier at every change of pipeline"
                        : serial_compute == 3 ? "a barrier where a direct dispatch changes the pipeline"
                        : "The title's barriers alone");
        }
        // WINMAC_METAL_DIRECT_INDIRECT_COMPUTE (unset is 0 here): an indirect compute
        // dispatch of one record and no count buffer runs from the title's own arguments, with no clamp dispatch
        // ahead of it and no encoder ended for one. `1`: always. `2`: the encoder is ended first (a fence) where
        // work of this encoder may have written the arguments: after a barrier, or where the pipeline changes.
        // 3 fences after explicit barriers and emits an in-encoder compute memory barrier on pipeline changes.
        // 4 relaxes mode 2 only between consecutive indirect consumers of the same indirect argument address
        // (buffer + offset), emitting an in-encoder compute memory barrier on pipeline changes.
        // This assumes the title marks writes between those consumers with a barrier.
        // The clamp it leaves out caps a record's groups; a title's record of garbage is the GPU's to run.
        static int direct_ind_c = -1;
        if (direct_ind_c < 0) {
            const char *v = getenv("WINMAC_METAL_DIRECT_INDIRECT_COMPUTE");
            direct_ind_c = (v && v[0]) ? atoi(v) : 0;
            if (direct_ind_c > 0)
                fprintf(stderr, "winmac_metal: single uncounted indirect dispatches run from the title's arguments (WINMAC_METAL_DIRECT_INDIRECT_COMPUTE=%d)\n", direct_ind_c);
        }
        u64 previous_indirect_buffer = 0;
        int compute_wrote_since_enc = 0, ind_c_saw_barrier = 0;
        static id<MTLDepthStencilState> default_depth = nil;
        if (!default_depth) {
            MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
            dd.depthCompareFunction = MTLCompareFunctionAlways;
            dd.depthWriteEnabled = NO;
            default_depth = [device newDepthStencilStateWithDescriptor:dd];
        }
        u64 pass_w = 0, pass_h = 0;
        MTLRenderPassDescriptor *fg_pass_desc = nil;
        unsigned fg_pipe_writes = 0, fg_draw_writes = 0;
        int fg_pipe_rev_z = -1, fg_draw_rev_z = -1;
#define RESET_COMPUTE_CACHE() do { previous_indirect_buffer = 0; cur_cpipe = 0; cur_ch0 = 0; cur_ch1 = 0; cur_ctlab = 0; } while (0)
#define RESET_RENDER_CACHE() do { if (reuse_args) { has_info = object_scratch = false; memset(vertex_slots, 0, sizeof vertex_slots); } \
    cur_rpipe = 0; cur_rdstate = ~0ull; memset(cur_rh, 0, sizeof(cur_rh)); memset(cur_rtlab, 0, sizeof(cur_rtlab)); cur_has_raster = 0; cur_has_blend = 0; cur_has_sref = 0; fg_pipe_writes = 0; fg_pipe_rev_z = -1; } while (0)
#define END_COMPUTE if (compute) { if (compute_need_barrier && profile_cpu) atomic_fetch_add(&bar_skipped, 1); [compute updateFence:fence]; [compute endEncoding]; compute = nil; rt_run.buffer = 0; enc_is_decode = 0; compute_dirty = 0; compute_need_barrier = 0; compute_conc = 0; compute_wrote_since_enc = 0; ind_c_saw_barrier = 0; RESET_COMPUTE_CACHE(); }
#define END_BLIT if (blit) { [blit updateFence:fence]; [blit endEncoding]; blit = nil; }
#define END_RENDER if (render) { [render updateFence:fence afterStages:ALL_RENDER]; [render endEncoding]; \
    if (fg_pass_desc) { fg_pass_note_m3_pass(fg_pass_desc, fg_draw_writes, fg_draw_rev_z); fg_pass_desc = nil; fg_draw_writes = 0; fg_draw_rev_z = -1; } \
    render = nil; render_dirty = 0; render_need_barrier = 0; rect_expanded_next = 0; pass_w = 0; pass_h = 0; RESET_RENDER_CACHE(); }
#define FLUSH_COMPUTE_BARRIER() do { if (compute_need_barrier) { [compute memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures]; if (profile_cpu) atomic_fetch_add(&bar_sent, 1); compute_need_barrier = 0; compute_dirty = 0; } } while (0)
#define FLUSH_RENDER_BARRIER() do { if (render_need_barrier) { [render memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures afterStages:ALL_RENDER beforeStages:ALL_RENDER]; render_need_barrier = 0; render_dirty = 0; } } while (0)
#define COMPUTE if (compute && compute_conc != want_conc) { END_COMPUTE } \
        if (!compute) { END_BLIT END_RENDER compute_conc = want_conc; if (profile_cpu) atomic_fetch_add(&enc_compute, 1); \
            if (gt_sb && gt_n < GT_MAX) { \
                MTLComputePassDescriptor *cpd = [MTLComputePassDescriptor computePassDescriptor]; \
                cpd.dispatchType = (serial_compute == 1 && !want_conc) ? MTLDispatchTypeSerial : MTLDispatchTypeConcurrent; \
                cpd.sampleBufferAttachments[0].sampleBuffer = gt_sb; \
                cpd.sampleBufferAttachments[0].startOfEncoderSampleIndex = 2 * gt_n; \
                cpd.sampleBufferAttachments[0].endOfEncoderSampleIndex = 2 * gt_n + 1; \
                compute = [commands computeCommandEncoderWithDescriptor:cpd]; \
                gt_cur = &gt_rec[gt_n++]; memset(gt_cur, 0, sizeof *gt_cur); GT_PRE(); \
            } else { \
                gt_cur = NULL; \
                compute = [commands computeCommandEncoderWithDispatchType:(serial_compute == 1 && !want_conc) ? MTLDispatchTypeSerial : MTLDispatchTypeConcurrent]; \
            } \
            ENC_NOTED(compute, 'C') \
            [compute waitForFence:fence]; }
#define BLIT if (!blit) { END_COMPUTE END_RENDER \
            blit = [commands blitCommandEncoder]; if (profile_cpu) atomic_fetch_add(&enc_blit, 1); \
            ENC_LABEL(blit, 'B') \
            [blit waitForFence:fence]; }
#define END_ACCEL if (accel) { [accel updateFence:fence]; [accel endEncoding]; accel = nil; gt_cur = NULL; }
// (WINMAC_METAL_GPU_TIMES: a structure encoder is timed as a compute encoder is, under the pipeline number GT_ACCEL;
// the bridge's own kernels under GT_DECODE + pass, GT_POSITIONS and GT_VIEW: GT_OWN marks an encoder for one.)
#define GT_ACCEL 0xACCE10ull
#define GT_DECODE 0xDEC0D0ull
#define GT_POSITIONS 0xC0B1E0ull
#define GT_VIEW 0x51E3E0ull
// Name each ambient pass separately so its time is not charged to the preceding title program.
#define GT_AMBIENT 0xA8B100ull
#define GT_OWN(tag) { static int gt_split = -1; \
            if (gt_split < 0) { const char *e = getenv("WINMAC_METAL_GPU_TIMES"); gt_split = e && atoi(e) >= 2; } \
            if (gt_split && compute && gt_cur && gt_cur->last_pipe != (tag)) { END_COMPUTE } }
#define GT_OWNED(tag) if (gt_cur && compute) { if (gt_cur->calls++ == 0) { gt_cur->pipe = (tag); gt_cur->pipes = 1; } \
            else if (gt_cur->last_pipe != (tag)) gt_cur->pipes++; \
            gt_cur->last_pipe = (tag); }
#define ACCEL if (!accel) { END_COMPUTE END_BLIT END_RENDER \
            if (gt_sb && gt_n < GT_MAX) { \
                MTLAccelerationStructurePassDescriptor *apd = [MTLAccelerationStructurePassDescriptor accelerationStructurePassDescriptor]; \
                apd.sampleBufferAttachments[0].sampleBuffer = gt_sb; \
                apd.sampleBufferAttachments[0].startOfEncoderSampleIndex = 2 * gt_n; \
                apd.sampleBufferAttachments[0].endOfEncoderSampleIndex = 2 * gt_n + 1; \
                accel = [commands accelerationStructureCommandEncoderWithDescriptor:apd]; \
                gt_cur = &gt_rec[gt_n++]; memset(gt_cur, 0, sizeof *gt_cur); GT_PRE(); \
                gt_cur->pipe = GT_ACCEL; gt_cur->pipes = 1; gt_cur->last_pipe = GT_ACCEL; \
            } else { \
                gt_cur = NULL; \
                accel = [commands accelerationStructureCommandEncoder]; \
            } \
            ENC_NOTED(accel, 'A') \
            [accel waitForFence:fence]; }
        // WINMAC_METAL_GPU_TIMES at 2 or more: bottom builds, bottom refits and top builds are timed apart
        // (pipeline numbers GT_ACCEL, +1 and +2), each kind in an encoder of its own.
#define GT_ACCEL_KIND(tag) if (accel && gt_cur && gt_env_level() >= 2 && gt_cur->pipe != (tag)) { END_ACCEL } \
            ACCEL \
            if (gt_cur && gt_env_level() >= 2) { gt_cur->pipe = (tag); gt_cur->last_pipe = (tag); }
        // A build's scratch: `need` bytes of `rt_scratch` at `rt_at`; the encoder ends first where the buffer is used up.
#define RT_SCRATCH(need) u64 rt_need = ((need) + 255) & ~255ull, rt_at = 0; \
            if (rt_scratch && rt_scratch_used + rt_need > rt_scratch.length) { END_ACCEL rt_scratch_used = 0; } \
            rt_at = rt_scratch_used; rt_scratch_used += rt_need;
        // The builds that follow a build go into its encoder.
#define END_ACCEL_RUN { u64 nk = at + len < a->words ? (w[at + len] & 0xffff) : 0; \
            if (nk != K_BUILD_BOTTOM && nk != K_BUILD_TOP && nk != K_RT_COPY && nk != K_RT_SIZE) { END_ACCEL } }
        // A MetalFX scaler is encoded into a retained command buffer of its own. What was
        // encoded so far is committed ahead of it (its residency committed as at the submit's end), and the rest of
        // the submission goes on in a new command buffer; the queue runs the three in order.
        NSMutableArray *cb_retain = nil;
#define FLUSH_PRE_MFX() do { \
            END_COMPUTE END_BLIT END_RENDER \
            os_unfair_lock_lock(&residency_lock); \
            drain_pending_residency(); \
            if (residency_dirty) { pace_residency(residency); if (keep_ms() || detach_on()) keep_resident(); residency_dirty = 0; } \
            os_unfair_lock_unlock(&residency_lock); \
            id<MTLCommandBuffer> _pre_cb = commands; \
            /* The completion block captures the old dictionary. Never mutate it after commit. */ \
            NSDictionary *pre_notes = enc_notes; \
            if (enc_notes) { enc_notes = [NSMutableDictionary new]; enc_note = nil; } \
            [_pre_cb addCompletedHandler:^(id<MTLCommandBuffer> done) { \
                atomic_fetch_sub(&cb_inflight, 1); atomic_store(&cb_last_done_ns, now_ns()); \
                if (done.status == MTLCommandBufferStatusError && error_word) { atomic_fetch_add(error_word, 1); report_error(done, 0, pre_notes); } \
                if (gpu_word && done.status == MTLCommandBufferStatusCompleted \
                    && done.GPUEndTime > done.GPUStartTime && (done.GPUEndTime - done.GPUStartTime) < 60.0) \
                    atomic_fetch_add(gpu_word, (u64)((done.GPUEndTime - done.GPUStartTime) * 1e9)); \
            }]; \
            atomic_fetch_add(&cb_inflight, 1); atomic_store(&cb_last_commit_ns, now_ns()); \
            commit_timed(_pre_cb); \
            commands = cd ? [queue commandBufferWithDescriptor:cd] : [queue commandBufferWithUnretainedReferences]; \
        } while (0)
        // Indirect commands + TLAB arguments: pre-size pooled scratch and TLAB
        // shared buffers in one pass so dispatches/draws use `setBufferOffset:`
        // instead of per-call `setBytes:`.
        u64 indirect = 0, scratch_bytes = 16, tlab_bytes = 0, direct_count = 0;
        int has_indirect_draws = 0;
        u64 rect_expands = 0, rect_scratch_bytes = 0;
        u64 rt_scratch_bytes = 0, rt_scratch_one = 0, *rt_scratch_serial_slot = NULL;
        for (u64 i = 0; i < a->words;) {
            u64 h = w[i], k = h & 0xffff, l = (h >> 16) & 0xffff;
            if (!l || l > a->words - i) break;
            if (k == K_DISPATCH && l == 12) {
                tlab_bytes += (w[i + 5] + 15) & ~15ull;
            } else if (k == K_ARGS && l == 6) {
                tlab_bytes += (w[i + 3] + 15) & ~15ull;
            } else if (k == K_INDIRECT && l == 17) {
                indirect++;
                // Preserve ordinal slots for mixed streams, including direct dispatches.
                u64 bytes = clamp_bytes(w + i + 1, direct_ind_c);
                scratch_bytes += bytes;
                direct_count += bytes == 0;
                has_indirect_draws |= w[i + 1] != 2;
                if (w[i + 1] == 2) tlab_bytes += (w[i + 13] + 15) & ~15ull;
            } else if (k == K_EXPAND_RECTS_INDIRECT && l >= 9) {
                rect_expands++;
                u64 out_b = w[i + 5] * 6ull * (w[i + 4] & 0xffffffffu);
                rect_scratch_bytes += (out_b + 15) & ~15ull;
            } else if ((k == K_BUILD_BOTTOM && l >= 6) || (k == K_BUILD_TOP && l == 9)) {
                u64 need = (w[i + 3] + 255) & ~255ull;
                rt_scratch_bytes += need;
                if (need > rt_scratch_one) rt_scratch_one = need;
            }
            i += l;
        }
        if (rt_scratch_bytes) {
            // One private buffer for the submission's builds, reused once the GPU has finished the submission before.
            static u64 rt_serial[8];
            static __strong id<MTLBuffer> rt_buf[8];
            u64 want = rt_scratch_bytes < RT_SCRATCH_MOST ? rt_scratch_bytes : (rt_scratch_one > RT_SCRATCH_MOST ? rt_scratch_one : RT_SCRATCH_MOST);
            u64 rt_done = event.signaledValue;
            for (int i = 0; i < 8 && !rt_scratch; i++)
                if (rt_buf[i] && rt_serial[i] <= rt_done && rt_buf[i].length >= want) { rt_scratch = rt_buf[i]; rt_scratch_slot = i; }
            if (!rt_scratch) {
                rt_scratch = [device newBufferWithLength:(want + 65535) & ~65535ull options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked];
                for (int i = 0; i < 8 && rt_scratch && rt_scratch_slot < 0; i++)
                    if (!rt_buf[i] || rt_serial[i] <= rt_done) { rt_buf[i] = rt_scratch; rt_scratch_slot = i; }
            }
            // In use until this submission's serial is known and finished (set below).
            if (rt_scratch_slot >= 0) rt_serial[rt_scratch_slot] = ~0ull;
            rt_scratch_serial_slot = rt_scratch_slot >= 0 ? &rt_serial[rt_scratch_slot] : NULL;
        }
        id<MTLBuffer> rect_scratch = rect_scratch_bytes > 0 ? rect_expand_scratch_buf(rect_scratch_bytes, &cb_retain) : nil;
        u64 *rect_offs = rect_expands ? calloc(rect_expands, sizeof(u64)) : NULL;
        u64 rect_scratch_used = 0, rect_seen = 0, rect_prepped = 0;
        static u64 scratch_serial[32];
        static __strong id<MTLBuffer> scratch_buf[32];
        id<MTLBuffer> scratch = nil;
        int scratch_slot = -1;
        u64 *clamped_at = NULL, scratch_used = 16, indirect_seen = 0;
        int need_scratch = indirect != direct_count;
        if (profile_cpu && direct_count) {
            atomic_fetch_add(&scratch_saved, direct_count * (32 + sizeof(struct clamp_job)));
            if (!need_scratch) atomic_fetch_add(&scratch_skips, 1);
        }
        u64 done_serial = (need_scratch || tlab_bytes) ? event.signaledValue : 0;
        if (need_scratch) {
            for (int i = 0; i < 32; i++) {
                if (scratch_buf[i] && scratch_serial[i] <= done_serial && scratch_buf[i].length >= scratch_bytes) {
                    scratch = scratch_buf[i];
                    scratch_slot = i;
                    break;
                }
            }
            if (!scratch) {
                u64 want = (scratch_bytes + 65535) & ~65535ull;
                scratch = [device newBufferWithLength:want options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
                if (scratch) {
                    for (int i = 0; i < 32; i++) {
                        if (!scratch_buf[i] || scratch_serial[i] <= done_serial) {
                            scratch_buf[i] = scratch;
                            scratch_slot = i;
                            break;
                        }
                    }
                }
            }
            if (scratch) memset(scratch.contents, 0, 16);
            clamped_at = calloc(indirect, sizeof(u64));
        }
        static u64 tlab_serial[32];
        static __strong id<MTLBuffer> tlab_buf[32];
        id<MTLBuffer> tlab = nil;
        uint8_t *tlab_ptr = NULL;
        u64 tlab_cap = 0, tlab_used = 0;
        int tlab_slot = -1;
        if (tlab_bytes) {
            for (int i = 0; i < 32; i++) {
                if (tlab_buf[i] && tlab_serial[i] <= done_serial && tlab_buf[i].length >= tlab_bytes) {
                    tlab = tlab_buf[i];
                    tlab_slot = i;
                    break;
                }
            }
            if (!tlab) {
                u64 want = (tlab_bytes + 262143) & ~262143ull;
                if (want < 1048576) want = 1048576;
                tlab = [device newBufferWithLength:want options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
                if (tlab) {
                    for (int i = 0; i < 32; i++) {
                        if (!tlab_buf[i] || tlab_serial[i] <= done_serial) {
                            tlab_buf[i] = tlab;
                            tlab_slot = i;
                            break;
                        }
                    }
                }
            }
            if (tlab) {
                tlab_ptr = (uint8_t *)tlab.contents;
                tlab_cap = tlab.length;
            }
        }
        u64 at = 0;
        int ok = 1;
        // The stream remains immutable until submit returns. Diagnostics can
        // refer to pass headers directly without copying 52 words twice.
        const u64 *cur_begin = NULL, *prev_begin = NULL;
        const u64 *depth_gather = NULL;
        int adj = 0, adj_bar = 0;
        while (at < a->words) {
            u64 header = w[at];
            u64 kind = header & 0xffff, len = (header >> 16) & 0xffff;
            if (len == 0 || at + len > a->words) { ok = 0; break; }
            const u64 *o = w + at + 1;
            if (profile_cpu && kind != K_PASS && kind != K_END_PASS) {
                if (adj && kind == K_BARRIER) { if (!adj_bar) atomic_fetch_add(&bp_bar, 1); adj_bar = 1; }
                else { adj = 0; adj_bar = 0; }
            }
            if (gt_cur && gt_cur->kind == 1 && render
                && (kind == K_DRAW || kind == K_DRAW_INDEXED || kind == K_DRAW_MESH || kind == K_DRAW_GEOMETRY))
                gt_cur->calls++;
            if (kind != K_RT_DECODE && kind != K_RT_POSITIONS) rt_run.buffer = 0;
            switch (kind) {
            case K_INDIRECT: {
                if (len != 17) { ok = 0; break; }
                if (o[0] != 2 && fg_pass_desc) {
                    fg_draw_writes |= fg_pipe_writes | (fg_pipe_rev_z >= 0 ? FG_DEPTH_WRITE : 0u);
                    if (fg_pipe_rev_z >= 0) fg_draw_rev_z = fg_pipe_rev_z;
                }
                FP_COUNT(o[0] == 2 ? o[8] : fp_rp);
                u64 k = indirect_seen++, records = o[4];
                if (!records) break;
                u64 off = ~0ull;
                if (o[0] == 2) {
                    COMPUTE
                    int direct = direct_dispatch(o, direct_ind_c);
                    u64 ind_addr = 0;
                    if (direct) {
                        __unsafe_unretained id<MTLBuffer> ind_buf = OBJ(o[1]);
                        ind_addr = ind_buf ? (ind_buf.gpuAddress + o[2]) : o[1];
                        enum indirect_fence reason = indirect_fence_for(direct_ind_c, ind_c_saw_barrier,
                            cur_cpipe && cur_cpipe != o[8], previous_indirect_buffer, ind_addr);
                        if (compute_wrote_since_enc && reason != IND_NONE) {
                            END_COMPUTE
                            COMPUTE
                            if (profile_cpu) {
                                atomic_fetch_add(&ind_direct_splits, 1);
                                if (reason == IND_SWITCH) atomic_fetch_add(&ind_switch_splits, 1);
                            }
                        }
                        off = 0;
                    } else if (clamped_at && clamped_at[k]) {
                        off = clamped_at[k];
                    } else if (scratch && clamped_at) {
                        // Batch all consecutive kind-2 K_INDIRECTs up to the next barrier/non-compute command.
                        u64 n_jobs = 0;
                        for (u64 si = at, sk = k; si < a->words;) {
                            u64 sh = w[si], sl = (sh >> 16) & 0xffff, skind = sh & 0xffff;
                            if (sl == 0) break;
                            if (skind == K_INDIRECT && sl == 17 && w[si + 1] == 2) {
                                // One the direct path takes needs no clamped copy.
                                int sdirect = direct_dispatch(w + si + 1, direct_ind_c);
                                if (!clamped_at[sk] && w[si + 5] && w[si + 2] && !sdirect) n_jobs++;
                                sk++;
                            } else if (skind != K_DISPATCH) {
                                break;
                            }
                            si += sl;
                        }
                        if (n_jobs > 0) {
                            u64 jobs_off = scratch_used;
                            scratch_used += n_jobs * sizeof(struct clamp_job);
                            struct clamp_job *jobs = (struct clamp_job *)((uint8_t *)scratch.contents + jobs_off);
                            u64 ji = 0;
                            for (u64 si = at, sk = k; si < a->words && ji < n_jobs;) {
                                u64 sh = w[si], sl = (sh >> 16) & 0xffff, skind = sh & 0xffff;
                                if (sl == 0) break;
                                if (skind == K_INDIRECT && sl == 17 && w[si + 1] == 2) {
                                    const u64 *co = w + si + 1;
                                    int sdirect = direct_dispatch(co, direct_ind_c);
                                    if (!clamped_at[sk] && co[4] && co[1] && !sdirect) {
                                        u64 out_off = scratch_used;
                                        scratch_used += (co[4] * 20 + 15) & ~15ull;
                                        __unsafe_unretained id<MTLBuffer> inb = OBJ(co[1]);
                                        __unsafe_unretained id<MTLBuffer> cntb = co[5] ? OBJ(co[5]) : nil;
                                        jobs[ji++] = (struct clamp_job){
                                            .in_gpu = inb.gpuAddress + co[2],
                                            .count_gpu = cntb ? (cntb.gpuAddress + co[6]) : 0,
                                            .out_off = (uint32_t)out_off,
                                            .kind = 2,
                                            .stride = (uint32_t)co[3],
                                            .records = (uint32_t)co[4],
                                            .counted = co[5] != 0,
                                            .widest = (uint32_t)co[7],
                                            .vertices = 0,
                                            ._pad = 0,
                                        };
                                        clamped_at[sk] = out_off;
                                    }
                                    sk++;
                                } else if (skind != K_DISPATCH) {
                                    break;
                                }
                                si += sl;
                            }
                            if (compute_dirty) {
                                [compute memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
                                compute_need_barrier = 0;
                                compute_dirty = 0;
                            }
                            dispatch_clamp_batch(compute, scratch, jobs_off, ji);
                            if (profile_cpu) atomic_fetch_add(&ind_clamp_batches, 1);
                            // End and restart the compute encoder so the indirect command
                            // processor waits on the MTLFence before reading clamped args
                            // from `scratch` (`MTLBarrierScopeBuffers` only orders shader
                            // buffer reads, not indirect dispatch fetches).
                            END_COMPUTE
                            COMPUTE
                        }
                        off = clamped_at[k] ? clamped_at[k] : ~0ull;
                    }
                    if (off == ~0ull) break;
                    if (profile_cpu) atomic_fetch_add(direct ? &ind_direct : &ind_clamped, 1);
                    // An indirect dispatch is counted for the GPU times as a dispatch is (its groups are the GPU's to know:
                    // shown as 0x0x0), and with WINMAC_METAL_GPU_TIMES at 2 or more its program has an encoder of its own.
                    // Uncounted, its time went to whichever dispatch came next in its encoder: an indirect dispatch of 3
                    // to 4.6 ms a frame was read as CS_SortRayTiles', which takes 12 us.
                    { static int gt_split = -1;
                      if (gt_split < 0) { const char *e = getenv("WINMAC_METAL_GPU_TIMES"); gt_split = e && atoi(e) >= 2; }
                      if (gt_split && compute && gt_cur && gt_cur->calls > 0 && gt_cur->last_pipe != o[8]) { END_COMPUTE COMPUTE } }
                    if (gt_cur) {
                        if (gt_cur->calls == 0) {
                            gt_cur->pipe = o[8]; gt_cur->pipes = 1; gt_cur->last_pipe = o[8];
                            gt_cur->tx = (uint32_t)o[13]; gt_cur->ty = (uint32_t)o[14]; gt_cur->tz = (uint32_t)o[15];
                        } else if (gt_cur->last_pipe != o[8]) { gt_cur->pipes++; gt_cur->last_pipe = o[8]; }
                        gt_cur->calls += (uint32_t)records;
                    }
                    FLUSH_COMPUTE_BARRIER();
                    if (compute_dirty && (serial_compute == 2 || (direct && direct_ind_c >= 3)) && cur_cpipe && cur_cpipe != o[8]) {
                        [compute memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
                        if (profile_cpu) atomic_fetch_add(&bar_auto, 1);
                        compute_dirty = 0;
                    }
                    if (cur_cpipe != o[8]) {
                        if (enc_notes && enc_note.length < 512) [enc_note appendFormat:@" indirect=%#llx@%llu", o[8], at];
                        [compute setComputePipelineState:OBJ(o[8])];
                        cur_cpipe = o[8];
                    }
                    if (o[9] && cur_ch0 != o[9]) { [compute setBuffer:OBJ(o[9]) offset:0 atIndex:0]; cur_ch0 = o[9]; }
                    if (o[10] && cur_ch1 != o[10]) { [compute setBuffer:OBJ(o[10]) offset:0 atIndex:1]; cur_ch1 = o[10]; }
                    bind_compute_args(compute, (const void *)(uintptr_t)o[11], o[12], tlab, tlab_ptr,
                                      tlab_cap, &tlab_used, &cur_ctlab, reuse_args ? &compute_args : NULL);
                    if (direct)
                        [compute dispatchThreadgroupsWithIndirectBuffer:OBJ(o[1]) indirectBufferOffset:o[2]
                                                 threadsPerThreadgroup:MTLSizeMake(o[13], o[14], o[15])];
                    else for (u64 r = 0; r < records; r++)
                        [compute dispatchThreadgroupsWithIndirectBuffer:scratch indirectBufferOffset:off + 20 * r
                                                 threadsPerThreadgroup:MTLSizeMake(o[13], o[14], o[15])];
                    compute_dirty = 1;
                    previous_indirect_buffer = direct ? ind_addr : 0;
                    compute_wrote_since_enc = 1;
                    break;
                }
                if (!render) { ok = 0; break; }
                off = clamped_at ? clamped_at[k] : 0;
                if (!off || off == ~0ull) break;
                FLUSH_RENDER_BARRIER();
                render_dirty = 1;
                if (o[0] == 4 || o[0] == 5) {
                    uint32_t vertices = (uint32_t)o[8], prims = (uint32_t)o[9];
                    if (!vertices || !prims) break;
                    struct draw_info info = {
                        .index_type = (uint16_t)(o[0] == 5 ? o[11] : 0), .topology = 3,
                        .primitives_per_mesh_group = (uint16_t)prims, .object_group_vertices = (uint16_t)vertices,
                        .mesh_group_primitives = (uint16_t)prims, .geometry_instances = (uint16_t)(o[10] ? o[10] : 1),
                        .index_buffer = o[0] == 5 ? o[12] : 0,
                    };
                    if (!reuse_args || !has_info || memcmp(&last_info, &info, sizeof(info))) {
                        [render setObjectBytes:&info length:sizeof(info) atIndex:5];
                        [render setMeshBytes:&info length:sizeof(info) atIndex:5];
                        last_info = info;
                        has_info = true;
                    }
                    for (u64 r = 0; r < records; r++) {
                        u64 rec = off + 32 * r;
                        if (reuse_args && object_scratch) {
                            [render setObjectBufferOffset:rec atIndex:4];
                        } else {
                            [render setObjectBuffer:scratch offset:rec atIndex:4];
                            object_scratch = true;
                        }
                        [render drawMeshThreadgroupsWithIndirectBuffer:scratch indirectBufferOffset:rec + 20
                                           threadsPerObjectThreadgroup:MTLSizeMake(vertices, 1, 1)
                                             threadsPerMeshThreadgroup:MTLSizeMake(prims, 1, 1)];
                    }
                    break;
                }
                for (u64 r = 0; r < records; r++) {
                    u64 rec = off + 20 * r;
                    if (o[0] == 0 || (o[0] == 1 && rect_expanded_next))
                        [render drawPrimitives:(MTLPrimitiveType)o[8] indirectBuffer:scratch indirectBufferOffset:rec];
                    else if (o[0] == 1)
                        [render drawIndexedPrimitives:(MTLPrimitiveType)o[8] indexType:o[9] ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16
                                          indexBuffer:OBJ(o[10]) indexBufferOffset:o[11] indirectBuffer:scratch indirectBufferOffset:rec];
                    else
                        [render drawMeshThreadgroupsWithIndirectBuffer:scratch indirectBufferOffset:rec
                                           threadsPerObjectThreadgroup:MTLSizeMake(1, 1, 1)
                                             threadsPerMeshThreadgroup:MTLSizeMake(o[8], o[9], o[10])];
                }
                rect_expanded_next = 0;
                break;
            }
            case K_DISPATCH:
                if (len != 12) { ok = 0; break; }
                if (profile_cpu) atomic_fetch_add(&disp_n, 1);
                FP_COUNT(o[0]);
                want_conc = serial_compute == 1 && conc_n && conc_pipe(o[0]);
                // WINMAC_METAL_CONCURRENT_RUN=<n>: a run of n or more dispatches (with barriers between, which are kept) that
                // would start a compute encoder goes to a concurrent one; shorter runs stay serial.
                static int run_min = -1;
                if (run_min < 0) { const char *e = getenv("WINMAC_METAL_CONCURRENT_RUN"); run_min = e ? atoi(e) : 0; }
                if (run_min > 0 && serial_compute == 1 && !want_conc) {
                    if (compute) want_conc = compute_conc;
                    else {
                        int nd = 0;
                        for (u64 j = at; j < a->words && nd < run_min; ) {
                            u64 hk = w[j] & 0xffff, hl = (w[j] >> 16) & 0xffff;
                            if (!hl) break;
                            if (hk == K_DISPATCH) nd++; else if (hk != K_BARRIER) break;
                            j += hl;
                        }
                        want_conc = nd >= run_min;
                    }
                }
                // WINMAC_METAL_GPU_TIMES=2: an encoder ends where the pipeline changes, so that each timed encoder is
                // one program's (the Apple GPU has no timestamps at dispatch boundaries). More encoders, each with
                // its fence: the frame is slower with it and the sums are an upper bound, but they name the program.
                { static int gt_split = -1;
                  if (gt_split < 0) { const char *e = getenv("WINMAC_METAL_GPU_TIMES"); gt_split = e && atoi(e) >= 2; }
                  if (gt_split && compute && gt_cur && gt_cur->calls > 0 && gt_cur->last_pipe != o[0]) { END_COMPUTE } }
                COMPUTE
                want_conc = 0;
                FLUSH_COMPUTE_BARRIER();
                if (compute_dirty && serial_compute >= 2 && cur_cpipe && cur_cpipe != o[0]) {
                    [compute memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
                    if (profile_cpu) atomic_fetch_add(&bar_auto, 1);
                    compute_dirty = 0;
                }
                if (gt_cur && gt_cur->kind == 0 && compute) {
                    if (gt_cur->calls++ == 0) {
                        gt_cur->gx = (uint32_t)o[5]; gt_cur->gy = (uint32_t)o[6]; gt_cur->gz = (uint32_t)o[7]; gt_cur->pipe = o[0];
                        gt_cur->tx = (uint32_t)o[8]; gt_cur->ty = (uint32_t)o[9]; gt_cur->tz = (uint32_t)o[10];
                        gt_cur->pipes = 1; gt_cur->last_pipe = o[0];
                    } else if (gt_cur->last_pipe != o[0]) { gt_cur->pipes++; gt_cur->last_pipe = o[0]; }
                }
                if (cur_cpipe != o[0]) {
                    if (enc_notes && enc_note.length < 512) [enc_note appendFormat:@" direct=%#llx@%llu", o[0], at];
                    [compute setComputePipelineState:OBJ(o[0])];
                    cur_cpipe = o[0];
                }
                if (o[1] && cur_ch0 != o[1]) { [compute setBuffer:OBJ(o[1]) offset:0 atIndex:0]; cur_ch0 = o[1]; }
                if (o[2] && cur_ch1 != o[2]) { [compute setBuffer:OBJ(o[2]) offset:0 atIndex:1]; cur_ch1 = o[2]; }
                bind_compute_args(compute, (const void *)(uintptr_t)o[3], o[4], tlab, tlab_ptr,
                                  tlab_cap, &tlab_used, &cur_ctlab, reuse_args ? &compute_args : NULL);
                compute_dirty = 1;
                previous_indirect_buffer = 0;
                compute_wrote_since_enc = 1;
                if (o[0] && o[1] && o[8] == 8 && o[9] == 8 && o[5] == 32 && o[6] == 32) {
                    BOOL vertical = o[0] == atomic_load(&shadowHandles[1]);
                    if ((vertical || o[0] == atomic_load(&shadowHandles[0])) &&
                        shadowEligible(o, OBJ(o[1])) &&
                        shadowProbe(vertical) &&
                        shadowEncode(commands, compute, OBJ(o[0]), OBJ(o[1]), vertical)) break;
                }
                [compute dispatchThreadgroups:MTLSizeMake(o[5], o[6], o[7])
                        threadsPerThreadgroup:MTLSizeMake(o[8], o[9], o[10])];
                break;
            case K_BARRIER:
                // Inside a compute encoder or a render pass, a memory barrier;
                // skip redundant barriers with no intervening work (new encoders
                // already synchronized via `waitForFence:`).
                if (compute && compute_dirty) {
                    // A serial encoder already runs each dispatch after the one before it, memory effects included,
                    // so WINMAC_METAL_SERIAL_NO_BARRIER=1 leaves the extra memory barrier out there (a concurrent
                    // encoder, for WINMAC_METAL_CONCURRENT_PIPES, keeps it).
                    static int no_bar = -1;
                    if (no_bar < 0) { const char *e = getenv("WINMAC_METAL_SERIAL_NO_BARRIER"); no_bar = e && strcmp(e, "0") != 0; }
                    if (no_bar && serial_compute == 1 && !compute_conc) {
                        if (profile_cpu) atomic_fetch_add(&bar_skipped, 1);
                        compute_dirty = 0;
                    } else {
                        // Defer the barrier until another dispatch stays in this compute encoder;
                        // if END_COMPUTE runs next, updateFence/endEncoding supersedes it.
                        compute_need_barrier = 1;
                    }
                }
                if (compute) ind_c_saw_barrier = 1;
                if (render && render_dirty) {
                    // Defer until another draw stays in this render pass; END_RENDER supersedes it.
                    render_need_barrier = 1;
                }
                END_BLIT
                break;
            case K_SPATIAL_UPSCALE: {
                if (len != 7) { ok = 0; break; }
                id<MTLTexture> src_tex = OBJ(o[0]);
                id<MTLTexture> dst_tex = OBJ(o[1]);
                if (!src_tex || !dst_tex) { ok = 0; break; }
                int dst_rgb9e5 = (dst_tex.pixelFormat == MTLPixelFormatR32Uint);
                id<MTLTexture> src_view = (src_tex.pixelFormat == MTLPixelFormatR32Uint)
                    ? [src_tex newTextureViewWithPixelFormat:MTLPixelFormatRGB9E5Float]
                    : src_tex;
                if (!src_view) { ok = 0; break; }
                if (src_view != src_tex) {
                    if (!cb_retain) cb_retain = [NSMutableArray new];
                    [cb_retain addObject:src_view];
                }
                id<MTLComputePipelineState> pipeline = spatial_upscale_pipeline(dst_rgb9e5);
                if (!pipeline) { ok = 0; break; }
                uint32_t sizes[] = { (uint32_t)o[2], (uint32_t)o[3], (uint32_t)o[4], (uint32_t)o[5] };
                COMPUTE
                if (compute_dirty) [compute memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
                [compute setComputePipelineState:pipeline];
                RESET_COMPUTE_CACHE();
                [compute setTexture:src_view atIndex:0];
                [compute setTexture:dst_tex atIndex:1];
                [compute setBytes:sizes length:sizeof(sizes) atIndex:0];
                [compute dispatchThreadgroups:MTLSizeMake((sizes[2]+7)/8, (sizes[3]+7)/8, 1)
                        threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                [compute memoryBarrierWithScope:MTLBarrierScopeTextures];
                compute_dirty = 0;
                break;
            }
            case K_TEMPORAL_UPSCALE: {
                if (len != 16) { ok = 0; break; }
                if (fg_pass_capture_enabled()) {
                    fg_temporal_seen = 1;
                    fg_snap_from_pass = 0;
                    atomic_store_explicit(&fg_pass_ready, 0, memory_order_release);
                }
                id<MTLTexture> color_tex = o[0] ? OBJ(o[0]) : nil;
                id<MTLTexture> depth_tex = o[1] ? OBJ(o[1]) : nil;
                id<MTLTexture> motion_tex = o[2] ? OBJ(o[2]) : nil;
                id<MTLTexture> exp_tex = o[3] ? OBJ(o[3]) : nil;
                id<MTLTexture> reactive_tex = o[4] ? OBJ(o[4]) : nil;
                id<MTLTexture> dst_tex = o[5] ? OBJ(o[5]) : nil;
                if (!color_tex || !dst_tex) { ok = 0; break; }
                atomic_store(&discord_scene_ns, now_ns());
                uint32_t in_w = (uint32_t)(o[6] & 0xffffffffull);
                uint32_t in_h = (uint32_t)(o[6] >> 32);
                uint32_t out_w = (uint32_t)(o[7] & 0xffffffffull);
                uint32_t out_h = (uint32_t)(o[7] >> 32);
                float jx = as_float(o[9] & 0xffffffffull);
                float jy = as_float(o[9] >> 32);
                float mvx = as_float(o[10] & 0xffffffffull);
                float mvy = as_float(o[10] >> 32);
                float pre_exp = as_float(o[11] & 0xffffffffull);
                float sharpness = as_float(o[11] >> 32);
                u64 uflags = o[12];
                float cam_near = as_float(o[13] & 0xffffffffull);
                float cam_far = as_float(o[13] >> 32);
                float cam_fov = as_float(o[14] & 0xffffffffull);
                float cam_dt = as_float(o[14] >> 32);
                int umode = (int)((uflags >> 18) & 3ull); // 0=temporal, 1=spatial, 2=bilinear
                int reset = (uflags & (1ull << 16)) != 0;
                int enable_sharpen = (uflags & (1ull << 17)) != 0;
                static int env_init = 0;
                static float env_j_sign_x = 1.0f, env_j_sign_y = 1.0f;
                static float env_mv_sign_x = 1.0f, env_mv_sign_y = 1.0f;
                static float env_sharp = -1.0f;
                static int env_auto_exp = 0, env_preserve_motion = 0;
                if (!env_init) {
                    env_init = 1;
                    // Mode 2 repairs invalid vectors but keeps valid road and vehicle
                    // motion separate at depth edges. Camera handling stays unchanged.
                    const char *pm = getenv("WINMAC_METALFX_FG_PRESERVE");
                    env_preserve_motion = pm && strcmp(pm, "1") == 0;
                    if (env_preserve_motion)
                        fprintf(stderr, "winmac_metal: FG clean-up will preserve valid motion vectors\n");
                    const char *s = getenv("WINMAC_METALFX_SHARPNESS");
                    if (s && s[0]) env_sharp = strtof(s, NULL);
                    const char *ae = getenv("WINMAC_METALFX_AUTO_EXPOSURE");
                    if (ae && strcmp(ae, "1") == 0) env_auto_exp = 1;
                    const char *js = getenv("WINMAC_METALFX_JITTER_SIGN");
                    if (js && js[0]) {
                        if (strcmp(js, "-1") == 0 || strcmp(js, "--") == 0) { env_j_sign_x = -1.0f; env_j_sign_y = -1.0f; }
                        else if (strcmp(js, "+-") == 0) { env_j_sign_x = 1.0f; env_j_sign_y = -1.0f; }
                        else if (strcmp(js, "-+") == 0) { env_j_sign_x = -1.0f; env_j_sign_y = 1.0f; }
                    }
                    const char *ms = getenv("WINMAC_METALFX_MV_SIGN");
                    if (ms && ms[0]) {
                        if (strcmp(ms, "-1") == 0 || strcmp(ms, "--") == 0) { env_mv_sign_x = -1.0f; env_mv_sign_y = -1.0f; }
                        else if (strcmp(ms, "+-") == 0) { env_mv_sign_x = 1.0f; env_mv_sign_y = -1.0f; }
                        else if (strcmp(ms, "-+") == 0) { env_mv_sign_x = -1.0f; env_mv_sign_y = 1.0f; }
                    }
                }
                float use_sharp = (env_sharp >= 0.0f) ? env_sharp : (enable_sharpen ? sharpness : 0.0f);
                if (!isfinite(use_sharp) || use_sharp < 0.0f) use_sharp = 0.0f;
                if (use_sharp > 1.0f) use_sharp = 1.0f;
                int dst_rgb9e5 = (dst_tex.pixelFormat == MTLPixelFormatR32Uint);
                id<MTLTexture> color_view = (color_tex.pixelFormat == MTLPixelFormatR32Uint)
                    ? [color_tex newTextureViewWithPixelFormat:MTLPixelFormatRGB9E5Float]
                    : color_tex;
                if (!color_view) { ok = 0; break; }
                if (color_view != color_tex) {
                    if (!cb_retain) cb_retain = [NSMutableArray new];
                    [cb_retain addObject:color_view];
                }
                int did_mfx = 0;
                // Prefer MetalFX Temporal when depth & motion vectors are supplied.
                if (umode == 0 && depth_tex && motion_tex && [MTLFXTemporalScalerDescriptor supportsDevice:device]
                    && mfx_temporal_allowed()) {
                    // Use explicit title exposure when supplied without AUTO_EXPOSURE;
                    // otherwise default to a 1x1 unit R16Float exposure (autoExposureEnabled=NO)
                    // because MetalFX auto-exposure blacks out frames containing any +Inf texel.
                    int title_wants_auto = ((uflags & 0x20ull) != 0) || !exp_tex;
                    id<MTLTexture> unit_exp = (!env_auto_exp && title_wants_auto) ? ensure_mfx_unit_exp() : nil;
                    int auto_exp = title_wants_auto && (env_auto_exp || !unit_exp);
                    int disp_mv = (uflags & 0x2ull) != 0;
                    int jit_mv = (uflags & 0x4ull) != 0;
                    int dyn_res = ((uflags & 0x40ull) != 0) || in_w != color_view.width || in_h != color_view.height;
                    int use_reactive = reactive_tex != nil && reactive_tex.width >= in_w && reactive_tex.height >= in_h;
                    struct mfx_temporal_key want;
                    memset(&want, 0, sizeof(want));
                    want.color_fmt = color_view.pixelFormat;
                    want.depth_fmt = depth_tex.pixelFormat;
                    want.motion_fmt = motion_tex.pixelFormat;
                    want.reactive_fmt = use_reactive ? reactive_tex.pixelFormat : MTLPixelFormatInvalid;
                    want.in_w = color_view.width;
                    want.in_h = color_view.height;
                    want.out_w = out_w;
                    want.out_h = out_h;
                    want.cfg_flags = (uint64_t)((auto_exp ? 1u : 0u) | (disp_mv ? 2u : 0u) | (jit_mv ? 4u : 0u) | (dyn_res ? 8u : 0u) | (use_reactive ? 16u : 0u));
                    int just_created = 0;
                    if (!mfx_temporal || memcmp(&mfx_temporal_k, &want, sizeof(want)) != 0) {
                        if (mfx_temporal) {
                            if (!cb_retain) cb_retain = [NSMutableArray new];
                            [cb_retain addObject:mfx_temporal];
                            mfx_temporal = nil;
                        }
                        MTLFXTemporalScalerDescriptor *md = mfx_descriptor(want);
                        mfx_temporal = mfx_take_prewarmed(want) ?: [md newTemporalScalerWithDevice:device];
                        if (mfx_temporal) {
                            mfx_temporal_k = want;
                            just_created = 1;
                            mfx_next_size(want);
                            fprintf(stderr, "winmac_metal: MetalFX temporal scaler created %lux%lu -> %lux%lu (cfmt=%lu dfmt=%lu mfmt=%lu rfmt=%lu auto_exp=%d dyn=%d)\n",
                                    (unsigned long)want.in_w, (unsigned long)want.in_h, (unsigned long)want.out_w, (unsigned long)want.out_h,
                                    (unsigned long)want.color_fmt, (unsigned long)want.depth_fmt, (unsigned long)want.motion_fmt,
                                    (unsigned long)want.reactive_fmt, auto_exp, dyn_res);
                        } else {
                            fprintf(stderr, "winmac_metal: MetalFX temporal scaler unsupported for cfmt=%lu dfmt=%lu mfmt=%lu %lux%lu->%lux%lu; falling back\n",
                                    (unsigned long)want.color_fmt, (unsigned long)want.depth_fmt, (unsigned long)want.motion_fmt,
                                    (unsigned long)want.in_w, (unsigned long)want.in_h, (unsigned long)want.out_w, (unsigned long)want.out_h);
                        }
                    }
                    if (mfx_temporal) {
                        MTLTextureUsage req_reactive = 0;
                        if (use_reactive) {
                            if ([mfx_temporal respondsToSelector:@selector(reactiveMaskTextureUsage)]) {
                                req_reactive = ((MTLTextureUsage (*)(id, SEL))objc_msgSend)(mfx_temporal, @selector(reactiveMaskTextureUsage));
                            } else if ([mfx_temporal respondsToSelector:@selector(reactiveTextureUsage)]) {
                                req_reactive = ((MTLTextureUsage (*)(id, SEL))objc_msgSend)(mfx_temporal, @selector(reactiveTextureUsage));
                            }
                        }
                        int usage_ok = ((color_view.usage & mfx_temporal.colorTextureUsage) == mfx_temporal.colorTextureUsage)
                            && ((depth_tex.usage & mfx_temporal.depthTextureUsage) == mfx_temporal.depthTextureUsage)
                            && ((motion_tex.usage & mfx_temporal.motionTextureUsage) == mfx_temporal.motionTextureUsage)
                            && (!use_reactive || (reactive_tex.usage & req_reactive) == req_reactive);
                        if (!cb_retain) cb_retain = [NSMutableArray new];
                        MTLTextureUsage out_usage = mfx_temporal.outputTextureUsage;
#ifdef WINMAC_HAVE_FSR4
                        int try_fsr4 = fsr4_requested() && !atomic_load(&fsr4_failed);
                        if (try_fsr4) out_usage |= MTLTextureUsageShaderWrite;
#endif
                        id<MTLTexture> out_tex = usage_ok ? ensure_mfx_out(out_w, out_h, out_usage, cb_retain) : nil;
                        if (out_tex) {
                            id<MTLTexture> exp_r16 = nil;
                            if (!auto_exp) {
                                if (!title_wants_auto && exp_tex) {
                                    if (exp_tex.pixelFormat == MTLPixelFormatR16Float) {
                                        exp_r16 = exp_tex;
                                    } else {
                                        exp_r16 = ensure_mfx_exp();
                                        id<MTLComputePipelineState> ep = mfx_finish_pipeline(2);
                                        if (exp_r16 && ep) {
                                            COMPUTE
                                            if (compute_dirty) [compute memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
                                            [compute setComputePipelineState:ep];
                                            RESET_COMPUTE_CACHE();
                                            [compute setTexture:exp_tex atIndex:0];
                                            [compute setTexture:exp_r16 atIndex:1];
                                            [compute dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                                            compute_dirty = 1;
                                        }
                                    }
                                } else {
                                    exp_r16 = unit_exp;
                                }
                            }
                            FLUSH_PRE_MFX();
                            mfx_temporal.colorTexture = color_view;
                            mfx_temporal.depthTexture = depth_tex;
                            mfx_temporal.motionTexture = motion_tex;
                            mfx_temporal.outputTexture = out_tex;
                            mfx_temporal.exposureTexture = auto_exp ? nil : exp_r16;
                            mfx_temporal.reactiveMaskTexture = use_reactive ? reactive_tex : nil;
                            mfx_temporal.inputContentWidth = in_w;
                            mfx_temporal.inputContentHeight = in_h;
                            mfx_temporal.jitterOffsetX = (isfinite(jx) ? jx : 0.0f) * env_j_sign_x;
                            mfx_temporal.jitterOffsetY = (isfinite(jy) ? jy : 0.0f) * env_j_sign_y;
                            mfx_temporal.motionVectorScaleX = (isfinite(mvx) ? mvx : 1.0f) * env_mv_sign_x;
                            mfx_temporal.motionVectorScaleY = (isfinite(mvy) ? mvy : 1.0f) * env_mv_sign_y;
                            mfx_temporal.depthReversed = (uflags & 0x8ull) != 0 ? YES : NO;
                            mfx_temporal.preExposure = (isfinite(pre_exp) && pre_exp > 0.0f) ? pre_exp : 1.0f;
                            mfx_temporal.reset = (reset || just_created) ? YES : NO;
                            mfx_temporal.fence = fence;
                            // Encode MetalFX into its own retained command buffer so MetalFX's
                            // internal resources, ANE handoff, and completion handler are isolated
                            // from the title's unretained multi-pass command buffers.
                            id<MTLCommandBuffer> mfx_cb = [queue commandBuffer];
                            int encoded_fsr4 = 0;
#ifdef WINMAC_HAVE_FSR4
                            static u64 previous;
                            static int previous_fsr4;
                            u64 current = atomic_load(&fsr4_presents);
                            if (try_fsr4) {
                                if (!previous_fsr4 || current != previous + 1) winmac_fsr4_invalidate();
                                encoded_fsr4 = winmac_fsr4_encode(mfx_cb, mfx_temporal, uflags);
                                if (encoded_fsr4 && atomic_fetch_add(&fsr4_encoded, 1) == 0)
                                    fprintf(stderr, "winmac_metal: first FSR 4 frame encoded %ux%u -> %ux%u\n", in_w, in_h, out_w, out_h);
                            }
                            // Back on MetalFX after FSR 4 frames: its history is from before them.
                            if (!encoded_fsr4 && previous_fsr4) mfx_temporal.reset = YES;
                            previous_fsr4 = encoded_fsr4;
                            previous = current;
#endif
                            if (!encoded_fsr4) [mfx_temporal encodeToCommandBuffer:mfx_cb];
                            [mfx_cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
                                atomic_fetch_sub(&cb_inflight, 1);
                                if (done.status == MTLCommandBufferStatusError) {
#ifdef WINMAC_HAVE_FSR4
                                    if (encoded_fsr4) atomic_store(&fsr4_failed, 1);
#endif
                                    if (error_word) atomic_fetch_add(error_word, 1);
                                    static _Atomic u64 mfx_err_said;
                                    if (atomic_fetch_add(&mfx_err_said, 1) < 8) {
                                        say_memory(encoded_fsr4 ? "an FSR 4 GPU error" : "a MetalFX temporal GPU error");
                                        fprintf(stderr, "winmac_metal: %s command buffer failed: code %ld, %s\n", encoded_fsr4 ? "FSR 4" : "MetalFX temporal",
                                                (long)done.error.code, done.error.localizedDescription.UTF8String ?: "?");
                                    }
                                } else if (gpu_word && done.status == MTLCommandBufferStatusCompleted
                                           && done.GPUEndTime > done.GPUStartTime && (done.GPUEndTime - done.GPUStartTime) < 60.0) {
                                    u64 cb_ns = (u64)((done.GPUEndTime - done.GPUStartTime) * 1e9);
                                    atomic_fetch_add(gpu_word, cb_ns);
                                }
                            }];
                            atomic_fetch_add(&cb_inflight, 1);
                            commit_timed(mfx_cb);
                            // Copy / sharpen / RGB9E5-pack MetalFX output into the title's destination texture.
                            id<MTLComputePipelineState> fp = mfx_finish_pipeline(dst_rgb9e5 ? 1 : 0);
                            if (fp) {
                                struct mfx_finish_args fa = { out_w, out_h, use_sharp, 0.0f };
                                COMPUTE
                                [compute setComputePipelineState:fp];
                                RESET_COMPUTE_CACHE();
                                [compute setTexture:out_tex atIndex:0];
                                [compute setTexture:dst_tex atIndex:1];
                                [compute setBytes:&fa length:sizeof(fa) atIndex:0];
                                [compute dispatchThreadgroups:MTLSizeMake((out_w + 7) / 8, (out_h + 7) / 8, 1)
                                        threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                                [compute memoryBarrierWithScope:MTLBarrierScopeTextures];
                                compute_dirty = 0;
                                did_mfx = 1;
                            }
                        }
                    }
                }
                mfx_fg_init();
                // Snapshot active-rect depth (as R32Float) and sanitized motion vectors
                // in a single compute pass for live MetalFX Frame Interpolation
                // (`WINMAC_METALFX_FG=1`) before later passes can reuse or clear those
                // transient textures. Crop to active `in_w x in_h` so dynamic resolution
                // stays aligned with `colorTexture`, zeroing non-finite / out-of-bounds
                // sentinel MVs (e.g. -10000.0). Keep the largest viewport snapshot per frame.
                if (mfx_fg_enabled && mfx_fg_ok && depth_tex && motion_tex
                    && depth_tex.width == motion_tex.width && depth_tex.height == motion_tex.height
                    && (depth_tex.usage & MTLTextureUsageShaderRead) != 0
                    && (motion_tex.usage & MTLTextureUsageShaderRead) != 0) {
                    NSUInteger sw = (in_w > 0 && (NSUInteger)in_w <= depth_tex.width) ? (NSUInteger)in_w : depth_tex.width;
                    NSUInteger sh = (in_h > 0 && (NSUInteger)in_h <= depth_tex.height) ? (NSUInteger)in_h : depth_tex.height;
                    int depth_is_r32f = (depth_tex.pixelFormat == MTLPixelFormatR32Float);
                    int depth_ok = depth_is_r32f || mfx_is_depth_format(depth_tex.pixelFormat);
                    int snap_active = atomic_load_explicit(&fg_snap_valid, memory_order_acquire);
                    if (!depth_ok) fg_idle(1, "the upscale's depth texture has a format the snapshot cannot read");
                    else if (sw < 64 || sh < 64) fg_idle(2, "the render size is under 64 pixels on a side");
                    if (depth_ok && sw >= 64 && sh >= 64
                        && (!snap_active || (u64)sw * (u64)sh >= (u64)fg_snap_w * (u64)fg_snap_h)) {
                        id<MTLComputePipelineState> spso = mfx_fg_snap_pipeline(depth_is_r32f);
                        if (spso) {
                            if (!cb_retain) cb_retain = [NSMutableArray new];
                            id<MTLTexture> snap_d = mfx_ensure_private_tex(
                                &fg_depth_r32f, &fg_depth_w, &fg_depth_h, &fg_depth_fmt, &fg_depth_usage,
                                sw, sh, MTLPixelFormatR32Float,
                                MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, cb_retain);
                            id<MTLTexture> snap_m = mfx_ensure_private_tex(
                                &fg_motion_snap, &fg_mv_w, &fg_mv_h, &fg_mv_fmt, &fg_mv_usage,
                                sw, sh, motion_tex.pixelFormat,
                                MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, cb_retain);
                            if (snap_d && snap_m) {
                                float smv_sx = (isfinite(mvx) ? mvx : 1.0f) * env_mv_sign_x;
                                float smv_sy = (isfinite(mvy) ? mvy : 1.0f) * env_mv_sign_y;
                                struct fg_snap_args sa = {
                                    (uint32_t)sw,
                                    (uint32_t)sh,
                                    fg_mv_scale_custom ? fg_mv_sx : smv_sx,
                                    fg_mv_scale_custom ? fg_mv_sy : smv_sy,
                                    (uflags & 0x8ull) != 0 ? 1u : 0u,
                                    fg_clean() ? (env_preserve_motion ? 2u : 1u) : 0u,
                                };
                                NSDictionary *motionCapture = nil;
                                u64 frame = motion_request(depth_tex, motion_tex);
                                if (frame) {
                                    const char *folder = getenv("WINMAC_FRAME_DIR");
                                    NSString *path = folder && *folder ? [NSString stringWithFormat:@"%s/frame-%llu-motion.wmf2", folder, frame] : nil;
                                    END_COMPUTE END_BLIT END_RENDER
                                    motionCapture = v2Begin(path, frame, depth_is_r32f ? v2Motion : v2MotionDepth,
                                        [NSData dataWithBytes:&sa length:sizeof(sa)],
                                        @{@"depth":depth_tex, @"motion":motion_tex}, commands, fence, NO);
                                    if (!motionCapture) fprintf(stderr, "V2 motion capture unavailable: check destination and input textures\n");
                                }
                                COMPUTE
                                if (compute_dirty) [compute memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
                                [compute setComputePipelineState:spso];
                                RESET_COMPUTE_CACHE();
                                [compute setTexture:depth_tex atIndex:0];
                                [compute setTexture:motion_tex atIndex:1];
                                [compute setTexture:snap_d atIndex:2];
                                [compute setTexture:snap_m atIndex:3];
                                [compute setBytes:&sa length:sizeof(sa) atIndex:0];
                                [compute dispatchThreadgroups:MTLSizeMake((sw + 15) / 16, (sh + 15) / 16, 1)
                                        threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                                compute_dirty = 1;
                                if (fg_project_enabled && !fg_project_failed && fg_risk_pso) {
                                    [compute memoryBarrierWithScope:MTLBarrierScopeTextures];
                                    id<MTLBuffer> result = fg_motion_risk(compute, snap_m, sa.mv_sx, sa.mv_sy);
                                    RESET_COMPUTE_CACHE();
                                    if (result) {
                                        [commands addCompletedHandler:^(id<MTLCommandBuffer> done) {
                                            fg_motion_result(done.status != MTLCommandBufferStatusCompleted ||
                                                             *(const uint32_t *)result.contents != 0);
                                        }];
                                    } else fg_motion_result(YES);
                                }
                                if (motionCapture) {
                                    END_COMPUTE
                                    if (!v2End(motionCapture, @{@"outDepth":snap_d, @"outMotion":snap_m}, commands, fence, NO)) {
                                        [cb_retain addObject:motionCapture];
                                        fprintf(stderr, "V2 motion output readback unavailable\n");
                                    }
                                }
                                fg_snap_w = sw;
                                fg_snap_h = sh;
                                fg_snap_mv_sx = smv_sx;
                                fg_snap_mv_sy = smv_sy;
                                fg_snap_near = cam_near;
                                fg_snap_far = cam_far;
                                fg_snap_fov = cam_fov;
                                fg_snap_dt = cam_dt;
                                fg_snap_depth_rev = (uflags & 0x8ull) != 0 ? 1 : 0;
                                fg_snap_reset = reset ? 1 : 0;
                                atomic_store_explicit(&fg_snap_valid, 1, memory_order_release);
                            } else fg_idle(3, "no texture for the depth and motion snapshot");
                        } else fg_idle(4, "the snapshot pipeline was not made");
                    }
                } else if (mfx_fg_enabled && mfx_fg_ok) {
                    fg_idle(5, !depth_tex || !motion_tex ? "the upscale came without a depth or a motion texture"
                        : depth_tex.width != motion_tex.width || depth_tex.height != motion_tex.height
                            ? "the upscale's depth and motion textures differ in size"
                            : "the upscale's depth or motion texture cannot be read by a shader");
                }
                // MetalFX Spatial fallback (when mode == 1 or temporal unavailable/unsupported).
                if (!did_mfx && umode != 2 && [MTLFXSpatialScalerDescriptor supportsDevice:device]) {
                    MTLFXSpatialScalerColorProcessingMode cm = (uflags & 1ull)
                        ? MTLFXSpatialScalerColorProcessingModeHDR
                        : MTLFXSpatialScalerColorProcessingModePerceptual;
                    struct mfx_spatial_key want;
                    memset(&want, 0, sizeof(want));
                    want.color_fmt = color_view.pixelFormat;
                    want.in_w = color_view.width;
                    want.in_h = color_view.height;
                    want.out_w = out_w;
                    want.out_h = out_h;
                    want.mode = cm;
                    if (!mfx_spatial || memcmp(&mfx_spatial_k, &want, sizeof(want)) != 0) {
                        if (mfx_spatial) {
                            if (!cb_retain) cb_retain = [NSMutableArray new];
                            [cb_retain addObject:mfx_spatial];
                            mfx_spatial = nil;
                        }
                        MTLFXSpatialScalerDescriptor *sd = [MTLFXSpatialScalerDescriptor new];
                        sd.colorTextureFormat = want.color_fmt;
                        sd.outputTextureFormat = MTLPixelFormatRGBA16Float;
                        sd.inputWidth = want.in_w;
                        sd.inputHeight = want.in_h;
                        sd.outputWidth = want.out_w;
                        sd.outputHeight = want.out_h;
                        sd.colorProcessingMode = want.mode;
                        mfx_spatial = [sd newSpatialScalerWithDevice:device];
                        if (mfx_spatial) mfx_spatial_k = want;
                    }
                    if (mfx_spatial && (color_view.usage & mfx_spatial.colorTextureUsage) == mfx_spatial.colorTextureUsage) {
                        if (!cb_retain) cb_retain = [NSMutableArray new];
                        id<MTLTexture> out_tex = ensure_mfx_out(out_w, out_h, mfx_spatial.outputTextureUsage, cb_retain);
                        if (out_tex) {
                            FLUSH_PRE_MFX();
                            mfx_spatial.colorTexture = color_view;
                            mfx_spatial.outputTexture = out_tex;
                            mfx_spatial.inputContentWidth = in_w;
                            mfx_spatial.inputContentHeight = in_h;
                            mfx_spatial.fence = fence;
                            id<MTLCommandBuffer> mfx_cb = [queue commandBuffer];
                            [mfx_spatial encodeToCommandBuffer:mfx_cb];
                            [mfx_cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
                                atomic_fetch_sub(&cb_inflight, 1);
                                if (done.status == MTLCommandBufferStatusError) {
                                    if (error_word) atomic_fetch_add(error_word, 1);
                                    static _Atomic u64 mfx_sp_err_said;
                                    if (atomic_fetch_add(&mfx_sp_err_said, 1) < 8) {
                                        say_memory("a MetalFX spatial GPU error");
                                        fprintf(stderr, "winmac_metal: MetalFX spatial command buffer failed: code %ld, %s\n",
                                                (long)done.error.code, done.error.localizedDescription.UTF8String ?: "?");
                                    }
                                } else if (gpu_word && done.status == MTLCommandBufferStatusCompleted
                                           && done.GPUEndTime > done.GPUStartTime && (done.GPUEndTime - done.GPUStartTime) < 60.0) {
                                    u64 cb_ns = (u64)((done.GPUEndTime - done.GPUStartTime) * 1e9);
                                    atomic_fetch_add(gpu_word, cb_ns);
                                }
                            }];
                            atomic_fetch_add(&cb_inflight, 1);
                            commit_timed(mfx_cb);
                            id<MTLComputePipelineState> fp = mfx_finish_pipeline(dst_rgb9e5 ? 1 : 0);
                            if (fp) {
                                struct mfx_finish_args fa = { out_w, out_h, use_sharp, 0.0f };
                                COMPUTE
                                [compute setComputePipelineState:fp];
                                RESET_COMPUTE_CACHE();
                                [compute setTexture:out_tex atIndex:0];
                                [compute setTexture:dst_tex atIndex:1];
                                [compute setBytes:&fa length:sizeof(fa) atIndex:0];
                                [compute dispatchThreadgroups:MTLSizeMake((out_w + 7) / 8, (out_h + 7) / 8, 1)
                                        threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                                [compute memoryBarrierWithScope:MTLBarrierScopeTextures];
                                compute_dirty = 0;
                                did_mfx = 1;
                            }
                        }
                    }
                }
                // Bilinear fallback if MetalFX could not run.
                if (!did_mfx) {
                    id<MTLComputePipelineState> pipeline = spatial_upscale_pipeline(dst_rgb9e5);
                    if (!pipeline) { ok = 0; break; }
                    uint32_t sizes[] = { in_w, in_h, out_w, out_h };
                    COMPUTE
                    if (compute_dirty) [compute memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
                    [compute setComputePipelineState:pipeline];
                    RESET_COMPUTE_CACHE();
                    [compute setTexture:color_view atIndex:0];
                    [compute setTexture:dst_tex atIndex:1];
                    [compute setBytes:sizes length:sizeof(sizes) atIndex:0];
                    [compute dispatchThreadgroups:MTLSizeMake((out_w + 7) / 8, (out_h + 7) / 8, 1)
                            threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                    [compute memoryBarrierWithScope:MTLBarrierScopeTextures];
                    compute_dirty = 0;
                }
                break;
            }
            case K_COPY:
                if (profile_cpu) atomic_fetch_add(&cmd_copy, 1);
                if (len != 6) { ok = 0; break; }
                FP_COUNT(o[2] | 1);
                BLIT
                gt_pre[0]++; gt_pre_bytes += o[4];
                [blit copyFromBuffer:OBJ(o[0]) sourceOffset:o[1] toBuffer:OBJ(o[2]) destinationOffset:o[3] size:o[4]];
                break;
            case K_FILL:
                if (profile_cpu) atomic_fetch_add(&cmd_fill, 1);
                if (len != 5) { ok = 0; break; }
                FP_COUNT(o[0] | 2);
                BLIT
                gt_pre[1]++; gt_pre_bytes += o[2];
                [blit fillBuffer:OBJ(o[0]) range:NSMakeRange(o[1], o[2]) value:(uint8_t)o[3]];
                break;
            case K_PASS: {
                if (profile_cpu && len >= 53) {
                    atomic_fetch_add(&bp_passes, 1);
                    if (adj) {
                        if (!adj_bar) atomic_fetch_add(&bp_pairs, 1);
                        int same = 1, clear = 0;
                        for (int q = 0; q < 8; q++) {
                            if (o[5 * q] != prev_begin[5 * q] || o[5 * q + 1] != prev_begin[5 * q + 1]) same = 0;
                            if (o[5 * q] && (o[5 * q + 2] & 0xff) % 3 == 1) clear = 1;
                        }
                        if (o[40] != prev_begin[40] || o[41] != prev_begin[41] || o[44] != prev_begin[44] || o[45] != prev_begin[45]) same = 0;
                        if (o[48] != prev_begin[48] || o[49] != prev_begin[49] || o[50] != prev_begin[50] || o[51] != prev_begin[51]) same = 0;
                        if (o[40] && (o[42] & 0xff) % 3 == 1) clear = 1;
                        if (o[44] && (o[46] & 0xff) % 3 == 1) clear = 1;
                        if (same && !adj_bar) { atomic_fetch_add(&bp_same, 1); if (!clear) atomic_fetch_add(&bp_merge, 1); }
                        if (same && adj_bar) { atomic_fetch_add(&bp_bar_same, 1); if (!clear) atomic_fetch_add(&bp_bar_merge, 1); }
                    }
                    cur_begin = o; adj = 0; adj_bar = 0;
                }
                if (len != 53) { ok = 0; break; }
                if (fg_ui_split_enabled && mfx_fg_enabled
                    && (atomic_load_explicit(&fg_snap_valid, memory_order_acquire)
                        || atomic_load_explicit(&fg_pass_ready, memory_order_acquire))) {
                    u64 pipe = fg_composite_pipeline(o, w, at + len, a->words);
                    if (pipe && objc_getAssociatedObject(OBJ(pipe), &fg_composite_tag)) {
                        id<MTLTexture> t = OBJ(o[0]);
                        if (t && t.width && t.height) {
                            if (!cb_retain) cb_retain = [NSMutableArray new];
                            id<MTLTexture> scene = mfx_ensure_private_tex(
                                &fg_curr_color, &fg_curr_w, &fg_curr_h, &fg_curr_fmt, &fg_curr_usage,
                                t.width, t.height, t.pixelFormat,
                                MTLTextureUsageShaderRead | fg_ui_color_extra_usage, cb_retain);
                            if (scene) {
                                END_ACCEL
                                BLIT
                                if (blit) {
                                    [blit copyFromTexture:t toTexture:scene];
                                    [cb_retain addObject:scene];
                                    fg_composite_target = t;
                                }
                            }
                        }
                    }
                }
                // WINMAC_METAL_GPU_TIMES=3: what the first passes on targets 3000 texels wide or more are made of.
                { static int big = -1; static _Atomic int said;
                  if (big < 0) { const char *e = getenv("WINMAC_METAL_GPU_TIMES"); big = e && atoi(e) >= 3; }
                  if (big) {
                      __unsafe_unretained id<MTLTexture> t0 = o[0] ? OBJ(o[0]) : (o[40] ? OBJ(o[40]) : nil);
                      if (t0 && t0.width >= 3000 && atomic_fetch_add(&said, 1) < 24) {
                          char line[600]; int n = snprintf(line, sizeof line, "winmac_metal: big pass %lux%lu:", (unsigned long)t0.width, (unsigned long)t0.height);
                          for (int q = 0; q < 8; q++) if (o[5 * q]) { __unsafe_unretained id<MTLTexture> t = OBJ(o[5 * q]);
                              n += snprintf(line + n, sizeof line - n, " c%d fmt %lu %lux%lu mips %lu samples %lu act %llx;", q, (unsigned long)t.pixelFormat, (unsigned long)t.width, (unsigned long)t.height, (unsigned long)t.mipmapLevelCount, (unsigned long)t.sampleCount, o[5 * q + 2]); }
                          if (o[40]) { __unsafe_unretained id<MTLTexture> t = OBJ(o[40]); n += snprintf(line + n, sizeof line - n, " depth fmt %lu %lux%lu act %llx;", (unsigned long)t.pixelFormat, (unsigned long)t.width, (unsigned long)t.height, o[42]); }
                          n += snprintf(line + n, sizeof line - n, " words 48..52: %llu %llu %llu %llu %llu; draws after:", o[48], o[49], o[50], o[51], o[52]);
                          unsigned draws = 0, kinds = 0;
                          for (u64 i = at + len; i < a->words;) { u64 h = w[i], l = (h >> 16) & 0xffff, k = h & 0xffff;
                              if (l == 0 || k == K_END_PASS || k == K_PASS) break;
                              if (k == K_DRAW || k == K_DRAW_INDEXED || k == K_DRAW_MESH || k == K_DRAW_GEOMETRY) { draws++; if (draws <= 4) n += snprintf(line + n, sizeof line - n, " [kind %llu: %llu %llu %llu %llu]", k, w[i + 1], w[i + 2], w[i + 3], w[i + 4]); }
                              kinds++; i += l; }
                          fprintf(stderr, "%s; %u draws, %u commands\n", line, draws, kinds);
                      }
                  } }
                END_BLIT
                END_RENDER
                {
                    struct fg_pass_targets *ow_slot = NULL;
                    if (fg_pass_will_overwrite(o, &ow_slot) && ow_slot) {
                        id<MTLComputePipelineState> spso = mfx_fg_snap_pipeline(0);
                        NSUInteger sw = ow_slot->width, sh = ow_slot->height;
                        if (spso && sw >= 64 && sh >= 64) {
                            if (!cb_retain) cb_retain = [NSMutableArray new];
                            id<MTLTexture> snap_d = mfx_ensure_private_tex(
                                &fg_depth_r32f, &fg_depth_w, &fg_depth_h, &fg_depth_fmt, &fg_depth_usage,
                                sw, sh, MTLPixelFormatR32Float,
                                MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, cb_retain);
                            id<MTLTexture> snap_m = mfx_ensure_private_tex(
                                &fg_motion_snap, &fg_mv_w, &fg_mv_h, &fg_mv_fmt, &fg_mv_usage,
                                sw, sh, ow_slot->motion.pixelFormat,
                                MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, cb_retain);
                            if (snap_d && snap_m) {
                                int ov = fg_pass_reverse_z_override();
                                int rev = (ov >= 0) ? ov : (ow_slot->depth_reversed == 1 ? 1 : 0);
                                float smv_sx = fg_mv_scale_custom ? fg_mv_sx : 1.0f;
                                float smv_sy = fg_mv_scale_custom ? fg_mv_sy : 1.0f;
                                struct fg_snap_args sa = {
                                    (uint32_t)sw, (uint32_t)sh, smv_sx, smv_sy,
                                    (uint32_t)(rev ? 1u : 0u), fg_clean() ? 1u : 0u,
                                };
                                COMPUTE
                                if (compute_dirty) [compute memoryBarrierWithScope:MTLBarrierScopeTextures];
                                [compute setComputePipelineState:spso];
                                [compute setTexture:ow_slot->depth atIndex:0];
                                [compute setTexture:ow_slot->motion atIndex:1];
                                [compute setTexture:snap_d atIndex:2];
                                [compute setTexture:snap_m atIndex:3];
                                [compute setBytes:&sa length:sizeof(sa) atIndex:0];
                                [compute dispatchThreadgroups:MTLSizeMake((sw + 15) / 16, (sh + 15) / 16, 1)
                                        threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                                compute_dirty = 1;
                                if (fg_project_enabled && !fg_project_failed && fg_risk_pso) {
                                    [compute memoryBarrierWithScope:MTLBarrierScopeTextures];
                                    id<MTLBuffer> result = fg_motion_risk(compute, snap_m, sa.mv_sx, sa.mv_sy);
                                    if (result) {
                                        [commands addCompletedHandler:^(id<MTLCommandBuffer> done) {
                                            fg_motion_result(done.status != MTLCommandBufferStatusCompleted ||
                                                             *(const uint32_t *)result.contents != 0);
                                        }];
                                    } else {
                                        fg_motion_result(YES);
                                    }
                                }
                                RESET_COMPUTE_CACHE();
                                [cb_retain addObject:ow_slot->depth];
                                [cb_retain addObject:ow_slot->motion];
                                fg_pass_populate_snap_meta(ow_slot, rev);
                                atomic_store_explicit(&fg_snap_valid, 1, memory_order_release);
                                fg_pass_log_once("m3-pre-overwrite", ow_slot->depth, ow_slot->motion, rev, smv_sx, smv_sy);
                            }
                        }
                    }
                }
                // The pass's indirect draws, clamped in one batched compute dispatch before it starts.
                if (has_indirect_draws && clamped_at && scratch) {
                    u64 n_jobs = 0;
                    for (u64 i = at + len; i < a->words;) {
                        u64 h = w[i], l = (h >> 16) & 0xffff;
                        if (l == 0 || (h & 0xffff) == K_END_PASS || (h & 0xffff) == K_PASS) break;
                        if ((h & 0xffff) == K_INDIRECT && l == 17 && w[i + 1] != 2 && w[i + 5] && w[i + 2]) n_jobs++;
                        i += l;
                    }
                    if (n_jobs > 0) {
                        u64 jobs_off = scratch_used;
                        scratch_used += n_jobs * sizeof(struct clamp_job);
                        struct clamp_job *jobs = (struct clamp_job *)((uint8_t *)scratch.contents + jobs_off);
                        u64 ji = 0;
                        for (u64 i = at + len, k = indirect_seen; i < a->words && ji < n_jobs;) {
                            u64 h = w[i], l = (h >> 16) & 0xffff;
                            if (l == 0 || (h & 0xffff) == K_END_PASS || (h & 0xffff) == K_PASS) break;
                            if ((h & 0xffff) == K_INDIRECT && l == 17) {
                                const u64 *c = w + i + 1;
                                if (c[0] != 2 && c[4] && c[1]) {
                                    u64 rec_bytes = c[0] >= 4 ? 32 : 20;
                                    u64 out_off = scratch_used;
                                    scratch_used += (c[4] * rec_bytes + 15) & ~15ull;
                                    __unsafe_unretained id<MTLBuffer> inb = OBJ(c[1]);
                                    __unsafe_unretained id<MTLBuffer> cntb = c[5] ? OBJ(c[5]) : nil;
                                    jobs[ji++] = (struct clamp_job){
                                        .in_gpu = inb.gpuAddress + c[2],
                                        .count_gpu = cntb ? (cntb.gpuAddress + c[6]) : 0,
                                        .out_off = (uint32_t)out_off,
                                        .kind = (uint32_t)c[0],
                                        .stride = (uint32_t)c[3],
                                        .records = (uint32_t)c[4],
                                        .counted = c[5] != 0,
                                        .widest = (uint32_t)c[7],
                                        .vertices = (uint32_t)(c[0] >= 4 ? c[8] : 0),
                                        ._pad = 0,
                                    };
                                    clamped_at[k] = out_off;
                                }
                                k++;
                            }
                            i += l;
                        }
                        COMPUTE
                        if (compute_dirty) {
                            [compute memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
                            compute_dirty = 0;
                        }
                        dispatch_clamp_batch(compute, scratch, jobs_off, ji);
                        RESET_COMPUTE_CACHE();
                    }
                    // GPU-side indirect RECTANGLE_LIST vertex expansion right after clamping.
                    if (rect_scratch && rect_offs) {
                        u64 n_rects_pass = 0;
                        for (u64 i = at + len; i < a->words;) {
                            u64 h = w[i], l = (h >> 16) & 0xffff;
                            if (l == 0 || (h & 0xffff) == K_END_PASS || (h & 0xffff) == K_PASS) break;
                            if ((h & 0xffff) == K_EXPAND_RECTS_INDIRECT && l >= 9) n_rects_pass++;
                            i += l;
                        }
                        if (n_rects_pass > 0) {
                            id<MTLComputePipelineState> ep = expand_rects_pipeline(0);
                            id<MTLComputePipelineState> rp = expand_rects_pipeline(1);
                            COMPUTE
                            [compute memoryBarrierWithScope:MTLBarrierScopeBuffers];
                            for (u64 i = at + len, k = indirect_seen; i < a->words;) {
                                u64 h = w[i], l = (h >> 16) & 0xffff;
                                if (l == 0 || (h & 0xffff) == K_END_PASS || (h & 0xffff) == K_PASS) break;
                                if ((h & 0xffff) == K_EXPAND_RECTS_INDIRECT && l >= 9) {
                                    // Find the immediately following K_INDIRECT's clamped slot `k` and rewrite once.
                                    u64 group_start = i, group_end = i;
                                    u64 min_max_rects = ~0ull;
                                    uint32_t group_indexed = 0;
                                    while (group_end < a->words) {
                                        u64 gh = w[group_end], gl = (gh >> 16) & 0xffff;
                                        if (gl == 0 || (gh & 0xffff) != K_EXPAND_RECTS_INDIRECT || gl < 9) break;
                                        if (w[group_end + 5] < min_max_rects) min_max_rects = w[group_end + 5];
                                        if ((w[group_end + 1] >> 33) & 1u) group_indexed = 1;
                                        group_end += gl;
                                    }
                                    u64 args_off = (k < indirect) ? clamped_at[k] : 0;
                                    for (u64 gi = group_start; gi < group_end;) {
                                        u64 gl = (w[gi] >> 16) & 0xffff;
                                        const u64 *ro = w + gi + 1;
                                        u64 stride = ro[3] & 0xffffffffu, src_verts = ro[3] >> 32;
                                        u64 max_rects = ro[4], elen = ro[5];
                                        uint32_t is_idx = (uint32_t)((ro[0] >> 33) & 1u);
                                        uint32_t wide_idx = (uint32_t)((ro[0] >> 32) & 1u);
                                        if (elen > 16) elen = 16;
                                        u64 out_b = (max_rects * 6ull * stride + 15) & ~15ull;
                                        u64 out_off = rect_scratch_used;
                                        rect_scratch_used += out_b;
                                        if (rect_prepped < rect_expands) rect_offs[rect_prepped++] = out_off;
                                        if (ep && args_off && ro[1] && (!is_idx || ro[6]) && max_rects > 0 && stride > 0) {
                                            struct rect_expand_params prm = {0};
                                            prm.stride = (uint32_t)stride;
                                            prm.max_rects = (uint32_t)max_rects;
                                            prm.elems_len = (uint32_t)elen;
                                            prm.indexed = is_idx ? (wide_idx ? 2u : 1u) : 0u;
                                            prm.src_verts = (uint32_t)src_verts;
                                            for (u64 ei = 0; ei < elen; ei++) {
                                                u64 ew = ro[8 + ei];
                                                prm.elem_off[ei] = (uint32_t)(ew & 0xffffffffu);
                                                prm.elem_kind[ei] = (uint32_t)((ew >> 32) & 0xffu);
                                                prm.elem_n[ei] = (uint32_t)((ew >> 40) & 0xffu);
                                            }
                                            [compute setComputePipelineState:ep];
                                            [compute setBuffer:scratch offset:args_off atIndex:0];
                                            [compute setBuffer:OBJ(ro[1]) offset:ro[2] atIndex:1];
                                            [compute setBuffer:rect_scratch offset:out_off atIndex:2];
                                            [compute setBytes:&prm length:sizeof(prm) atIndex:3];
                                            [compute setBuffer:(is_idx ? OBJ(ro[6]) : scratch) offset:(is_idx ? ro[7] : 0) atIndex:4];
                                            [compute dispatchThreadgroups:MTLSizeMake((max_rects + 63) / 64, 1, 1)
                                                    threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
                                        }
                                        gi += gl;
                                    }
                                    if (rp && args_off && min_max_rects != ~0ull) {
                                        struct rect_rewrite_params rw = { (uint32_t)min_max_rects, group_indexed };
                                        [compute memoryBarrierWithScope:MTLBarrierScopeBuffers];
                                        [compute setComputePipelineState:rp];
                                        [compute setBuffer:scratch offset:args_off atIndex:0];
                                        [compute setBytes:&rw length:sizeof(rw) atIndex:1];
                                        [compute dispatchThreadgroups:MTLSizeMake(1, 1, 1)
                                                threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                                        [compute memoryBarrierWithScope:MTLBarrierScopeBuffers];
                                    }
                                    RESET_COMPUTE_CACHE();
                                    i = group_end;
                                    continue;
                                }
                                if ((h & 0xffff) == K_INDIRECT && l == 17) k++;
                                i += l;
                            }
                        }
                    }
                }
                END_COMPUTE
                MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                static const MTLLoadAction loads[3] = {MTLLoadActionLoad, MTLLoadActionClear, MTLLoadActionDontCare};
                static const MTLStoreAction stores[2] = {MTLStoreActionStore, MTLStoreActionDontCare};
                for (int i = 0; i < 8; i++) {
                    const u64 *c = o + 5 * i;
                    if (!c[0]) continue;
                    __unsafe_unretained MTLRenderPassColorAttachmentDescriptor *d = pass.colorAttachments[i];
                    __unsafe_unretained id<MTLTexture> ct = OBJ(c[0]);
                    d.texture = ct;
                    d.level = c[1] & 0xffff;
                    // A 3D texture's slices are its depth planes.
                    if (ct.textureType == MTLTextureType3D) d.depthPlane = c[1] >> 16 & 0xffff;
                    else d.slice = c[1] >> 16 & 0xffff;
                    d.loadAction = loads[(c[2] & 0xff) % 3];
                    d.storeAction = stores[(c[2] >> 8 & 0xff) % 2];
                    d.clearColor = MTLClearColorMake(as_float(c[3]), as_float(c[3] >> 32), as_float(c[4]), as_float(c[4] >> 32));
                }
                const u64 *dp = o + 40, *st = o + 44;
                if (dp[0]) {
                    __unsafe_unretained MTLRenderPassDepthAttachmentDescriptor *da = pass.depthAttachment;
                    da.texture = OBJ(dp[0]);
                    da.level = dp[1] & 0xffff;
                    da.slice = dp[1] >> 16 & 0xffff;
                    da.loadAction = loads[(dp[2] & 0xff) % 3];
                    da.storeAction = stores[(dp[2] >> 8 & 0xff) % 2];
                    double cd = as_float(dp[3]);
                    if (da.loadAction == MTLLoadActionClear
                        && da.texture.pixelFormat == MTLPixelFormatDepth16Unorm
                        && cd > 0.0 && cd < 1.0) {
                        cd = (floor(cd * 65535.0 + 0.5) + 0.25) / 65535.0;
                        if (cd > 1.0) cd = 1.0;
                    }
                    da.clearDepth = cd;
                }
                if (st[0]) {
                    __unsafe_unretained MTLRenderPassStencilAttachmentDescriptor *sa = pass.stencilAttachment;
                    sa.texture = OBJ(st[0]);
                    sa.level = st[1] & 0xffff;
                    sa.slice = st[1] >> 16 & 0xffff;
                    sa.loadAction = loads[(st[2] & 0xff) % 3];
                    sa.storeAction = stores[(st[2] >> 8 & 0xff) % 2];
                    sa.clearStencil = (uint32_t)st[3];
                }
                // A pass with no attachment (rasterizing for its side effects)
                // needs its size and sample count given.
                pass.renderTargetWidth = o[48];
                pass.renderTargetHeight = o[49];
                pass.defaultRasterSampleCount = o[50] ? o[50] : 1;
                if (o[51] > 1) pass.renderTargetArrayLength = o[51];
                if (gt_sb && gt_n < GT_MAX) {
                    pass.sampleBufferAttachments[0].sampleBuffer = gt_sb;
                    pass.sampleBufferAttachments[0].startOfVertexSampleIndex = 2 * gt_n;
                    pass.sampleBufferAttachments[0].endOfFragmentSampleIndex = 2 * gt_n + 1;
                    gt_cur = &gt_rec[gt_n++]; memset(gt_cur, 0, sizeof *gt_cur); GT_PRE();
                    gt_cur->kind = 1; gt_cur->w = (uint32_t)o[48]; gt_cur->h = (uint32_t)o[49];
                } else {
                    gt_cur = NULL;
                }
                render = [commands renderCommandEncoderWithDescriptor:pass];
                ENC_LABEL(render, 'R')
                if (!render) { ok = 0; break; }
                RESET_RENDER_CACHE();
                [render waitForFence:fence beforeStages:ALL_RENDER];
                pass_w = o[48];
                pass_h = o[49];
                if (fg_pass_capture_enabled() && !fg_temporal_seen) {
                    fg_pass_desc = pass;
                    fg_draw_writes = 0;
                    fg_draw_rev_z = -1;
                }
                break;
            }
            case K_END_PASS:
                if (cur_begin) { prev_begin = cur_begin; adj = 1; }
                END_RENDER
                break;
            case K_RENDER_PIPELINE:
                if (len != 3 || !render) { ok = 0; break; }
                fp_rp = o[0];
                if (cur_rpipe != o[0]) { [render setRenderPipelineState:OBJ(o[0])]; cur_rpipe = o[0]; }
                if (cur_rdstate != o[1]) { [render setDepthStencilState:o[1] ? OBJ(o[1]) : default_depth]; cur_rdstate = o[1]; }
                if (fg_pass_desc) {
                    NSNumber *cw = objc_getAssociatedObject(OBJ(o[0]), &fg_color_writes_key);
                    fg_pipe_writes = cw ? cw.unsignedIntValue : 0u;
                    NSNumber *dc = o[1] ? objc_getAssociatedObject(OBJ(o[1]), &fg_depth_compare_key) : nil;
                    fg_pipe_rev_z = dc ? fg_pass_reverse_for_compare(dc.unsignedIntegerValue) : -1;
                }
                break;
            case K_RASTER:
                if (len != 8 || !render) { ok = 0; break; }
                if (!cur_has_raster || memcmp(cur_raster, o, sizeof(cur_raster)) != 0) {
                    memcpy(cur_raster, o, sizeof(cur_raster));
                    cur_has_raster = 1;
                    [render setCullMode:(MTLCullMode)o[0]];
                    [render setFrontFacingWinding:(MTLWinding)o[1]];
                    [render setTriangleFillMode:(MTLTriangleFillMode)o[2]];
                    [render setDepthBias:as_float(o[3]) slopeScale:as_float(o[4]) clamp:as_float(o[5])];
                    [render setDepthClipMode:(MTLDepthClipMode)o[6]];
                }
                break;
            case K_VIEWPORTS: {
                if (len < 2 || !render || len != 2 + 3 * o[0] || o[0] > 16) { ok = 0; break; }
                MTLViewport v[16];
                for (u64 i = 0; i < o[0]; i++) {
                    const u64 *x = o + 1 + 3 * i;
                    v[i] = (MTLViewport){as_float(x[0]), as_float(x[0] >> 32), as_float(x[1]), as_float(x[1] >> 32),
                                         as_float(x[2]), as_float(x[2] >> 32)};
                }
                [render setViewports:v count:o[0]];
                break;
            }
            case K_SCISSORS: {
                if (len < 2 || !render || len != 2 + 2 * o[0] || o[0] > 16) { ok = 0; break; }
                MTLScissorRect r[16];
                for (u64 i = 0; i < o[0]; i++) {
                    const u64 *x = o + 1 + 2 * i;
                    NSUInteger sx = (NSUInteger)(x[0] & 0xffffffff), sy = (NSUInteger)(x[0] >> 32);
                    NSUInteger sw = (NSUInteger)(x[1] & 0xffffffff), sh = (NSUInteger)(x[1] >> 32);
                    if (pass_w && sx > pass_w) sx = pass_w;
                    if (pass_h && sy > pass_h) sy = pass_h;
                    if (pass_w && sx + sw > pass_w) sw = pass_w - sx;
                    if (pass_h && sy + sh > pass_h) sh = pass_h - sy;
                    r[i] = (MTLScissorRect){sx, sy, sw, sh};
                }
                [render setScissorRects:r count:o[0]];
                break;
            }
            case K_BLEND_COLOR:
                if (len != 3 || !render) { ok = 0; break; }
                if (!cur_has_blend || cur_blend[0] != o[0] || cur_blend[1] != o[1]) {
                    cur_blend[0] = o[0]; cur_blend[1] = o[1]; cur_has_blend = 1;
                    [render setBlendColorRed:as_float(o[0]) green:as_float(o[0] >> 32) blue:as_float(o[1]) alpha:as_float(o[1] >> 32)];
                }
                break;
            case K_STENCIL_REF:
                if (len != 3 || !render) { ok = 0; break; }
                if (!cur_has_sref || cur_sref[0] != o[0] || cur_sref[1] != o[1]) {
                    cur_sref[0] = o[0]; cur_sref[1] = o[1]; cur_has_sref = 1;
                    [render setStencilFrontReferenceValue:(uint32_t)o[0] backReferenceValue:(uint32_t)o[1]];
                }
                break;
            case K_ARGS: {
                if (len != 6 || !render) { ok = 0; break; }
                const void *bytes = (const void *)(uintptr_t)o[1];
                u64 stage = o[0];
                if (reuse_args && stage < 4 && cur_rtlab[stage] &&
                    (!o[3] || cur_rh[stage][0] == o[3]) && (!o[4] || cur_rh[stage][1] == o[4]) &&
                    same_args(render_args[stage], bytes, o[2], 256)) break;
                int use_tlab = (tlab_ptr && o[2] && tlab_used + o[2] <= tlab_cap);
                u64 toff = 0;
                if (use_tlab) {
                    toff = tlab_used;
                    memcpy(tlab_ptr + toff, bytes, o[2]);
                    if (reuse_args && stage < 4) render_args[stage] = (struct bound_args){tlab_ptr + toff, o[2]};
                    tlab_used += (o[2] + 15) & ~15ull;
                }
                switch (o[0]) {
                case 0:
                    if (o[3] && cur_rh[0][0] != o[3]) { [render setVertexBuffer:OBJ(o[3]) offset:0 atIndex:0]; cur_rh[0][0] = o[3]; }
                    if (o[4] && cur_rh[0][1] != o[4]) { [render setVertexBuffer:OBJ(o[4]) offset:0 atIndex:1]; cur_rh[0][1] = o[4]; }
                    if (use_tlab) {
                        if (!cur_rtlab[0]) { [render setVertexBuffer:tlab offset:toff atIndex:2]; cur_rtlab[0] = 1; }
                        else [render setVertexBufferOffset:toff atIndex:2];
                    } else { [render setVertexBytes:bytes length:o[2] atIndex:2]; cur_rtlab[0] = 0; }
                    break;
                case 1:
                    if (o[3] && cur_rh[1][0] != o[3]) { [render setFragmentBuffer:OBJ(o[3]) offset:0 atIndex:0]; cur_rh[1][0] = o[3]; }
                    if (o[4] && cur_rh[1][1] != o[4]) { [render setFragmentBuffer:OBJ(o[4]) offset:0 atIndex:1]; cur_rh[1][1] = o[4]; }
                    if (use_tlab) {
                        if (!cur_rtlab[1]) { [render setFragmentBuffer:tlab offset:toff atIndex:2]; cur_rtlab[1] = 1; }
                        else [render setFragmentBufferOffset:toff atIndex:2];
                    } else { [render setFragmentBytes:bytes length:o[2] atIndex:2]; cur_rtlab[1] = 0; }
                    break;
                case 2:
                    if (o[3] && cur_rh[2][0] != o[3]) { [render setMeshBuffer:OBJ(o[3]) offset:0 atIndex:0]; cur_rh[2][0] = o[3]; }
                    if (o[4] && cur_rh[2][1] != o[4]) { [render setMeshBuffer:OBJ(o[4]) offset:0 atIndex:1]; cur_rh[2][1] = o[4]; }
                    if (use_tlab) {
                        if (!cur_rtlab[2]) { [render setMeshBuffer:tlab offset:toff atIndex:2]; cur_rtlab[2] = 1; }
                        else [render setMeshBufferOffset:toff atIndex:2];
                    } else { [render setMeshBytes:bytes length:o[2] atIndex:2]; cur_rtlab[2] = 0; }
                    break;
                case 3:
                    if (o[3] && cur_rh[3][0] != o[3]) { [render setObjectBuffer:OBJ(o[3]) offset:0 atIndex:0]; cur_rh[3][0] = o[3]; }
                    if (o[4] && cur_rh[3][1] != o[4]) { [render setObjectBuffer:OBJ(o[4]) offset:0 atIndex:1]; cur_rh[3][1] = o[4]; }
                    if (use_tlab) {
                        if (!cur_rtlab[3]) { [render setObjectBuffer:tlab offset:toff atIndex:2]; cur_rtlab[3] = 1; }
                        else [render setObjectBufferOffset:toff atIndex:2];
                    } else { [render setObjectBytes:bytes length:o[2] atIndex:2]; cur_rtlab[3] = 0; }
                    break;
                default:
                    ok = 0;
                }
                break;
            }
            case K_DRAW:
                if (len != 6 || !render) { ok = 0; break; }
                FLUSH_RENDER_BARRIER();
                if (fg_pass_desc) {
                    fg_draw_writes |= fg_pipe_writes | (fg_pipe_rev_z >= 0 ? FG_DEPTH_WRITE : 0u);
                    if (fg_pipe_rev_z >= 0) fg_draw_rev_z = fg_pipe_rev_z;
                }
                render_dirty = 1;
                FP_COUNT(fp_rp);
                FP_ADD(fp_rp, o[3]);
                [render drawPrimitives:(MTLPrimitiveType)o[0] vertexStart:o[1] vertexCount:o[2] instanceCount:o[3] baseInstance:o[4]];
                break;
            case K_DRAW_INDEXED:
                if (len != 9 || !render) { ok = 0; break; }
                FLUSH_RENDER_BARRIER();
                if (fg_pass_desc) {
                    fg_draw_writes |= fg_pipe_writes | (fg_pipe_rev_z >= 0 ? FG_DEPTH_WRITE : 0u);
                    if (fg_pipe_rev_z >= 0) fg_draw_rev_z = fg_pipe_rev_z;
                }
                render_dirty = 1;
                FP_COUNT(fp_rp);
                FP_ADD(fp_rp, o[5]);
                [render drawIndexedPrimitives:(MTLPrimitiveType)o[0] indexCount:o[1]
                                    indexType:o[2] ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16
                                  indexBuffer:OBJ(o[3]) indexBufferOffset:o[4]
                                instanceCount:o[5] baseVertex:(NSInteger)o[6] baseInstance:o[7]];
                break;
            case K_UPLOAD:
                if (profile_cpu) atomic_fetch_add(&cmd_upload, 1);
                if (len != 14) { ok = 0; break; }
                FP_COUNT(o[4] | 3);
                BLIT
                gt_pre[2]++;
                // A combined depth-stencil texture takes its depth plane (the plane D3D12 copies as subresource plane 0).
                [blit copyFromBuffer:OBJ(o[0]) sourceOffset:o[1] sourceBytesPerRow:o[2] sourceBytesPerImage:o[3]
                          sourceSize:MTLSizeMake(o[10], o[11], o[12]) toTexture:OBJ(o[4]) destinationSlice:o[6]
                    destinationLevel:o[5] destinationOrigin:MTLOriginMake(o[7], o[8], o[9])
                             options:depth_plane_option(OBJ(o[4]))];
                break;
            case K_COPY_TEXTURE:
                if (profile_cpu) atomic_fetch_add(&cmd_copytex, 1);
                if (len != 16) { ok = 0; break; }
                FP_COUNT(o[9] | 4);
                BLIT
                gt_pre[2]++;
                [blit copyFromTexture:OBJ(o[0]) sourceSlice:o[1] sourceLevel:o[2] sourceOrigin:MTLOriginMake(o[3], o[4], o[5])
                           sourceSize:MTLSizeMake(o[6], o[7], o[8]) toTexture:OBJ(o[9]) destinationSlice:o[10]
                     destinationLevel:o[11] destinationOrigin:MTLOriginMake(o[12], o[13], o[14])];
                break;
            case K_RESOLVE: {
                // An empty render pass that loads the multisample texture and resolves it into the single-sample
                // one, keeping the multisample texels for later passes. Colour formats only (the caller checks).
                if (len != 7 || !o[0] || !o[3]) { ok = 0; break; }
                __unsafe_unretained id<MTLTexture> ms = OBJ(o[0]), one = OBJ(o[3]);
                if (ms.sampleCount < 2 || one.sampleCount != 1 || ms.pixelFormat != one.pixelFormat) { ok = 0; break; }
                END_COMPUTE END_BLIT END_RENDER
                MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                __unsafe_unretained MTLRenderPassColorAttachmentDescriptor *ra = pass.colorAttachments[0];
                ra.texture = ms;
                ra.slice = o[1];
                ra.level = o[2];
                ra.loadAction = MTLLoadActionLoad;
                ra.storeAction = MTLStoreActionStoreAndMultisampleResolve;
                ra.resolveTexture = one;
                ra.resolveSlice = o[4];
                ra.resolveLevel = o[5];
                render = [commands renderCommandEncoderWithDescriptor:pass];
                ENC_LABEL(render, 'R')
                if (!render) { ok = 0; break; }
                RESET_RENDER_CACHE();
                [render waitForFence:fence beforeStages:ALL_RENDER];
                END_RENDER
                break;
            }
            case K_CLEAR_RECT: {
                // A pass on each slice that loads it and draws the colour over the scissor rectangle; the
                // texels outside the rectangle stay.
                if (len != 10 || !o[0] || o[4] > 2) { ok = 0; break; }
                __unsafe_unretained id<MTLTexture> ct = OBJ(o[0]);
                if (o[2] >= ct.mipmapLevelCount) { ok = 0; break; }
                u64 cw = MAX(ct.width >> o[2], 1), ch = MAX(ct.height >> o[2], 1);
                u64 cx = o[5] & 0xffffffff, cy = o[5] >> 32, rw = o[6] & 0xffffffff, rh = o[6] >> 32;
                if (cx >= cw || cy >= ch || !rw || !rh) break;
                if (rw > cw - cx) rw = cw - cx;
                if (rh > ch - cy) rh = ch - cy;
                id<MTLRenderPipelineState> cp = clear_rect_pipeline(ct.pixelFormat, ct.sampleCount, o[4]);
                if (!cp) break;
                uint32_t cv[4] = { (uint32_t)o[7], (uint32_t)(o[7] >> 32), (uint32_t)o[8], (uint32_t)(o[8] >> 32) };
                END_COMPUTE END_BLIT END_RENDER
                for (u64 cs = 0; cs < (o[3] ? o[3] : 1); cs++) {
                    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                    __unsafe_unretained MTLRenderPassColorAttachmentDescriptor *ra = pass.colorAttachments[0];
                    ra.texture = ct;
                    ra.level = o[2];
                    if (ct.textureType == MTLTextureType3D) ra.depthPlane = o[1] + cs;
                    else ra.slice = o[1] + cs;
                    ra.loadAction = MTLLoadActionLoad;
                    ra.storeAction = MTLStoreActionStore;
                    render = [commands renderCommandEncoderWithDescriptor:pass];
                    ENC_LABEL(render, 'R')
                    if (!render) { ok = 0; break; }
                    RESET_RENDER_CACHE();
                    [render waitForFence:fence beforeStages:ALL_RENDER];
                    [render setRenderPipelineState:cp];
                    [render setScissorRect:(MTLScissorRect){ cx, cy, rw, rh }];
                    [render setFragmentBytes:cv length:sizeof(cv) atIndex:0];
                    [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    END_RENDER
                }
                break;
            }
            case K_DOWNLOAD:
                if (profile_cpu) atomic_fetch_add(&cmd_download, 1);
                if (len != 14) { ok = 0; break; }
                FP_COUNT(o[0] | 5);
                BLIT
                gt_pre[2]++;
                [blit copyFromTexture:OBJ(o[0]) sourceSlice:o[2] sourceLevel:o[1] sourceOrigin:MTLOriginMake(o[3], o[4], o[5])
                           sourceSize:MTLSizeMake(o[6], o[7], o[8]) toBuffer:OBJ(o[9]) destinationOffset:o[10]
               destinationBytesPerRow:o[11] destinationBytesPerImage:o[12]
                              options:depth_plane_option(OBJ(o[0]))];
                break;
            case K_VERTEX_BUFFERS: {
                if (len < 2 || !render || len != 2 + 4 * o[0]) { ok = 0; break; }
                for (u64 i = 0; i < o[0]; i++) {
                    const u64 *b = o + 1 + 4 * i;
                    if (reuse_args && b[0] < 25) {
                        const u64 *previous = vertex_slots[b[0]];
                        vertex_slots[b[0]] = b;
                        if (previous && previous[1] == b[1] && previous[3] == b[3]) {
                            if (previous[2] == b[2]) continue;
                            if (b[1]) {
                                [render setVertexBufferOffset:b[2] attributeStride:b[3] atIndex:6 + b[0]];
                                continue;
                            }
                        }
                    }
                    [render setVertexBuffer:OBJ(b[1]) offset:b[2] attributeStride:b[3] atIndex:6 + b[0]];
                }
                break;
            }
            case K_DRAW_GEOMETRY: {
                if (len != 11 || !render) { ok = 0; break; }
                if (fg_pass_desc) {
                    fg_draw_writes |= fg_pipe_writes | (fg_pipe_rev_z >= 0 ? FG_DEPTH_WRITE : 0u);
                    if (fg_pipe_rev_z >= 0) fg_draw_rev_z = fg_pipe_rev_z;
                }
                FP_COUNT(fp_rp);
                uint32_t count = (uint32_t)o[2], instances = (uint32_t)o[3];
                uint32_t vertices = (uint32_t)o[7], prims = (uint32_t)o[8];
                if (!count || !instances || !vertices || !prims) break;
                // {count, instances, first, base instance} drawn, {count,
                // instances, first index, base vertex, base instance} indexed.
                uint32_t args[5] = {count, instances, (uint32_t)o[4], (uint32_t)(o[0] ? o[5] : o[6]), (uint32_t)(o[0] ? o[6] : 0)};
                struct draw_info info = {
                    .index_type = (uint16_t)o[0], .topology = 3,
                    .primitives_per_mesh_group = (uint16_t)prims, .object_group_vertices = (uint16_t)vertices,
                    .mesh_group_primitives = (uint16_t)prims, .geometry_instances = (uint16_t)(o[9] ? o[9] : 1),
                    .index_buffer = o[1],
                };
                [render setObjectBytes:args length:sizeof(args) atIndex:4];
                object_scratch = false;
                if (!reuse_args || !has_info || memcmp(&last_info, &info, sizeof(info))) {
                    [render setObjectBytes:&info length:sizeof(info) atIndex:5];
                    [render setMeshBytes:&info length:sizeof(info) atIndex:5];
                    last_info = info;
                    has_info = true;
                }
                FLUSH_RENDER_BARRIER();
                render_dirty = 1;
                [render drawMeshThreadgroups:MTLSizeMake((count + vertices - 1) / vertices, instances, 1)
                 threadsPerObjectThreadgroup:MTLSizeMake(vertices, 1, 1)
                   threadsPerMeshThreadgroup:MTLSizeMake(prims, 1, 1)];
                break;
            }
            case K_DRAW_MESH:
                if (len != 7 || !render) { ok = 0; break; }
                if (fg_pass_desc) {
                    fg_draw_writes |= fg_pipe_writes | (fg_pipe_rev_z >= 0 ? FG_DEPTH_WRITE : 0u);
                    if (fg_pipe_rev_z >= 0) fg_draw_rev_z = fg_pipe_rev_z;
                }
                FP_COUNT(fp_rp);
                FP_ADD(fp_rp, o[0] * o[1] * o[2]);
                FLUSH_RENDER_BARRIER();
                render_dirty = 1;
                [render drawMeshThreadgroups:MTLSizeMake(o[0], o[1], o[2])
                 threadsPerObjectThreadgroup:MTLSizeMake(1, 1, 1)
                   threadsPerMeshThreadgroup:MTLSizeMake(o[3], o[4], o[5])];
                break;
            case K_SYNC_DEPTH: {
                if (len != 6) { ok = 0; break; }
                u64 mode = o[0], w = o[3], h = o[4];
                if (!o[1] || !o[2] || !w || !h) break;
                if (mode == 1 || mode == 3 || mode == 5) {
                    // Depth/stencil -> color uint twin: compute read of depth/stencil is valid on Metal.
                    u64 pidx = mode == 1 ? 1 : (mode == 3 ? 2 : 3);
                    __unsafe_unretained id<MTLComputePipelineState> sp = sync_depth_pipeline(pidx);
                    if (!sp) break;
                    COMPUTE
                    if (compute_dirty) [compute memoryBarrierWithScope:MTLBarrierScopeTextures];
                    if (enc_notes && enc_note.length < 512) [enc_note appendFormat:@" depth=%llu@%llu", mode, at];
                    [compute setComputePipelineState:sp];
                    cur_cpipe = 0;
                    [compute setTexture:OBJ(o[1]) atIndex:0];
                    [compute setTexture:OBJ(o[2]) atIndex:1];
                    [compute dispatchThreadgroups:MTLSizeMake((w + 7) / 8, (h + 7) / 8, 1)
                            threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                    [compute memoryBarrierWithScope:MTLBarrierScopeTextures];
                } else if (mode == 0 || mode == 2 || mode == 4) {
                    // Color uint twin -> depth/stencil: use blit via scratch buffer (Apple Silicon forbids
                    // compute shader writes directly to depth/stencil pixel formats).
                    __unsafe_unretained id<MTLTexture> sv = OBJ(o[1]);
                    __unsafe_unretained id<MTLTexture> dv = OBJ(o[2]);
                    __unsafe_unretained id<MTLTexture> st = sv.parentTexture ?: sv;
                    NSUInteger sl = sv.parentTexture ? sv.parentRelativeLevel : 0;
                    NSUInteger ss = sv.parentTexture ? sv.parentRelativeSlice : 0;
                    __unsafe_unretained id<MTLTexture> dt = dv.parentTexture ?: dv;
                    NSUInteger dl = dv.parentTexture ? dv.parentRelativeLevel : 0;
                    NSUInteger ds = dv.parentTexture ? dv.parentRelativeSlice : 0;
                    MTLPixelFormat dfmt = dt.pixelFormat;
                    MTLBlitOption bopt = MTLBlitOptionNone;
                    if (dfmt == MTLPixelFormatDepth32Float_Stencil8) {
                        bopt = (mode == 4) ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionDepthFromDepthStencil;
                    }
                    if (mode == 0 && dfmt != MTLPixelFormatDepth16Unorm) {
                        // Upgraded D16 -> Depth32Float / Depth32Float_Stencil8: expand u16 to float32 in scratch.
                        __unsafe_unretained id<MTLComputePipelineState> sp = sync_depth_pipeline(0);
                        u64 bpr = ((w * 4) + 255ull) & ~255ull;
                        u64 bytes = bpr * h;
                        id<MTLBuffer> scratch = sp ? sync_depth_scratch_buf(bytes, &cb_retain) : nil;
                        if (!scratch) break;
                        uint32_t stride = (uint32_t)(bpr / 4);
                        COMPUTE
                        if (compute_dirty) [compute memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
                        [compute setComputePipelineState:sp];
                        RESET_COMPUTE_CACHE();
                        [compute setTexture:sv atIndex:0];
                        [compute setBuffer:scratch offset:0 atIndex:0];
                        [compute setBytes:&stride length:sizeof(stride) atIndex:1];
                        [compute dispatchThreadgroups:MTLSizeMake((w + 7) / 8, (h + 7) / 8, 1)
                                threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                        BLIT
                        [blit copyFromBuffer:scratch sourceOffset:0 sourceBytesPerRow:bpr sourceBytesPerImage:bytes
                                  sourceSize:MTLSizeMake(w, h, 1)
                                   toTexture:dt destinationSlice:ds destinationLevel:dl
                           destinationOrigin:MTLOriginMake(0, 0, 0) options:bopt];
                    } else {
                        u64 bpp = (mode == 0) ? 2 : (mode == 2 ? 4 : 1);
                        u64 bpr = ((w * bpp) + 255ull) & ~255ull;
                        u64 bytes = bpr * h;
                        id<MTLBuffer> scratch = sync_depth_scratch_buf(bytes, &cb_retain);
                        if (!scratch) break;
                        BLIT
                        [blit copyFromTexture:st sourceSlice:ss sourceLevel:sl
                                 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                                     toBuffer:scratch destinationOffset:0
                         destinationBytesPerRow:bpr destinationBytesPerImage:bytes];
                        [blit copyFromBuffer:scratch sourceOffset:0 sourceBytesPerRow:bpr sourceBytesPerImage:bytes
                                  sourceSize:MTLSizeMake(w, h, 1)
                                   toTexture:dt destinationSlice:ds destinationLevel:dl
                           destinationOrigin:MTLOriginMake(0, 0, 0) options:bopt];
                    }
                }
                break;
            }
            case K_AMBIENT: {
                if (len != 10) { ok = 0; break; }
                __unsafe_unretained id<MTLComputePipelineState> ap = ambient_pipeline(o[0]);
                if (!ap || !ambient_cells || !ambient_points || !o[4] || !o[5] || !o[6]) break;
                bool store_depth = ambient_depth && o[0] == 3 && o[2] && o[4] == 20 && o[5] == 45 && o[6] == 1;
                bool use_depth = o[0] == 4 && depth_gather && o == depth_gather + 10 &&
                    o[2] == depth_gather[2] && o[8] && o[8] == depth_gather[8] &&
                    !memcmp((const void *)(uintptr_t)o[7], (const void *)(uintptr_t)depth_gather[7], o[8]);
                depth_gather = store_depth ? o : NULL;
                if (store_depth) ap = cached_gather;
                if (use_depth) ap = cached_raise;
                static const MTLSize tgs[8] = {
                    {8, 4, 1}, {1, 1, 1}, {8, 4, 1}, {8, 2, 1}, {8, 8, 1}, {8, 8, 2}, {8, 8, 1}, {8, 8, 1}
                };
                // The stream counts 8x8 shading tiles. Combine 4x4 of them;
                // ambient_raise bounds-checks the last partial row and column.
                MTLSize groups = MTLSizeMake(o[4], o[5], o[6]);
                MTLSize threads = tgs[o[0]];
                if (use_depth && cached_raise_threads.width) {
                    threads = cached_raise_threads;
                    groups.width = (groups.width * 8 + threads.width - 1) / threads.width;
                    groups.height = (groups.height * 8 + threads.height - 1) / threads.height;
                } else if (o[0] == 4 && ambient_large_groups) {
                    groups.width = (groups.width + 3) / 4;
                    groups.height = (groups.height + 3) / 4;
                    threads = MTLSizeMake(32, 32, 1);
                }
                GT_OWN(GT_AMBIENT + o[0])
                COMPUTE
                GT_OWNED(GT_AMBIENT + o[0])
                if (compute_dirty) [compute memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
                [compute setComputePipelineState:ap];
                RESET_COMPUTE_CACHE();
                [compute setBuffer:ambient_cells offset:0 atIndex:0];
                [compute setBuffer:ambient_points offset:0 atIndex:1];
                [compute setBytes:(const void *)(uintptr_t)o[7] length:o[8] atIndex:2];
                if (ambient_unroll_ao && o[0] == 4) {
                    const float spiral[2] = {2.399963f, 12.0f};
                    [compute setBytes:spiral length:sizeof spiral atIndex:4];
                }
                if (store_depth || use_depth) [compute setBuffer:ambient_depth offset:0 atIndex:3];
                if (o[1]) [compute setTexture:OBJ(o[1]) atIndex:0];
                if (o[2]) [compute setTexture:OBJ(o[2]) atIndex:1];
                if (o[3]) [compute setTexture:OBJ(o[3]) atIndex:2];
                [compute dispatchThreadgroups:groups threadsPerThreadgroup:threads];
                [compute memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
                compute_dirty = 0;
                break;
            }
            case K_CLEAR_UAV: {
                if (profile_cpu) atomic_fetch_add(&cmd_clearuav, 1);
                if (len != 8) { ok = 0; break; }
                FP_COUNT(o[1] | 6);
                u64 mode = o[0];
                __unsafe_unretained id<MTLComputePipelineState> cp = clear_uav_pipeline(mode);
                if (!cp || !o[1]) break;
                struct clear_uav_args ca = {
                    .v = { (uint32_t)o[5], (uint32_t)(o[5] >> 32), (uint32_t)o[6], (uint32_t)(o[6] >> 32) },
                    .x0 = (uint32_t)o[2],
                    .y0 = (uint32_t)(o[2] >> 32),
                    .w = (uint32_t)o[3],
                    .h = (uint32_t)(o[3] >> 32),
                    .slices = (uint32_t)o[4],
                    .channels = (uint32_t)(o[3] >> 32),
                };
                if (mode == 0) {
                    if (!ca.w) break;
                    COMPUTE
                    if (compute_dirty) [compute memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
                    [compute setComputePipelineState:cp];
                    RESET_COMPUTE_CACHE();
                    [compute setBuffer:OBJ(o[1]) offset:o[2] atIndex:0];
                    [compute setBytes:&ca length:sizeof(ca) atIndex:1];
                    [compute dispatchThreadgroups:MTLSizeMake((ca.w + 63) / 64, 1, 1)
                            threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
                    // Flush both buffer and texture scopes so typed Buffer<T>/RWBuffer<T>
                    // (MTLTextureTypeTextureBuffer) views do not read stale texture-cache
                    // lines under concurrent compute (`WINMAC_METAL_SERIAL_COMPUTE=0`).
                    [compute memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
                    compute_dirty = 0;
                } else if (mode <= 10) {
                    if (!ca.w || !ca.h) break;
                    u64 z = (mode >= 4) ? (ca.slices ? ca.slices : 1) : 1;
                    COMPUTE
                    if (compute_dirty) [compute memoryBarrierWithScope:MTLBarrierScopeTextures];
                    [compute setComputePipelineState:cp];
                    RESET_COMPUTE_CACHE();
                    [compute setTexture:OBJ(o[1]) atIndex:0];
                    [compute setBytes:&ca length:sizeof(ca) atIndex:0];
                    if (mode <= 3) {
                        [compute dispatchThreadgroups:MTLSizeMake((ca.w + 7) / 8, (ca.h + 7) / 8, 1)
                                threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                    } else {
                        [compute dispatchThreadgroups:MTLSizeMake((ca.w + 7) / 8, (ca.h + 7) / 8, z)
                                threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                    }
                    compute_dirty = 1;
                }
                break;
            }
            case K_BUILD_BOTTOM: {
                if (len < 6 || len != 6 + o[3] * RT_GEOMETRY_WORDS || !o[0] || !o[3] || !rt_scratch) { ok = 0; break; }
                RT_SCRATCH(o[2])
                GT_ACCEL_KIND((o[1] & 0x100) ? GT_ACCEL + 1 : GT_ACCEL)
                if (gt_cur) gt_cur->calls++;
                if (enc_note) {
                    [enc_note appendFormat:@" [bottom at %llu: %lu bytes, scratch %llu at %llu of %lu, %llu geometries:", at, (unsigned long)((id<MTLAccelerationStructure>)OBJ(o[0])).size, o[2], rt_at, (unsigned long)rt_scratch.length, o[3]];
                    for (u64 gi = 0; gi < o[3]; gi++) { const u64 *g = o + 5 + gi * RT_GEOMETRY_WORDS;
                        [enc_note appendFormat:@" (%llu triangles, vertices format %llu stride %llu, %llu bytes from %llu of %lu%s, indices type %llu, %llu bytes from %llu of %lu%s%s)", g[7], g[3], g[2], g[11], g[1],
                            (unsigned long)(g[0] ? ((id<MTLBuffer>)OBJ(g[0])).length : 0), g[0] == o[4] ? " UNMAPPED" : "", g[6], g[12], g[5],
                            (unsigned long)(g[6] && g[4] ? ((id<MTLBuffer>)OBJ(g[4])).length : 0), g[6] && g[4] == o[4] ? " UNMAPPED" : "", g[9] ? ", a transform" : ""]; }
                    [enc_note appendString:@"]"];
                }
                // Usage bit 8 (RT_REFIT): the structure is refitted where it stands from the same geometries moved.
                if (o[1] & 0x100)
                    // rt_bottom supplies triangle vertices and no per-primitive payload.
                    [accel refitAccelerationStructure:OBJ(o[0]) descriptor:rt_bottom(o + 5, o[3], o[1], o[4])
                        destination:nil scratchBuffer:rt_scratch scratchBufferOffset:rt_at
                        options:MTLAccelerationStructureRefitOptionVertexData];
                else
                    [accel buildAccelerationStructure:OBJ(o[0]) descriptor:rt_bottom(o + 5, o[3], o[1], o[4]) scratchBuffer:rt_scratch scratchBufferOffset:rt_at];
                END_ACCEL_RUN
                break;
            }
            case K_BUILD_TOP: {
                if (len != 9 || !o[0] || !o[3] || !o[5] || !rt_scratch) { ok = 0; break; }
                RT_SCRATCH(o[2])
                GT_ACCEL_KIND(GT_ACCEL + 2)
                if (gt_cur) gt_cur->calls++;
                if (enc_note) [enc_note appendFormat:@" [top at %llu: %lu bytes, scratch %llu at %llu of %lu, at most %llu instances, records from %llu of %lu]", at, (unsigned long)((id<MTLAccelerationStructure>)OBJ(o[0])).size, o[2], rt_at, (unsigned long)rt_scratch.length, o[7], o[4], (unsigned long)((id<MTLBuffer>)OBJ(o[3])).length];
                [accel buildAccelerationStructure:OBJ(o[0]) descriptor:rt_top(o[3], o[4], o[5], o[6], o[7], o[1]) scratchBuffer:rt_scratch scratchBufferOffset:rt_at];
                END_ACCEL_RUN
                break;
            }
            case K_RT_VIEW: {
                if (len != 8 || !o[0]) { ok = 0; break; }
                id<MTLComputePipelineState> vp = rt_view_pipeline();
                uint32_t vw = (uint32_t)o[3], vh = (uint32_t)(o[3] >> 32);
                id<MTLTexture> vt = vp && vw && vh && vw <= 2048 && vh <= 2048 ? rt_view_texture(vw, vh, &cb_retain) : nil;
                if (!vt) break;
                struct rt_view_args va = { as_float(o[4]), as_float(o[4] >> 32), as_float(o[5]), as_float(o[5] >> 32),
                                           as_float(o[6]), as_float(o[6] >> 32), vw, vh };
                GT_OWN(GT_VIEW)
                COMPUTE
                GT_OWNED(GT_VIEW)
                if (compute_dirty) [compute memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
                [compute setComputePipelineState:vp];
                RESET_COMPUTE_CACHE();
                [compute setTexture:vt atIndex:0];
                [compute setAccelerationStructure:OBJ(o[0]) atBufferIndex:0];
                [compute setBytes:&va length:sizeof va atIndex:1];
                [compute setBuffer:o[1] ? OBJ(o[1]) : rt_view_counts offset:o[1] ? o[2] : 0 atIndex:2];
                [compute dispatchThreadgroups:MTLSizeMake((vw + 7) / 8, (vh + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                [compute memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
                compute_dirty = 0;
                break;
            }
            case K_RT_DECODE: {
                if (len != 10 || o[0] > 4 || !o[1] || !o[3]) { ok = 0; break; }
                id<MTLComputePipelineState> dp = rt_decode_pipeline(o[0]);
                __unsafe_unretained id<MTLBuffer> dsrc = OBJ(o[1]), dout = OBJ(o[3]);
                // A pair of 16-bit triangles is 12 bytes of output, as is one vertex or one 32-bit triangle.
                u64 dthreads = (o[0] == 0 || o[0] == 2) ? (o[5] + 1) / 2 : o[5];
                if (!dp || !dthreads) break;
                id<MTLBuffer> rdiag = rt_diag_buffer();
                if (!rdiag) { ok = 0; break; }
                // The source is bound on 16 bytes and the rest is the kernel's bias.
                u64 dat = o[2] & ~15ull;
                if (o[2] >= dsrc.length || o[4] % 4 || o[4] + 12 * dthreads > dout.length || o[5] > 0xffffffffull) { ok = 0; break; }
                // A source that is no longer mapped is read as zeros: indices 0 0 0, positions at one point.
                u64 dlimit = (o[8] && o[1] == o[8]) ? 0 : (dsrc.length - dat) / 4;
                if (!dlimit) { u64 k = atomic_fetch_add(&rt_emptied, 1);
                    if (k < 20 || k % 1000 == 0) fprintf(stderr, "winmac_metal: a decode pass's title memory is no longer mapped: decoded as zeros (%llu so far)\n", k + 1); }
                struct rt_decode_args da = { (uint32_t)o[5], (uint32_t)o[6], (uint32_t)(o[2] & 15),
                                             (uint32_t)(dlimit > 0x3fffffffull ? 0x3fffffffull : dlimit), (uint32_t)o[7] };
                // WINMAC_METAL_ERROR_ENCODERS: a call's decode passes get an encoder of their own, noted.
                if (enc_notes && compute && !enc_is_decode) { END_COMPUTE }
                GT_OWN(GT_DECODE + o[0])
                COMPUTE
                GT_OWNED(GT_DECODE + o[0])
                static const char *const dnames[5] = { "indices", "positions", "plain16", "plain32", "float3" };
                if (enc_notes && !enc_is_decode) { ENC_NOTED(compute, 'D') enc_is_decode = 1; }
                if (enc_note && enc_is_decode) [enc_note appendFormat:@" [%s at %llu: %llu from %llu (bound at %llu, %llu words) of %lu%s, to %llu of %lu, argument %llu, most %llu]", dnames[o[0]], at, o[5], o[2], dat, dlimit, (unsigned long)dsrc.length, dlimit ? "" : " UNMAPPED", o[4], (unsigned long)dout.length, o[6], o[7]];
                int independent = rt_overlap && rt_independent(&rt_run, GT_DECODE + o[0], o[3],
                    o[4], o[4] + 12 * dthreads, o[1] == o[3]);
                if (!independent) {
                    if (compute_dirty) [compute memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
                    [compute setComputePipelineState:dp];
                    RESET_COMPUTE_CACHE();
                }
                [compute setBuffer:dsrc offset:dat atIndex:0];
                [compute setBuffer:dout offset:o[4] atIndex:1];
                [compute setBytes:&da length:sizeof da atIndex:2];
                [compute setBuffer:rdiag offset:0 atIndex:3];
                [compute dispatchThreadgroups:MTLSizeMake((dthreads + 63) / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
                // The builds that follow read what this wrote: they are in an encoder of their own, which waits
                // for this one's fence (ACCEL ends it). Another decode pass writes elsewhere and needs no barrier.
                compute_dirty = 1;
                break;
            }
            case K_RT_COPY: {
                if (len != 4 || !o[0] || !o[1] || o[0] == o[1]) { ok = 0; break; }
                ACCEL
                if (o[2]) [accel copyAndCompactAccelerationStructure:OBJ(o[1]) toAccelerationStructure:OBJ(o[0])];
                else [accel copyAccelerationStructure:OBJ(o[1]) toAccelerationStructure:OBJ(o[0])];
                END_ACCEL_RUN
                break;
            }
            case K_DRAIN: {
                // An indirect dispatch whose group count GPU passes just before it fill
                // in ran with a stale count in the same command buffer; what was encoded is committed here first.
                if (len != 2) { ok = 0; break; }
                id<MTLCommandBuffer> drain_prev = commands;
                FLUSH_PRE_MFX();
                if (o[0] && drain_prev != commands) [drain_prev waitUntilCompleted];
                break;
            }
            case K_RT_SIZE: {
                if (len != 4 || !o[0] || !o[1] || o[2] % 4 || o[2] + 4 > ((id<MTLBuffer>)OBJ(o[1])).length) { ok = 0; break; }
                ACCEL
                [accel writeCompactedAccelerationStructureSize:OBJ(o[0]) toBuffer:OBJ(o[1]) offset:o[2] sizeDataType:MTLDataTypeUInt];
                END_ACCEL_RUN
                break;
            }
            case K_RT_POSITIONS: {
                if (len != 7 + RT_GEOMETRY_WORDS || !o[0]) { ok = 0; break; }
                const u64 *g = o + 6;
                id<MTLComputePipelineState> pp = rt_positions_pipeline();
                u64 ptriangles = g[7];
                if (!pp || !ptriangles || !g[0] || !o[4]) break;
                __unsafe_unretained id<MTLBuffer> pvb = OBJ(g[0]), pib = (g[6] && g[4]) ? OBJ(g[4]) : nil, ppool = OBJ(o[0]);
                if (o[1] % 16 || o[2] % 4 || o[1] + o[2] + 36 * (o[3] + ptriangles) > ppool.length || g[1] >= pvb.length || (pib && g[5] >= pib.length)) { ok = 0; break; }
                // Title memory that is no longer mapped is read as zeros, as a decode pass reads it.
                int pgone = o[5] && (g[0] == o[5] || (pib && g[4] == o[5]));
                u64 pvat = g[1] & ~15ull, piat = g[5] & ~15ull;
                u64 pvlimit = pgone ? 0 : (pvb.length - pvat) / 4, pilimit = (pgone || !pib) ? 0 : (pib.length - piat) / 4;
                struct rt_positions_args pa = { (uint32_t)ptriangles, (uint32_t)o[3], (uint32_t)o[2], (uint32_t)g[3], (uint32_t)g[2], (uint32_t)o[4],
                    (uint32_t)(g[1] & 15), (uint32_t)(pvlimit > 0x3fffffffull ? 0x3fffffffull : pvlimit), g[6] == 0 ? 0u : (g[6] == 2 ? 4u : 2u),
                    (uint32_t)(g[5] & 15), (uint32_t)(pilimit > 0x3fffffffull ? 0x3fffffffull : pilimit), g[9] != 0 };
                GT_OWN(GT_POSITIONS)
                COMPUTE
                GT_OWNED(GT_POSITIONS)
                int independent = rt_overlap && rt_independent(&rt_run, GT_POSITIONS, o[0],
                    o[1] + o[2] + 36 * o[3], o[1] + o[2] + 36 * (o[3] + ptriangles),
                    g[0] == o[0] || g[4] == o[0] || g[9] == o[0]);
                if (!independent) {
                    if (compute_dirty) [compute memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
                    [compute setComputePipelineState:pp];
                    RESET_COMPUTE_CACHE();
                }
                id<MTLBuffer> rdiag = rt_diag_buffer();
                if (!rdiag) { ok = 0; break; }
                [compute setBuffer:pvb offset:pvat atIndex:0];
                [compute setBuffer:pib ? pib : pvb offset:pib ? piat : pvat atIndex:1];
                [compute setBuffer:g[9] ? OBJ(g[9]) : pvb offset:g[9] ? g[10] : pvat atIndex:2];
                [compute setBuffer:ppool offset:o[1] atIndex:3];
                [compute setBytes:&pa length:sizeof pa atIndex:4];
                [compute setBuffer:rdiag offset:0 atIndex:5];
                [compute dispatchThreadgroups:MTLSizeMake((ptriangles + 63) / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
                compute_dirty = 1;
                break;
            }
            case K_EXPAND_RECTS_INDIRECT: {
                if (len < 9 || !render) { ok = 0; break; }
                if (rect_scratch && rect_offs && rect_seen < rect_expands) {
                    u64 slot = o[0] & 0xffffffffu;
                    if (reuse_args && slot < 25) vertex_slots[slot] = NULL;
                    [render setVertexBuffer:rect_scratch offset:rect_offs[rect_seen++] atIndex:6 + slot];
                    rect_expanded_next = 1;
                }
                break;
            }
            default:
                ok = 0;
            }
            if (!ok) break;
            at += len;
        }
        END_COMPUTE
        END_BLIT
        END_RENDER
        END_ACCEL
        free(clamped_at);
        free(rect_offs);
#undef GT_OWN
#undef GT_OWNED
#undef ENC_LABEL
#undef ENC_NOTED
#undef END_ACCEL_RUN
#undef RT_SCRATCH
#undef ACCEL
#undef END_ACCEL
#undef RESET_COMPUTE_CACHE
#undef RESET_RENDER_CACHE
#undef END_COMPUTE
#undef END_BLIT
#undef END_RENDER
#undef COMPUTE
#undef BLIT
#undef FLUSH_PRE_MFX
        if (!ok) {
            fg_composite_target = nil;
            a->bad = at;
            if (rt_scratch_serial_slot) *rt_scratch_serial_slot = 0;
            pthread_mutex_unlock(&submit_lock);
            return 0;
        }
        os_unfair_lock_lock(&residency_lock);
        drain_pending_residency();
        if (residency_dirty) {
            u64 rc0 = ct_on() ? now_ns() : 0;
            u64 began = commit_begin();
            pace_residency(residency);
            if (keep_ms() || detach_on()) keep_resident();
            residency_dirty = 0;
            if (rc0) { atomic_fetch_add(&rs_ns[2], now_ns() - rc0); atomic_fetch_add(&rs_n[2], 1); }
            commit_took(began, "submit");
        }
        os_unfair_lock_unlock(&residency_lock);
        u64 serial = ++last_serial;
        if (scratch_slot >= 0) scratch_serial[scratch_slot] = serial;
        if (tlab_slot >= 0) tlab_serial[tlab_slot] = serial;
        if (rt_scratch_serial_slot) *rt_scratch_serial_slot = serial;
        [commands encodeSignalEvent:event value:serial];
        struct gt_rec *gt_copy = NULL;
        if (gt_sb && gt_n) { gt_copy = malloc(gt_n * sizeof *gt_copy); memcpy(gt_copy, gt_rec, gt_n * sizeof *gt_copy); }
        int gt_count = gt_n;
        double tl_commit = tl_on() ? tl_now() : 0;
        unsigned tl_nec = 0, tl_nd = 0, tl_ner = 0, tl_ndraw = 0;
        for (int q = 0; tl_commit > 0 && gt_copy && q < gt_count; q++) {
            if (gt_copy[q].kind == 0) { tl_nec++; tl_nd += gt_copy[q].calls; }
            else if (gt_copy[q].kind == 1) { tl_ner++; tl_ndraw += gt_copy[q].calls; }
        }
        static int cb_log = -1;
        if (cb_log < 0) cb_log = commit_lines_on() && getenv("WINMAC_METAL_COMMIT_LOG") != NULL;
        double cb_log_at = cb_log ? tl_now() : 0;
        [commands addCompletedHandler:^(id<MTLCommandBuffer> done) {
            atomic_fetch_sub(&cb_inflight, 1); atomic_store(&cb_last_done_ns, now_ns());
            // WINMAC_METAL_COMMIT_LOG=1: each submission's times (handed over, kernel start and end, GPU start and end,
            // this handler), in ms of the clock the commits' lines end with.
            if (cb_log_at > 0)
                fprintf(stderr, "winmac_metal: cb %llu %.2f %.2f %.2f %.2f %.2f %.2f\n", serial, cb_log_at * 1e3, done.kernelStartTime * 1e3,
                        done.kernelEndTime * 1e3, done.GPUStartTime * 1e3, done.GPUEndTime * 1e3, tl_now() * 1e3);
            // Keep pooled scratch and TLAB buffers alive until the GPU finishes.
            (void)scratch;
            (void)tlab;
            (void)rt_scratch;
            (void)cb_retain;
            if (gt_copy) {
                if (done.status == MTLCommandBufferStatusCompleted) gt_account(gt_sb, gt_copy, gt_count);
                free(gt_copy);
            }
            if (done.status == MTLCommandBufferStatusError && error_word) {
                atomic_fetch_add(error_word, 1);
                report_error(done, serial, enc_notes);
            }
            if (gpu_word && done.status == MTLCommandBufferStatusCompleted
                && done.GPUEndTime > done.GPUStartTime && (done.GPUEndTime - done.GPUStartTime) < 60.0)
                atomic_fetch_add(gpu_word, (u64)((done.GPUEndTime - done.GPUStartTime) * 1e9));
            if (tl_commit > 0 && done.GPUEndTime > done.GPUStartTime) {
                double hdl = tl_now();
                os_unfair_lock_lock(&tl_lock);
                tl_ring[tl_head++ % 64] = (struct tl_ev){ serial, tl_commit, done.GPUStartTime, done.GPUEndTime, hdl, tl_nec, tl_nd, tl_ner, tl_ndraw };
                if (tl_slow && tl_head >= 40 && hdl - tl_slow_at > 0.12) { fprintf(stderr, "winmac_metal: timeline SLOW FRAME (a present more than 45 ms after the one before)\n"); tl_dump(); tl_slow = 0; tl_last_dump = hdl; }
                else if (hdl - tl_last_dump > 60.0) { if (tl_last_dump > 0 && tl_head >= 40) tl_dump(); tl_last_dump = hdl; }
                os_unfair_lock_unlock(&tl_lock);
            }
            if (!completion_word) return;
            u64 seen = atomic_load(completion_word);
            while (seen < serial && !atomic_compare_exchange_weak(completion_word, &seen, serial)) {}
        }];
        atomic_fetch_add(&cb_inflight, 1); atomic_store(&cb_last_commit_ns, now_ns());
        commit_timed(commands);
        pthread_mutex_unlock(&submit_lock);
        a->serial = serial;
        a->ok = 1;
    }
    return 0;
}

// 8: waits until the GPU has finished serial `serial` or `timeout_ms` passed;
// `done` is the last serial finished.
static NTSTATUS wait_serial(void *p)
{
    struct wait_args *a = p;
    if (mtl4_cmd_active()) return wait_mtl4(a);
    @autoreleasepool {
        u64 t0 = now_ns();
        [event waitUntilSignaledValue:a->serial timeoutMS:a->timeout_ms];
        // The event is signalled when the GPU finishes the command buffer; the completion word the caller
        // checks is set by the buffer's completed handler, a little later. Returning before it is set made
        // the completion thread loop at full speed (millions of calls a second, one core busy), so wait for
        // the word, sleeping in between, within the same timeout.
        static int early = -1;
        if (early < 0) { const char *e = getenv("WINMAC_METAL_COMPLETION_EARLY"); early = !(e && strcmp(e, "0") == 0); }
        if (completion_word && early && event.signaledValue >= a->serial) {
            // The event is the last thing in the buffer, signalled once its commands have run: the work up to
            // the signalled serial is done, so the word can move now instead of when the completed handler
            // gets to run (it sets it too, never lower). Saves the handler's delay on every fence the title waits for.
            u64 sig = event.signaledValue, seen = atomic_load(completion_word);
            while (seen < sig && !atomic_compare_exchange_weak(completion_word, &seen, sig)) {}
        } else if (completion_word && getenv("WINMAC_METAL_COMPLETION_SPIN") == NULL) {
            u64 limit = t0 + a->timeout_ms * 1000000ull;
            while (atomic_load(completion_word) < a->serial && now_ns() < limit) usleep(30);
        }
        a->done = event.signaledValue;
    }
    return 0;
}
