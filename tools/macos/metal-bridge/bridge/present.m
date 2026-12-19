// Entry 3: presenting a picture, with the frame made before it when frame generation is on.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// `pipes_left` and `pipes_done`: the PE side's pipeline queue, for the counter's pipeline rows.
struct present_args { u64 frame, refit, texture, overlay, ok, width, height, cpu_ns, waited_ns, pipes_left, pipes_done; };
static BOOL fg_drawable_fallback(void)
{
    static dispatch_once_t once;
    static BOOL enabled;
    dispatch_once(&once, ^{
        const char *value = getenv("WINMAC_METALFX_FG_FALLBACK");
        enabled = value && !strcmp(value, "1");
    });
    return enabled;
}

static void mfx_prewarm(void);
static NTSTATUS present(void *p)
{
    if (tl_on()) { os_unfair_lock_lock(&tl_lock); double nowt = tl_now();
        if (tl_phead && nowt - tl_pres[(tl_phead - 1) % 32] > 0.045 && nowt - tl_slow_at > 6.0 && nowt - tl_last_dump > 2.0) { tl_slow = 1; tl_slow_at = nowt; }
        tl_pres[tl_phead++ % 32] = nowt; os_unfair_lock_unlock(&tl_lock); }
    struct present_args *a = p;
    atomic_store(&motion_window, a->frame + 1);
    atomic_store_explicit(&hud_pipes_left, a->pipes_left, memory_order_relaxed);
    atomic_store_explicit(&hud_pipes_done, a->pipes_done, memory_order_relaxed);
    @autoreleasepool {
        if (!layer) return 0;
        static dispatch_once_t prewarm_once;
        dispatch_once(&prewarm_once, ^{ discord_rpc_start(); mfx_prewarm(); });
        u64 start = now_ns();
        if (a->refit) fit_layer();
        u64 asked = now_ns();
        mfx_fg_init();
        int want_fg = (mfx_fg_enabled && mfx_fg_ok && a->texture
                       && (atomic_load_explicit(&fg_snap_valid, memory_order_acquire)
                           || atomic_load_explicit(&fg_pass_ready, memory_order_acquire))
                       && atomic_load_explicit(&fg_prev_ready, memory_order_acquire));
        u64 before_fg = pace_on() ? now_ns() : 0;
        id<CAMetalDrawable> drawable_interp = want_fg ? [layer nextDrawable] : nil;
        u64 before_real = before_fg && want_fg ? now_ns() : before_fg;
        id<CAMetalDrawable> drawable = [layer nextDrawable];
        a->waited_ns = now_ns() - asked;
        u64 real_ns = asked + a->waited_ns - before_real;
        if (!drawable && drawable_interp && fg_drawable_fallback()) {
            drawable = drawable_interp;
            drawable_interp = nil;
        }
        if (!drawable) {
            if (before_fg) pace_frame(a->frame, a->pipes_left, before_real-before_fg, real_ns, 0);
            if (fg_project_enabled || fg_ui_split_enabled || fg_pass_capture_enabled()) {
                pthread_mutex_lock(&submit_lock);
                if (fg_project_enabled) {
                    fg_drop_projection();
                    atomic_store_explicit(&fg_snap_valid, 0, memory_order_release);
                    atomic_store_explicit(&fg_prev_ready, 0, memory_order_release);
                    fg_need_reset = 1;
                } else if (fg_ui_split_enabled) {
                    fg_composite_target = nil;
                }
                if (fg_pass_capture_enabled()) fg_pass_reset_frame();
                pthread_mutex_unlock(&submit_lock);
            }
            drawable_interp = nil;
            a->cpu_ns = now_ns() - start;
            return 0;
        }
        id<MTLTexture> target = drawable.texture;
        BOOL fit = picture_fit_enabled();
        MTLViewport viewport = picture_viewport(target.width, target.height, fit);
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderPipelineState> pipeline = a->texture ? make_present_pipeline() : nil;
        if (!pipeline && (fps_overlay_enabled() || panels_shown)) make_present_pipeline();
        if (fit) {
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
        } else if (pipeline) {
            pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        } else {
            double f = (double)(a->frame % 240) / 240.0;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0.1 + 0.5 * f, 0.25, 0.6 - 0.5 * f, 1.0);
        }
        // Encoded and committed under the submit lock: Metal orders a fence's
        // waits and updates as they are encoded, so a command buffer must
        // be committed in the order its fence waits were encoded, or one
        // waits for an update committed after it and the queue stalls.
        pthread_mutex_lock(&submit_lock);
        if (mtl4_cmd_active() && mtl4_fx_enabled()
            && !replay_request(a->frame) && !frame_levels_on()) {
            if (present_mtl4_body(a, drawable, drawable_interp, target, fit, viewport,
                                  pipeline, start, before_fg, before_real, real_ns)) {
                return 0;
            }
        }
        id<MTLTexture> src = a->texture ? OBJ(a->texture) : nil;
        int filter = pipeline ? present_filter() : 0;
        id<MTLTexture> present_src = src;
        // The optional overlay is composited independently on both drawables
        // after interpolation. Only the game's final composite belongs in src.
        BOOL split = fg_composite_target && src && fg_curr_color
            && (fg_composite_target == src
                || ((fg_composite_target.parentTexture ?: fg_composite_target) == (src.parentTexture ?: src)
                    && fg_composite_target.width == src.width && fg_composite_target.height == src.height
                    && fg_composite_target.pixelFormat == src.pixelFormat));
        if (before_fg && want_fg && !(a->frame % 120))
            fprintf(stderr, "pace32 projection frame=%llu enabled=%d failed=%d captured=%d split=%d overlay=%d\n",
                    a->frame, (int)fg_project_enabled, (int)fg_project_failed, fg_composite_target != nil, (int)split, !!a->overlay);
        fg_composite_target = nil;
        int fg_seeded_this_frame = 0;
        BOOL replayGuard = NO;
        int fg_paced_real = 0;
        double fg_pace_dt = 0.0;
        id<MTLTexture> fg_seed_dst = nil;
        if (__builtin_expect(mfx_fg_enabled && mfx_fg_ok, 0)) {
            int has_snap = atomic_exchange_explicit(&fg_snap_valid, 0, memory_order_acq_rel);
            if (fg_pass_capture_enabled()) {
                if (!has_snap && src && pipeline) has_snap = fg_pass_capture_m3(src);
                fg_pass_reset_frame();
            }
            if (fg_history_from_pass != fg_snap_from_pass) {
                fg_need_reset = 1;
                fg_history_from_pass = fg_snap_from_pass;
            }
            NSUInteger snap_w = fg_snap_w, snap_h = fg_snap_h;
            fg_snap_w = 0;
            fg_snap_h = 0;
            if (has_snap && src && pipeline && fg_depth_r32f && fg_motion_snap) {
#if WINMAC_HAVE_MFX_FG
                if (@available(macOS 26.0, *)) {
                    NSUInteger in_w = snap_w, in_h = snap_h;
                    NSUInteger out_w = src.width, out_h = src.height;
                    id<MTLFXFrameInterpolator> fg = mfx_get_frame_interpolator(
                        src.pixelFormat, MTLPixelFormatR32Float, fg_motion_snap.pixelFormat,
                        split ? src.pixelFormat : MTLPixelFormatInvalid, src.pixelFormat,
                        in_w, in_h, out_w, out_h);
                    if (fg) fg_ui_color_extra_usage |= fg.colorTextureUsage;
                    // The native interpolator remains available if projection cannot encode.
                    if (split && (!fg || (src.usage & fg.uiTextureUsage) != fg.uiTextureUsage
                                  || (fg_curr_color.usage & fg.colorTextureUsage) != fg.colorTextureUsage
                                  || (fg_depth_r32f.usage & fg.depthTextureUsage) != fg.depthTextureUsage
                                  || (fg_motion_snap.usage & fg.motionTextureUsage) != fg.motionTextureUsage)) {
                        static dispatch_once_t m3_split_fb_once;
                        dispatch_once(&m3_split_fb_once, ^{
                            fprintf(stderr, "winmac_metal: FG UI split fallback (m3): fg=%d src_u=0x%lx/0x%lx cur_u=0x%lx/0x%lx\n",
                                    fg != nil, (unsigned long)src.usage, (unsigned long)(fg ? fg.uiTextureUsage : 0),
                                    (unsigned long)fg_curr_color.usage, (unsigned long)(fg ? fg.colorTextureUsage : 0));
                        });
                        split = NO;
                        fg = mfx_get_frame_interpolator(src.pixelFormat, MTLPixelFormatR32Float,
                            fg_motion_snap.pixelFormat, MTLPixelFormatInvalid, src.pixelFormat, in_w, in_h, out_w, out_h);
                        if (fg) fg_ui_color_extra_usage |= fg.colorTextureUsage;
                    }
                    if (fg
                        && (fg_depth_r32f.usage & fg.depthTextureUsage) == fg.depthTextureUsage
                        && (fg_motion_snap.usage & fg.motionTextureUsage) == fg.motionTextureUsage) {
                        MTLTextureUsage col_u = MTLTextureUsageShaderRead | fg.colorTextureUsage;
                        MTLTextureUsage out_u = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | fg.outputTextureUsage;
                        // A separate overlay plane already gives us the uncomposited scene.
                        // The normal history blit copies src into cur_c. Passing src as
                        // the comparison texture leaves all scene pixels eligible for
                        // projection. The overlay is drawn once on each drawable below.
                        BOOL separate = fg_project_enabled && !fg_project_failed && a->overlay && overlay_pipeline
                            && fg_project_size(in_w, in_h, out_w, out_h)
                            && fg_project_match(src, MTLPixelFormatRGBA8Unorm, out_w, out_h, MTLTextureUsageShaderRead);
                        BOOL project = fg_project_enabled && !fg_project_failed
                            && ((split && fg_project_size(in_w, in_h, out_w, out_h)
                                 && fg_project_match(src, MTLPixelFormatRGBA8Unorm, out_w, out_h, MTLTextureUsageShaderRead))
                                || separate);
                        if (project) out_u |= MTLTextureUsageShaderWrite;
                        BOOL cut = project && (fg_snap_reset || fg_snap_dt > 0.180f
                            || (fg_prev_time_ns && now_ns() - fg_prev_time_ns > 180000000ull));
                        int prev_matches = atomic_load_explicit(&fg_prev_ready, memory_order_acquire)
                            && fg_prev_split == split && !cut
                            && fg_prev_color != nil
                            && fg_prev_w == (u64)out_w && fg_prev_h == (u64)out_h
                            && fg_prev_fmt == (u64)src.pixelFormat
                            && (fg_prev_usage & (u64)col_u) == (u64)col_u;
                        fg_prev_split = split;
                        if (!prev_matches || !drawable_interp) {
                            fg_project_ready = fg_was_projected = NO;
                            id<MTLTexture> seed = mfx_ensure_private_tex(
                                &fg_prev_color, &fg_prev_w, &fg_prev_h, &fg_prev_fmt, &fg_prev_usage,
                                out_w, out_h, src.pixelFormat, col_u, nil);
                            if (seed) {
                                fg_seed_dst = seed;
                                fg_seeded_this_frame = 1;
                                atomic_store_explicit(&fg_prev_ready, 1, memory_order_release);
                                fg_need_reset = 1;
                                fg_prev_time_ns = now_ns();
                            } else {
                                atomic_store_explicit(&fg_prev_ready, 0, memory_order_release);
                                fg_need_reset = 1;
                            }
                            drawable_interp = nil;
                        } else {
                            u64 now_fg = now_ns();
                            double elapsed_s = (fg_prev_time_ns > 0 && now_fg > fg_prev_time_ns)
                                ? (double)(now_fg - fg_prev_time_ns) * 1e-9 : (1.0 / 30.0);
                            double prev_ema = fg_ema_dt > 0.0 ? fg_ema_dt : (1.0 / 30.0);
                            fg_prev_time_ns = now_fg;
                            if (elapsed_s > 0.25) {
                                fg_need_reset = 1;
                                fg_ema_dt = 1.0 / 30.0;
                            } else {
                                double clamped_e = elapsed_s < 0.008 ? 0.008 : (elapsed_s > 0.125 ? 0.125 : elapsed_s);
                                fg_ema_dt = 0.85 * fg_ema_dt + 0.15 * clamped_e;
                            }
                            int hitch_skip = fg_hitch_skip_on();
                            int skip_interp = hitch_skip && elapsed_s > prev_ema * 2.0 && elapsed_s > 0.080;
                            int bail_hold = hitch_skip && elapsed_s > prev_ema * 1.35 && elapsed_s > 0.050;
                            if (skip_interp) {
                                // Severe frame hitch: skip interpolation across a discontinuous
                                // gap, re-seed history from this frame, and present immediately.
                                fg_seed_dst = fg_prev_color;
                                fg_seeded_this_frame = 1;
                                fg_need_reset = 1;
                                drawable_interp = nil;
                            } else {
                            NSMutableArray *fg_retain = [NSMutableArray new];
                            id<MTLTexture> cur_c = mfx_ensure_private_tex(
                                &fg_curr_color, &fg_curr_w, &fg_curr_h, &fg_curr_fmt, &fg_curr_usage,
                                out_w, out_h, src.pixelFormat, col_u, fg_retain);
                            id<MTLTexture> out_c = mfx_ensure_private_tex(
                                &fg_interp_out, &fg_out_w, &fg_out_h, &fg_out_fmt, &fg_out_usage,
                                out_w, out_h, src.pixelFormat, out_u, fg_retain);
                            if (cur_c && out_c) {
                                os_unfair_lock_lock(&residency_lock);
                                drain_pending_residency();
                                if (residency_dirty) { pace_residency(residency); if (keep_ms() || detach_on()) keep_resident(); residency_dirty = 0; }
                                os_unfair_lock_unlock(&residency_lock);

                                int clean = fg_clean();
                                float dt = (clean && fg_snap_dt > 0.0f && isfinite(fg_snap_dt)) ? fg_snap_dt : (float)elapsed_s;
                                if (dt < 0.004f) dt = 0.004f;
                                if (dt > 0.25f) dt = 0.25f;
                                double half_dt = fg_ema_dt * 0.35;
                                if (half_dt < 0.004) half_dt = 0.004;
                                if (half_dt > 0.014) half_dt = 0.014;

                                // MTLFXFrameInterpolator expects motionVectorScale in inputWidth x inputHeight
                                // pixel units and internally scales to outputWidth x outputHeight.
                                float mv_sx = fg_mv_scale_custom ? fg_mv_sx : fg_snap_mv_sx;
                                float mv_sy = fg_mv_scale_custom ? fg_mv_sy : fg_snap_mv_sy;
                                float near_p = (clean && isfinite(fg_snap_near) && fg_snap_near > 0.0f) ? fg_snap_near : 0.1f;
                                float far_p = (clean && isfinite(fg_snap_far) && fg_snap_far > near_p) ? fg_snap_far : 1000.0f;
                                float fov_d = (clean && isfinite(fg_snap_fov) && fg_snap_fov > 0.0f && fg_snap_fov < 180.0f) ? fg_snap_fov : 60.0f;

                                id<MTLCommandBuffer> cb_interp = [queue commandBuffer];
                                mtl4_sync_to_m3(cb_interp);
                                if (!split) {
                                    id<MTLBlitCommandEncoder> fg_blit = [cb_interp blitCommandEncoder];
                                    [fg_blit waitForFence:fence];
                                    [fg_blit copyFromTexture:src sourceSlice:0 sourceLevel:0
                                                sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(out_w, out_h, 1)
                                                   toTexture:cur_c destinationSlice:0 destinationLevel:0
                                           destinationOrigin:MTLOriginMake(0, 0, 0)];
                                    [fg_blit updateFence:fence];
                                    [fg_blit endEncoding];
                                }
                                BOOL reset_fg = fg_need_reset || fg_snap_reset;
                                BOOL risky = project && (reset_fg || atomic_load(&fg_motion_hold));
                                if (project) {
                                    static int last_risk = -1;
                                    static unsigned notices;
                                    if (risky != last_risk && notices < 24) {
                                        fprintf(stderr, "winmac_metal: motion guard frame=%llu %s\n", a->frame,
                                                risky ? "MetalFX (motion or reset)" : "projection eligible");
                                        ++notices;
                                    }
                                    last_risk = risky;
                                }
                                BOOL projected = project && !risky && fg_project_encode(cb_interp, fence, cur_c, fg_prev_color,
                                    src, out_c, fg_depth_r32f, fg_motion_snap, mv_sx, mv_sy, fov_d,
                                    fg_snap_depth_rev != 0, reset_fg);
                                if (!projected) {
                                    fg_project_ready = NO;
                                    fg.colorTexture = cur_c;
                                    fg.prevColorTexture = fg_prev_color;
                                    fg.depthTexture = fg_depth_r32f;
                                    fg.motionTexture = fg_motion_snap;
                                    fg.uiTexture = split ? src : nil;
                                    fg.uiTextureComposited = split;
                                    fg.outputTexture = out_c;
                                    fg.motionVectorScaleX = mv_sx;
                                    fg.motionVectorScaleY = mv_sy;
                                    // `src` at present() has already been de-jittered by K_TEMPORAL_UPSCALE
                                    // (MTLFXTemporalScaler), so pass 0 jitter to MTLFXFrameInterpolator.
                                    fg.jitterOffsetX = 0.0f;
                                    fg.jitterOffsetY = 0.0f;
                                    fg.deltaTime = dt;
                                    fg.nearPlane = near_p;
                                    fg.farPlane = far_p;
                                    fg.fieldOfView = fov_d;
                                    fg.aspectRatio = (float)out_w / (float)out_h;
                                    fg.shouldResetHistory = reset_fg || fg_was_projected;
                                    fg.depthReversed = fg_snap_depth_rev ? YES : NO;
                                    fg.fence = fence;
                                    [fg encodeToCommandBuffer:cb_interp];
                                    fg.colorTexture = nil;
                                    fg.prevColorTexture = nil;
                                    fg.depthTexture = nil;
                                    fg.motionTexture = nil;
                                    fg.uiTexture = nil;
                                    fg.outputTexture = nil;
                                } else if (!fg_was_projected) {
                                    static dispatch_once_t notice;
                                    dispatch_once(&notice, ^{
                                        fprintf(stderr, "winmac_metal: projected interpolation active (%lux%lu to %lux%lu)\n",
                                            (unsigned long)in_w, (unsigned long)in_h,
                                            (unsigned long)out_w, (unsigned long)out_h);
                                    });
                                }
                                fg_was_projected = projected;
                                fg_need_reset = 0;

                                u64 fg_seq = ++fg_interp_count;
                                if (fg_seq == 1) {
                                    fprintf(stderr,
                                            "winmac_metal: %s Frame Generation active (world=%lux%lu fmt=%lu, mv/depth=%lux%lu, mv_scale=%.2f,%.2f, near=%.3f far=%.1f fov=%.1f dt=%.4f, ui_split=%d, drawable=%lux%lu)\n",
                                            projected ? "Projected" : "MetalFX",
                                            (unsigned long)out_w, (unsigned long)out_h, (unsigned long)src.pixelFormat,
                                            (unsigned long)in_w, (unsigned long)in_h, mv_sx, mv_sy,
                                            near_p, far_p, fov_d, dt, (int)split,
                                            (unsigned long)drawable_interp.texture.width, (unsigned long)drawable_interp.texture.height);
                                }
                                if (split && !projected) {
                                    static dispatch_once_t m3_ui_split_once;
                                    dispatch_once(&m3_ui_split_once, ^{
                                        fprintf(stderr, "winmac_metal: FG single-plane UI split active (m3, %lux%lu fmt=%lu)\n",
                                                (unsigned long)out_w, (unsigned long)out_h, (unsigned long)src.pixelFormat);
                                    });
                                }

                                id<MTLTexture> itarget = drawable_interp.texture;
                                MTLRenderPassDescriptor *ipass = [MTLRenderPassDescriptor renderPassDescriptor];
                                ipass.colorAttachments[0].texture = itarget;
                                ipass.colorAttachments[0].storeAction = MTLStoreActionStore;
                                ipass.colorAttachments[0].loadAction = fit ? MTLLoadActionClear : MTLLoadActionDontCare;
                                if (fit) ipass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
                                MTLViewport iviewport = picture_viewport(itarget.width, itarget.height, fit);
                                // The made frame goes through the spatial scaler as the real one does below
                                // (WINMAC_METAL_PRESENT_FILTER=metalfx). Drawn nearest, every other frame was
                                // scaled another way than the real ones.
                                id<MTLTexture> iscaled = filter == 2
                                    ? fx_prepare(out_c, itarget.pixelFormat, iviewport.width, iviewport.height) : nil;
                                if (iscaled) {
                                    id<MTLBlitCommandEncoder> iblit = [cb_interp blitCommandEncoder];
                                    [iblit waitForFence:fence];
                                    [iblit copyFromTexture:out_c toTexture:fx_in];
                                    [iblit endEncoding];
                                    fx_scaler.colorTexture = fx_in;
                                    fx_scaler.outputTexture = fx_out;
                                    fx_scaler.inputContentWidth = fx_iw; fx_scaler.inputContentHeight = fx_ih;
                                    [fx_scaler encodeToCommandBuffer:cb_interp];
                                }
                                id<MTLRenderCommandEncoder> ienc = [cb_interp renderCommandEncoderWithDescriptor:ipass];
                                if (fit) set_picture_viewport(ienc, iviewport);
                                [ienc waitForFence:fence beforeStages:MTLRenderStageFragment];
                                // The guard compares scene colours. Applying it over the
                                // final composite can erase UI pixels that both scenes lack.
                                if (fg_guard_pipeline && !reset_fg && !split) {
                                    BOOL edge = fg_edge_pipeline && risky && !projected;
                                    replayGuard = !iscaled && !edge;
                                    uint32_t linear = filter == 1;
                                    [ienc setRenderPipelineState:edge ? fg_edge_pipeline : fg_guard_pipeline];
                                    if (edge) {
                                        float params[4] = {mv_sx, mv_sy, fg_snap_depth_rev, 0};
                                        [ienc setFragmentTexture:fg_motion_snap atIndex:3];
                                        [ienc setFragmentTexture:fg_depth_r32f atIndex:4];
                                        [ienc setFragmentBytes:params length:sizeof(params) atIndex:1];
                                        static dispatch_once_t notice;
                                        dispatch_once(&notice, ^{
                                            fprintf(stderr, "winmac_metal: FG motion edge guard active\n");
                                        });
                                    }
                                    [ienc setFragmentTexture:fg_prev_color atIndex:1];
                                    [ienc setFragmentTexture:cur_c atIndex:2];
                                    [ienc setFragmentBytes:&linear length:sizeof(linear) atIndex:0];
                                } else {
                                    [ienc setRenderPipelineState:(filter == 1 && present_linear_pipeline) ? present_linear_pipeline : pipeline];
                                }
                                [ienc setFragmentTexture:iscaled ?: out_c atIndex:0];
                                [ienc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                                if (a->overlay && overlay_pipeline) {
                                    [ienc setRenderPipelineState:overlay_pipeline];
                                    [ienc setFragmentTexture:OBJ(a->overlay) atIndex:0];
                                    [ienc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                                }
                                // The frame-rate overlay as the last real frame had it (its samples are the real frames').
                                if (fps_overlay_enabled() && fps_hud_pipeline && fg_hud_saved) {
                                    fit_fps_hud(&fg_hud_last, itarget.width, itarget.height, iviewport.width, iviewport.height);
                                    [ienc setRenderPipelineState:fps_hud_pipeline];
                                    [ienc setVertexBytes:&fg_hud_last length:sizeof(fg_hud_last) atIndex:0];
                                    [ienc setFragmentBytes:&fg_hud_last length:sizeof(fg_hud_last) atIndex:0];
                                    [ienc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
                                }
                                draw_panels(ienc, iviewport);
                                [ienc updateFence:fence afterStages:MTLRenderStageFragment];
                                [ienc endEncoding];

                                [fg_retain addObject:fg];
                                u64 pace_id = before_fg ? a->frame : 0;
                                [cb_interp addCompletedHandler:^(id<MTLCommandBuffer> done) {
                                    (void)fg_retain;
                                    if (done.status == MTLCommandBufferStatusError) {
                                        if (error_word) atomic_fetch_add(error_word, 1);
                                        static _Atomic u64 fgsaid;
                                        if (atomic_fetch_add(&fgsaid, 1) < 4)
                                            fprintf(stderr, "winmac_metal: fg interp command buffer failed: code %ld, %s\n",
                                                    (long)done.error.code, done.error.localizedDescription.UTF8String ?: "?");
                                    } else if (gpu_word && done.status == MTLCommandBufferStatusCompleted
                                               && done.GPUEndTime > done.GPUStartTime && (done.GPUEndTime - done.GPUStartTime) < 60.0) {
                                        u64 cb_ns = (u64)((done.GPUEndTime - done.GPUStartTime) * 1e9);
                                        if (pace_id) fprintf(stderr, "pace32 interp frame=%llu projected=%d gpu_ns=%llu\n",
                                                             pace_id, (int)projected, cb_ns);
                                        atomic_fetch_add(gpu_word, cb_ns);
                                    }
                                }];
                                if (!bail_hold && spacing_enabled()) {
                                    int was_slow = spacing_slow;
                                    spacing_slow = spacing_active(was_slow && !reset_fg, fg_ema_dt);
                                    if (spacing_slow)
                                        half_dt = spacing_pair(drawable_interp, drawable, a->frame, fg_ema_dt,
                                                               reset_fg || !was_slow);
                                }
                                if (before_fg) pace_display(drawable_interp, a->frame, 1);
                                [cb_interp presentDrawable:drawable_interp];
                                commit_timed(cb_interp);
                                fg_note_shown();

                                // Swap fg_prev_color <-> fg_curr_color for O(1) history handoff
                                // and keep the original composite for the paced real frame.
                                present_src = split ? src : cur_c;
                                id<MTLTexture> tmp_t = fg_prev_color; fg_prev_color = fg_curr_color; fg_curr_color = tmp_t;
                                u64 tmp_u;
                                tmp_u = fg_prev_w; fg_prev_w = fg_curr_w; fg_curr_w = tmp_u;
                                tmp_u = fg_prev_h; fg_prev_h = fg_curr_h; fg_curr_h = tmp_u;
                                tmp_u = fg_prev_fmt; fg_prev_fmt = fg_curr_fmt; fg_curr_fmt = tmp_u;
                                tmp_u = fg_prev_usage; fg_prev_usage = fg_curr_usage; fg_curr_usage = tmp_u;

                                if (bail_hold) {
                                    fg_paced_real = 0;
                                    fg_pace_dt = 0.0;
                                } else {
                                    fg_paced_real = 1;
                                    fg_pace_dt = half_dt;
                                }
                                drawable_interp = nil;
                            } else {
                                fg_idle(6, "no texture for the frames it works on");
                                drawable_interp = nil;
                            }
                            }
                        }
                    } else {
                        fg_idle(7, fg ? "the snapshot textures lack a usage the interpolator needs"
                                      : "the interpolator was not made for these sizes (see the creation failed line)");
                        drawable_interp = nil;
                    }
                } else {
                    drawable_interp = nil;
                }
#else
                (void)snap_w; (void)snap_h;
                drawable_interp = nil;
#endif
            } else {
                // Frames without a temporal depth/MV snapshot (e.g. menus): reset history.
                atomic_store_explicit(&fg_prev_ready, 0, memory_order_release);
                fg_need_reset = 1;
                drawable_interp = nil;
                // A minute of pictures and never a snapshot: the world is not upscaled by MetalFX temporal.
                static u64 fg_bare;
                if (src && !fg_interp_count && ++fg_bare == 1800)
                    fg_idle(8, "1800 pictures shown and no MetalFX temporal upscale among them (frame generation "
                               "needs the temporal upscaler: upscaler = temporal in settings.ini, WINMAC_FIDELITYFX_METALFX=temporal)");
            }
        }
        if (fg_project_enabled && !fg_seeded_this_frame && !fg_paced_real) {
            fg_drop_projection();
            atomic_store_explicit(&fg_prev_ready, 0, memory_order_release);
            fg_need_reset = 1;
        }
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        mtl4_sync_to_m3(commands);
        // The first frame of a history: the presented picture is kept as the frame before the next.
        if (__builtin_expect(fg_seeded_this_frame && fg_seed_dst != nil && present_src != nil, 0)) {
            os_unfair_lock_lock(&residency_lock);
            drain_pending_residency();
            if (residency_dirty) { pace_residency(residency); if (keep_ms() || detach_on()) keep_resident(); residency_dirty = 0; }
            os_unfair_lock_unlock(&residency_lock);
            id<MTLBlitCommandEncoder> sblit = [commands blitCommandEncoder];
            [sblit waitForFence:fence];
            [sblit copyFromTexture:(split ? fg_curr_color : present_src) sourceSlice:0 sourceLevel:0
                      sourceOrigin:MTLOriginMake(0, 0, 0)
                        sourceSize:MTLSizeMake(present_src.width, present_src.height, 1)
                         toTexture:fg_seed_dst destinationSlice:0 destinationLevel:0
                 destinationOrigin:MTLOriginMake(0, 0, 0)];
            [sblit updateFence:fence];
            [sblit endEncoding];
        }
        id<MTLTexture> plane = pipeline ? present_src : nil;
        id<MTLTexture> scaled = (filter == 2 && plane) ? fx_prepare(plane, target.pixelFormat, viewport.width, viewport.height) : nil;
#ifdef WINMAC_HAVE_FSR4
        // Counts presents: an upscale that does not follow the last one by one present starts FSR 4's history again.
        if (fsr4_requested() && atomic_fetch_add(&fsr4_presents, 1) == 1799 && !atomic_load(&fsr4_encoded))
            fprintf(stderr, "winmac_metal: FSR 4 requested but no neural frame encoded in 1800 presents; check the temporal input path\n");
#endif
        if (scaled) {
            id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
            [blit waitForFence:fence];
            [blit copyFromTexture:plane toTexture:fx_in];
            [blit endEncoding];
            fx_scaler.colorTexture = fx_in;
            fx_scaler.outputTexture = fx_out;
            fx_scaler.inputContentWidth = fx_iw; fx_scaler.inputContentHeight = fx_ih;
            [fx_scaler encodeToCommandBuffer:commands];
        }
        id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
        if (fit) set_picture_viewport(encoder, viewport);
        // After every encoder submitted before it, and before the next frame
        // overwrites the presented texture (all untracked).
        [encoder waitForFence:fence beforeStages:MTLRenderStageFragment];
        if (pipeline) {
            [encoder setRenderPipelineState:(filter == 1 && present_linear_pipeline && !scaled) ? present_linear_pipeline : pipeline];
            [encoder setFragmentTexture:scaled ?: plane atIndex:0];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            if (a->overlay && overlay_pipeline) {
                [encoder setRenderPipelineState:overlay_pipeline];
                [encoder setFragmentTexture:OBJ(a->overlay) atIndex:0];
                [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            }
        }
        if (fps_overlay_enabled() && fps_hud_pipeline) {
            struct fps_hud_uniform hud;
            fill_fps_hud(&hud, mfx_fg_enabled && mfx_fg_ok);
            fit_fps_hud(&hud, target.width, target.height, viewport.width, viewport.height);
            fg_hud_last = hud; fg_hud_saved = 1;
            [encoder setRenderPipelineState:fps_hud_pipeline];
            [encoder setVertexBytes:&hud length:sizeof(hud) atIndex:0];
            [encoder setFragmentBytes:&hud length:sizeof(hud) atIndex:0];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
        }
        draw_panels(encoder, viewport);
        [encoder updateFence:fence afterStages:MTLRenderStageFragment];
        [encoder endEncoding];
        if (replay_request(a->frame)) {
            const char *folder = getenv("WINMAC_FRAME_DIR");
            NSString *path = folder && *folder ? [NSString stringWithFormat:@"%s/frame-%llu.wmf1", folder, a->frame] : nil;
            BOOL linear = filter == 1 && present_linear_pipeline && !scaled;
            id<MTLTexture> current = scaled ?: plane;
            NSMutableDictionary *inputs = [NSMutableDictionary dictionary];
            if (current) inputs[@"current"] = current;
            if (replayGuard && !scaled) {
                inputs[@"middle"] = fg_interp_out;
                inputs[@"previous"] = fg_curr_color;
                inputs[@"depth"] = fg_depth_r32f;
                inputs[@"motion"] = fg_motion_snap;
            }
            if (!current || !replay_capture(path, a->frame, commands, inputs, target.width, target.height,
                    linear, fit, linear ? present_linear_pipeline : pipeline,
                    replayGuard && !scaled ? fg_guard_pipeline : nil, fence, NO))
                fprintf(stderr, "frame capture unavailable: check output directory, existing frame, plane and texture formats\n");
        }
        int lv_frame = frame_levels_on() && pipeline && plane;
        if (lv_frame) frame_levels(commands, plane);
        [commands addCompletedHandler:^(id<MTLCommandBuffer> done) {
            if (done.status == MTLCommandBufferStatusError) {
                static _Atomic u64 psaid;
                if (atomic_fetch_add(&psaid, 1) < 4)
                    fprintf(stderr, "winmac_metal: present command buffer failed: code %ld, %s\n",
                            (long)done.error.code, done.error.localizedDescription.UTF8String ?: "?");
            }
        }];
        // With a frame made in between, the real one follows it by half a frame's time.
        if (!fg_paced_real && spacing_slow) {
            spacing_slow = 0;
            os_unfair_lock_lock(&spacing_lock);
            spacing_delay(&spacing, 0, 1);
            os_unfair_lock_unlock(&spacing_lock);
        }
        if (before_fg) pace_display(drawable, a->frame, 0);
        if (fg_paced_real) [commands presentDrawable:drawable afterMinimumDuration:fg_pace_dt];
        else [commands presentDrawable:drawable];
        mtl4_sync_from_m3(commands);
        commit_timed(commands);
        if (lv_frame) cap_present(lv_next - 1);
        pthread_mutex_unlock(&submit_lock);
        a->width = target.width;
        a->height = target.height;
        a->cpu_ns = now_ns() - start;
        a->ok = 1;
        if (before_fg) pace_frame(a->frame, a->pipes_left, before_real-before_fg, real_ns, 1);
    }
    return 0;
}
