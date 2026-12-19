// Where the picture goes in the drawable.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// Set 0 to restore the original stretch-to-fill presentation.
static BOOL picture_fit_enabled(void)
{
    const char *value = getenv("WINMAC_METAL_ASPECT_16_9");
    return !value || strcmp(value, "0") != 0;
}

// Fit the 16:9 picture to the drawable so this also works in Wine's borderless fullscreen.
static MTLViewport picture_viewport(NSUInteger width, NSUInteger height, BOOL fit)
{
    double w = width, h = height;
    if (fit && width * 9 > height * 16) w = fmax(1, floor(h * 16 / 9));
    if (fit && width * 9 < height * 16) h = fmax(1, floor(w * 9 / 16));
    return (MTLViewport){ floor((width - w) / 2), floor((height - h) / 2), w, h, 0, 1 };
}

static void set_picture_viewport(id<MTLRenderCommandEncoder> encoder, MTLViewport viewport)
{
    [encoder setViewport:viewport];
    // The fullscreen triangle extends outside its viewport before clipping.
    [encoder setScissorRect:(MTLScissorRect){ viewport.originX, viewport.originY, viewport.width, viewport.height }];
}
