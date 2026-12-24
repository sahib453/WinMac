// Fullscreen and display enumeration for the Wine bridge.
#pragma once
#include "display-bars.h"

// 31: the display mode (winmac-hle's display_mode.rs). Borderless fullscreen is the Win32 side's (a popup over the
// monitor, which winemac.drv treats as fullscreen); here, on the main thread and never waited for: `bars` 2 hides the
// menu bar and the Dock while WinMac is the active app (AppKit applies presentation options only then, and puts the
// system's back when another app is active or WinMac ends), 1 gives them back; `native` 2 enters AppKit's full screen,
// 1 leaves it. winemac.drv offers full screen (FullScreenPrimary) only to a resizable window with a title bar, which
// the stand-in is made. The answer is what the main thread saw last: whether it has seen the window, whether it is in
// full screen, in a transition, and offered full screen.
//
// `op` 1 lists the displays macOS has now, for winmac-hle's display_target.rs: CoreGraphics for the IDs,
// rectangles and modes (any thread), AppKit for the names, scales and refresh ranges (the main thread, through
// winemac's on_main_thread). It needs no layer and no device, so the window can be placed on its display before
// either exists. `op` 2 answers only `epoch`, the count of display changes seen (plugged in or out, rearranged, a
// new mode, a wake), and `window_display`.
struct display_screen { u64 display_id, builtin, main, x, y, width, height, scale_milli, refresh_milli, variable;
                        char uuid[40]; char name[64]; };
#define DISPLAY_SCREENS 8
struct window_display_args { u64 native, bars, seen, native_now, busy, capable, ok, op, epoch, count;
                      struct display_screen screens[DISPLAY_SCREENS]; };
_Static_assert(sizeof(struct display_screen) == 184 && sizeof(struct window_display_args) == 10 * 8 + 8 * 184, "window_display_args");
static _Atomic int disp_seen, disp_native, disp_capable, disp_observing, disp_watching;
static _Atomic u64 disp_busy_until, disp_epoch;
static _Atomic int refit_now;
static int disp_bars_set, disp_bars_wanted;
static NSApplicationPresentationOptions disp_bars_prev;
static __weak NSWindow *disp_window;

static void disp_look_main(NSWindow *w)
{
    atomic_store(&disp_capable, w && (w.collectionBehavior & NSWindowCollectionBehaviorFullScreenPrimary) != 0);
    atomic_store(&disp_native, w && (w.styleMask & NSWindowStyleMaskFullScreen) != 0);
    atomic_store(&disp_seen, w != nil);
    disp_window = w;
}

// WINMAC_DISPLAY_KEEP_OTHER_BARS=1 (on in play-main-mac.sh): display-bars.h.
static int keep_other_bars(void)
{
    static int on = -1;
    if (on < 0) { const char *v = getenv("WINMAC_DISPLAY_KEEP_OTHER_BARS"); on = v && !strcmp(v, "1"); }
    return on;
}
static void disp_bars_main(int hide, NSWindow *w);

// A transition counts as running until AppKit says it ended, or 4 s at most (a refused one sends no notification).
static void disp_busy_main(int on)
{
    atomic_store(&disp_busy_until, on ? now_ns() + 4000000000ull : 0);
}

static void disp_observe_main(NSWindow *w)
{
    if (!w || atomic_exchange(&disp_observing, 1)) return;
    __weak NSWindow *weak = w;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    NSOperationQueue *main = NSOperationQueue.mainQueue;
    void (^start)(NSNotification *) = ^(__unused NSNotification *n) { disp_busy_main(1); };
    void (^end)(NSNotification *) = ^(__unused NSNotification *n) {
        disp_busy_main(0);
        disp_look_main(weak);
        atomic_store(&refit_now, 1);
        fprintf(stderr, "winmac_metal: display: full screen %s\n", atomic_load(&disp_native) ? "entered" : "left");
    };
    void (^moved)(NSNotification *) = ^(__unused NSNotification *n) {
        disp_look_main(weak);
        atomic_store(&refit_now, 1);
    };
    [nc addObserverForName:NSWindowWillEnterFullScreenNotification object:w queue:main usingBlock:start];
    [nc addObserverForName:NSWindowWillExitFullScreenNotification object:w queue:main usingBlock:start];
    [nc addObserverForName:NSWindowDidEnterFullScreenNotification object:w queue:main usingBlock:end];
    [nc addObserverForName:NSWindowDidExitFullScreenNotification object:w queue:main usingBlock:end];
    [nc addObserverForName:NSWindowDidResizeNotification object:w queue:main usingBlock:moved];
    [nc addObserverForName:NSWindowDidChangeScreenNotification object:w queue:main usingBlock:moved];
    [nc addObserverForName:NSWindowDidChangeBackingPropertiesNotification object:w queue:main usingBlock:moved];
}

#include "display-watch.h"

static void disp_bars_main(int hide, NSWindow *w)
{
    NSApplicationPresentationOptions ours = NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar;
    disp_bars_wanted = hide;
    int native = w && (w.styleMask & NSWindowStyleMaskFullScreen);
    if (hide && !bars_hide_app_wide(1, (int)NSScreen.screens.count, native, keep_other_bars())) {
        // Several displays: the window's own level covers its display's menu bar and Dock (winemac.drv); the
        // others keep theirs. Give back what an earlier single-display state took.
        hide = 0;
        static int said;
        if (!native && !said++)
            fprintf(stderr, "winmac_metal: display: %lu displays: the menu bar and Dock stay on the other displays\n",
                    (unsigned long)NSScreen.screens.count);
    }
    @try {
        if (hide) {
            // AppKit's own full screen manages them; options set there can be refused with an exception.
            if (native) return;
            if (!disp_bars_set) disp_bars_prev = NSApp.presentationOptions;
            NSApplicationPresentationOptions keep = disp_bars_prev & ~(ours | NSApplicationPresentationAutoHideDock |
                NSApplicationPresentationAutoHideMenuBar | NSApplicationPresentationFullScreen);
            NSApp.presentationOptions = keep | ours;
            disp_bars_set = 1;
        } else if (disp_bars_set) {
            NSApp.presentationOptions = disp_bars_prev;
            disp_bars_set = 0;
        }
    } @catch (NSException *e) {
        fprintf(stderr, "winmac_metal: display: presentation options refused: %s\n", e.reason.UTF8String ?: "?");
    }
}

static NTSTATUS display(void *p)
{
    struct window_display_args *a = p;
    a->ok = 0;
    if (a->op == 1 || a->op == 2) {
        if (!atomic_load(&disp_watching)) dispatch_async(dispatch_get_main_queue(), ^{ disp_watch_main(); });
        if (a->op == 1) disp_list(a);
        a->epoch = atomic_load(&disp_epoch);
        a->ok = 1;
        return 0;
    }
    if (a->op || !layer || !metal_view) return 0;
    u64 native = a->native, bars = a->bars;
    if (native || bars || !atomic_load(&disp_seen)) dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            NSView *v = (__bridge NSView *)metal_view;
            NSWindow *w = [v isKindOfClass:[NSView class]] ? v.window : nil;
            disp_observe_main(w);
            disp_look_main(w);
            if (bars) disp_bars_main(bars == 2, w);
            if (native && w) {
                int want = native == 2, is = (w.styleMask & NSWindowStyleMaskFullScreen) != 0;
                int offered = (w.collectionBehavior & NSWindowCollectionBehaviorFullScreenPrimary) != 0;
                if (want != is && (!want || offered)) {
                    if (want) disp_bars_main(0, w);
                    disp_busy_main(1);
                    [w toggleFullScreen:nil];
                }
            }
            atomic_store(&refit_now, 1);
        }
    });
    a->seen = atomic_load(&disp_seen);
    a->native_now = atomic_load(&disp_native);
    a->busy = now_ns() < atomic_load(&disp_busy_until);
    a->capable = atomic_load(&disp_capable);
    a->epoch = atomic_load(&disp_epoch);
    a->ok = 1;
    return 0;
}
