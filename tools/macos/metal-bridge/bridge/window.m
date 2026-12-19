// The window's layer: Wine's Mac driver table, the window's scale and fitting the layer to it.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// winemac's table for D3DMetal (winemac.drv/d3dmetal.c): its first ten
// entries. client_cocoa_view is at offset 24 of the window data.
struct macdrv_functions {
    void (*init_display_devices)(int);
    void *(*get_win_data)(void *hwnd);
    void (*release_win_data)(void *data);
    void *(*get_cocoa_window)(void *hwnd, int require_on_screen);
    void *(*create_metal_device)(void);
    void (*release_metal_device)(void *device);
    void *(*view_create_metal_view)(void *view, void *device);
    void *(*view_get_metal_layer)(void *metal_view);
    void (*view_release_metal_view)(void *metal_view);
    void (*on_main_thread)(dispatch_block_t block);
};
static struct macdrv_functions *macdrv;
static CAMetalLayer *layer;
static void *metal_view;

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

// The layer's size in pixels from its bounds and its window's scale, on the main thread; set as its drawable size when
// it differs (the window was resized, or moved to a screen of another scale).
static CGSize fit_layer(void)
{
    __block CGSize size;
    macdrv->on_main_thread(^{
        // Frame interpolation holds two drawables at a time.
        if (mfx_fg_enabled && layer.maximumDrawableCount < 3)
            layer.maximumDrawableCount = 3;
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
        if (pixels.width >= 1 && pixels.height >= 1 && !CGSizeEqualToSize(pixels, layer.drawableSize))
            layer.drawableSize = pixels;
        size = layer.drawableSize;
    });
    return size;
}
