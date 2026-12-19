// Entry 18: the layer's own panels.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// 18: the layer's own panels and what its settings menu changes while the title runs (crates/winmac-gpu/src/overlay.rs
// and live.rs; on the D3D12 path panels are copied into the back buffer instead). A panel is a picture the PE side drew on
// the processor, BGRA8, as large in the drawable's pixels as it is; each place has one, drawn last over every picture
// presented, the made frames too. Called on the presenting thread, ahead of the present.
//   op 0: the picture of place `slot` (`width` x `height`, rows `pitch` bytes apart at `pixels`), put at `place` (0 the
//         middle, 1 the top left corner, 2 the middle of the top), `inset` pixels in from the edges there.
//   op 1: place `slot` shows nothing.
//   op 2: option `slot` becomes `value`; `value` returns what it is now and `ok` whether this Mac has it.
//         0: MetalFX frame interpolation (0 off, 1 on, 2 as WINMAC_METALFX_FG says);
//         1: the frame-rate counter (0 off, 1 on, 2 as WINMAC_METAL_FPS_OVERLAY says);
//         2: the present filter (0 nearest, 1 linear, 2 MetalFX spatial, 3 as WINMAC_METAL_PRESENT_FILTER says);
//         3: frame interpolation's mended motion vectors and real camera (0 off, 1 on, 2 as WINMAC_METALFX_FG_CLEAN says).
#define PANELS 3
static id<MTLTexture> panel_tex[PANELS];
static u64 panel_place[PANELS], panel_inset[PANELS];
static int panels_shown;
// WINMAC_METAL_RT_VIEW: the map the structure view traces (K_RT_VIEW), drawn in the top left corner; nil until a view ran.
static id<MTLTexture> rt_view_tex;
struct panel_args { u64 op, slot, width, height, pitch, pixels, place, inset, value, ok; };
static NTSTATUS panel(void *p)
{
    struct panel_args *a = p;
    a->ok = 0;
    @autoreleasepool {
        if (a->op == 0 && a->slot < PANELS && device && a->width && a->height && a->pixels && a->pitch >= a->width * 4) {
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                         width:a->width height:a->height mipmapped:NO];
            d.usage = MTLTextureUsageShaderRead;
            d.storageMode = MTLStorageModeShared;
            // A new texture for a changed picture: a present still on its way keeps the one before.
            id<MTLTexture> t = [device newTextureWithDescriptor:d];
            if (!t) return 0;
            [t replaceRegion:MTLRegionMake2D(0, 0, a->width, a->height) mipmapLevel:0
                   withBytes:(const void *)(uintptr_t)a->pixels bytesPerRow:a->pitch];
            make_resident(t);
            if (!panel_tex[a->slot]) panels_shown++;
            panel_tex[a->slot] = t;
            panel_place[a->slot] = a->place;
            panel_inset[a->slot] = a->inset;
            a->ok = 1;
        } else if (a->op == 1 && a->slot < PANELS) {
            if (panel_tex[a->slot]) panels_shown--;
            panel_tex[a->slot] = nil;
            a->ok = 1;
        } else if (a->op == 2 && a->slot == 0) {
            mfx_fg_init();
            int want = a->value == 2 ? mfx_fg_env : a->value != 0;
            pthread_mutex_lock(&submit_lock);
            int was = mfx_fg_enabled;
            mfx_fg_enabled = want && mfx_fg_ok;
            if (was != mfx_fg_enabled) {
                // A history starts over; turned off, the snapshots of the frame in hand are not used.
                atomic_store_explicit(&fg_snap_valid, 0, memory_order_release);
                atomic_store_explicit(&fg_prev_ready, 0, memory_order_release);
                fg_need_reset = 1;
                fg_drop_projection();
                if (!mfx_fg_enabled) {
                    mtl4_fg_project_release();
                    fg_project_release();
                }
                fprintf(stderr, "winmac_metal: MetalFX frame interpolation %s (the settings)\n", mfx_fg_enabled ? "on" : "off");
            }
            pthread_mutex_unlock(&submit_lock);
            a->value = mfx_fg_enabled;
            a->ok = mfx_fg_ok;
        } else if (a->op == 2 && a->slot == 1) {
            fps_overlay_on = a->value == 2 ? fps_overlay_env() : a->value != 0;
            a->value = fps_overlay_on;
            a->ok = 1;
        } else if (a->op == 2 && a->slot == 2) {
            present_filter_mode = a->value >= 3 ? present_filter_env() : (int)a->value;
            a->value = present_filter_mode;
            a->ok = 1;
        } else if (a->op == 2 && a->slot == 3) {
            fg_clean_on = a->value >= 2 ? fg_clean_env() : a->value != 0;
            a->value = fg_clean_on;
            a->ok = 1;
        }
    }
    return 0;
}

// Draw panels over the picture using the counter's vertex program to position them.
static void draw_panels(id<MTLRenderCommandEncoder> encoder, MTLViewport viewport)
{
    if ((!panels_shown && !rt_view_tex) || !panel_pipeline) return;
    for (int i = 0; i <= PANELS; i++) {
        // After the panels, the structure view's map: top left, 16 pixels in.
        id<MTLTexture> t = i < PANELS ? panel_tex[i] : rt_view_tex;
        if (!t) continue;
        float tw = (float)viewport.width, th = (float)viewport.height, w = (float)t.width, h = (float)t.height;
        float inset = i < PANELS ? (float)panel_inset[i] : 16.0f;
        struct fps_hud_uniform u;
        memset(&u, 0, sizeof u);
        u64 place = i < PANELS ? panel_place[i] : 1;
        u.rect[0] = place == 1 ? inset : floorf((tw - w) * 0.5f);
        u.rect[1] = place == 0 ? floorf((th - h) * 0.5f) : inset;
        u.rect[2] = w;
        u.rect[3] = h;
        u.inv_target[0] = tw > 0.0f ? 1.0f / tw : 0.0f;
        u.inv_target[1] = th > 0.0f ? 1.0f / th : 0.0f;
        [encoder setRenderPipelineState:panel_pipeline];
        [encoder setVertexBytes:&u length:sizeof u atIndex:0];
        [encoder setFragmentTexture:t atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
    }
}
