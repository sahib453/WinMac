// Part of tools/macos/metal-bridge.sh's library, included there after the display entry's state (it uses
// `disp_epoch`, `disp_window`, `disp_look_main`, `disp_bars_main`): the display watch and
// the list of displays of entry 31's ops 1 and 2. Kept here because the script is at the repository's size limit.
#pragma once

// On the main thread, at each display change: counts it into `disp_epoch` (CoreGraphics' reconfiguration callback,
// AppKit's screen parameters, the Mac and its displays waking), re-reads the window's display and settles the menu
// bar and Dock for the new number of displays.
static void disp_changed_main(const char *why)
{
    atomic_fetch_add(&disp_epoch, 1);
    NSWindow *w = disp_window;
    if (w) disp_look_main(w);
    atomic_store(&refit_now, 1);
    if (disp_bars_wanted) disp_bars_main(1, w);
    static _Atomic u64 said;
    if (atomic_fetch_add(&said, 1) < 64)
        fprintf(stderr, "winmac_metal: display: displays changed (%s), %lu now\n", why, (unsigned long)NSScreen.screens.count);
}

static void disp_reconfigured(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *info)
{
    (void)display; (void)info;
    if (flags & kCGDisplayBeginConfigurationFlag) return;
    // Called on the main thread's run loop; one change sends one call per display, the epoch only has to move.
    atomic_fetch_add(&disp_epoch, 1);
}

static void disp_watch_main(void)
{
    if (atomic_exchange(&disp_watching, 1)) return;
    CGDisplayRegisterReconfigurationCallback(disp_reconfigured, NULL);
    NSOperationQueue *main = NSOperationQueue.mainQueue;
    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidChangeScreenParametersNotification object:nil
        queue:main usingBlock:^(__unused NSNotification *n) { disp_changed_main("screen parameters"); }];
    NSNotificationCenter *ws = NSWorkspace.sharedWorkspace.notificationCenter;
    [ws addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:main
        usingBlock:^(__unused NSNotification *n) { disp_changed_main("wake"); }];
    [ws addObserverForName:NSWorkspaceScreensDidWakeNotification object:nil queue:main
        usingBlock:^(__unused NSNotification *n) { disp_changed_main("displays awake"); }];
}

// Runs `block` on the main thread and waits: at once there, through winemac from a Wine thread, else not at all.
static int disp_on_main(dispatch_block_t block)
{
    if (NSThread.isMainThread) { block(); return 1; }
    struct macdrv_functions *m = dlsym(RTLD_DEFAULT, "macdrv_functions");
    if (!m || !m->on_main_thread) return 0;
    m->on_main_thread(block);
    return 1;
}

// A display's UUID as CoreFoundation writes it. ColorSync has the call; looked up so that no framework is added.
static void disp_uuid(CGDirectDisplayID id, char *out, size_t size)
{
    typedef CFUUIDRef (*UuidOf)(CGDirectDisplayID);
    static UuidOf uuid_of;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ uuid_of = (UuidOf)dlsym(RTLD_DEFAULT, "CGDisplayCreateUUIDFromDisplayID"); });
    out[0] = 0;
    CFUUIDRef uuid = uuid_of ? uuid_of(id) : NULL;
    if (uuid) {
        CFStringRef text = CFUUIDCreateString(NULL, uuid);
        if (text) {
            CFStringGetCString(text, out, (CFIndex)size, kCFStringEncodingUTF8);
            CFRelease(text);
        }
        CFRelease(uuid);
    }
    if (!out[0]) {
        // The same parts the UUID is made from: vendor, model and serial number, in the same 8-4-4-4-12 shape.
        snprintf(out, size, "%08X-%04X-%04X-0000-%012llX", CGDisplayVendorNumber(id), CGDisplayModelNumber(id) & 0xffff,
                 (CGDisplayModelNumber(id) >> 16) & 0xffff, (unsigned long long)CGDisplaySerialNumber(id));
    }
}

static void disp_list(struct window_display_args *a)
{
    CGDirectDisplayID ids[32];
    uint32_t n = 0;
    a->count = 0;
    if (CGGetActiveDisplayList(32, ids, &n) != kCGErrorSuccess) return;
    for (uint32_t i = 0; i < n && a->count < DISPLAY_SCREENS; i++) {
        CGDirectDisplayID id = ids[i];
        // A mirror shows another display's picture: list the display it mirrors only.
        if (CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay) continue;
        struct display_screen *d = &a->screens[a->count++];
        memset(d, 0, sizeof *d);
        CGRect b = CGDisplayBounds(id);
        d->display_id = id;
        d->builtin = CGDisplayIsBuiltin(id) != 0;
        d->main = CGDisplayIsMain(id) != 0;
        d->x = (u64)(uint32_t)(int32_t)lround(b.origin.x);
        d->y = (u64)(uint32_t)(int32_t)lround(b.origin.y);
        d->width = (u64)(uint32_t)(int32_t)lround(b.size.width);
        d->height = (u64)(uint32_t)(int32_t)lround(b.size.height);
        CGDisplayModeRef mode = CGDisplayCopyDisplayMode(id);
        if (mode) {
            double hz = CGDisplayModeGetRefreshRate(mode);
            size_t px = CGDisplayModeGetPixelWidth(mode);
            if (hz > 0) d->refresh_milli = (u64)lround(hz * 1000);
            if (px && b.size.width > 0) d->scale_milli = (u64)lround(1000.0 * (double)px / b.size.width);
            CGDisplayModeRelease(mode);
        }
        disp_uuid(id, d->uuid, sizeof d->uuid);
        snprintf(d->name, sizeof d->name, "%s", d->builtin ? "Built-in Display" : "External Display");
    }
    // AppKit's part: the names, the backing scale, the refresh range (a built-in display's mode says 0 Hz).
    disp_on_main(^{
        for (NSScreen *screen in NSScreen.screens) {
            NSNumber *number = screen.deviceDescription[@"NSScreenNumber"];
            if (!number) continue;
            for (u64 i = 0; i < a->count; i++) {
                struct display_screen *d = &a->screens[i];
                if (d->display_id != number.unsignedIntValue) continue;
                if (@available(macOS 10.15, *)) {
                    const char *name = screen.localizedName.UTF8String;
                    if (name && *name) snprintf(d->name, sizeof d->name, "%s", name);
                }
                d->scale_milli = (u64)lround(screen.backingScaleFactor * 1000);
                if (@available(macOS 12.0, *)) {
                    double fastest = screen.minimumRefreshInterval, slowest = screen.maximumRefreshInterval;
                    d->variable = fastest > 0 && slowest > fastest * 1.05;
                    if (!d->refresh_milli || d->variable)
                        d->refresh_milli = (u64)screen.maximumFramesPerSecond * 1000;
                }
            }
        }
    });
    for (u64 i = 0; i < a->count; i++)
        if (!a->screens[i].refresh_milli) a->screens[i].refresh_milli = 60000;
}
