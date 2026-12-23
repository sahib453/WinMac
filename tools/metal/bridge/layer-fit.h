// Window geometry and the presenter's snapshot, updated on the main thread.
#pragma once
#include "fg-presenter-logic.h"

static _Atomic int presenter_fixed_display;
static _Atomic u64 presenter_size;

static BOOL presenter_on(void)
{
    static dispatch_once_t once;
    static BOOL on;
    dispatch_once(&once, ^{
        const char *value = getenv("WINMAC_METALFX_FG_PRESENTER");
        on = value && !strcmp(value, "1");
    });
    return on;
}

// WINMAC_METAL_RETINA=1 (off unless set). The backing scale of the screen the layer's window
// is on (2 on Retina displays). winemac leaves the Metal layer at its default scale of 1, so on a 2x display the drawable
// had half the window's pixels in each direction and the system scaled the presented picture up a second time, which
// made it soft. On the main thread.
static CGFloat window_scale(void)
{
    static int retina = -1;
    if (retina < 0) {
        const char *v = getenv("WINMAC_METAL_RETINA");
        retina = v && *v && strcmp(v, "0");
    }
    if (!retina) return layer.contentsScale;
    NSView *view = (__bridge NSView *)metal_view;
    NSWindow *window = [view isKindOfClass:[NSView class]] ? view.window : nil;
    CGFloat scale = window ? window.backingScaleFactor : NSScreen.mainScreen.backingScaleFactor;
    return scale >= 1 ? scale : layer.contentsScale;
}

static CGSize hud_window_points;
static _Atomic u64 picture_size; // the game's picture as last presented, width << 32 | height
#if defined(__aarch64__)
static void sync_arm64_metal_view(void *mv_ptr);
#endif

// The layer's size in pixels from its bounds and its window's scale, on the main thread; set as its drawable size when
// it differs (the window was resized, or moved to a screen of another scale).
static CGSize fit_layer_main(void)
{
    // Frame interpolation holds two drawables at a time.
    if (mfx_fg_enabled && layer.maximumDrawableCount < 3)
        layer.maximumDrawableCount = 3;
#if defined(__aarch64__)
    sync_arm64_metal_view(metal_view);
#endif
    CGSize points = layer.bounds.size;
    hud_window_points = points;
    CGFloat scale = window_scale();
    if (layer.contentsScale != scale) layer.contentsScale = scale;
    CGSize pixels = CGSizeMake(points.width * scale, points.height * scale);
    // WINMAC_METAL_DRAWABLE=<W>x<H>: a probe that forces the drawable size (the window system scales it to the window), to
    // measure the cost of the present filters at the size of a bigger display.
    static int forced_w = -1, forced_h;
    if (forced_w < 0) { forced_w = 0; const char *e = getenv("WINMAC_METAL_DRAWABLE"); int w, h; if (e && sscanf(e, "%dx%d", &w, &h) == 2 && w > 0 && h > 0) { forced_w = w; forced_h = h; } }
    if (forced_w > 0) pixels = CGSizeMake(forced_w, forced_h);
    // WINMAC_METAL_DRAWABLE=game: no more pixels than the game's own picture, in the window's shape. A full-screen window
    // on a 4K display otherwise has 3840x2160 drawables for a 1920x1080 picture (#453).
    static int game = -1;
    if (game < 0) { const char *e = getenv("WINMAC_METAL_DRAWABLE"); game = e && !strcmp(e, "game"); }
    u64 shown = game ? atomic_load_explicit(&picture_size, memory_order_relaxed) : 0;
    if (shown && pixels.width >= 1 && pixels.height >= 1) {
        double k = fmax((double)(shown >> 32) / pixels.width, (double)(uint32_t)shown / pixels.height);
        if (k < 1) pixels = CGSizeMake(round(pixels.width * k), round(pixels.height * k));
    }
    if (pixels.width >= 1 && pixels.height >= 1 && !CGSizeEqualToSize(pixels, layer.drawableSize))
        layer.drawableSize = pixels;
    return layer.drawableSize;
}

static CGSize fit_layer(void)
{
    __block CGSize size;
    macdrv->on_main_thread(^{
        size = fit_layer_main();
        if (presenter_on()) {
            NSView *view = (__bridge NSView *)metal_view;
            NSScreen *screen = [view isKindOfClass:[NSView class]] ? view.window.screen : nil;
            int fixed = 0;
            if (@available(macOS 12.0, *))
                fixed = presenter_fixed(screen.minimumRefreshInterval, screen.maximumRefreshInterval);
            atomic_store(&presenter_size, (u64)(uint32_t)size.width << 32 | (uint32_t)size.height);
            atomic_store(&presenter_fixed_display, fixed && layer.displaySyncEnabled);
        }
    });
    return size;
}
