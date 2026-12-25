#pragma once

// The submit thread reads the panel selected at the last window refit.
// Scope this trial to the built-in 120 Hz screen on Apple family 10.
static atomic_int fg_early_panel;
static void update_fg_panel(void)
{
    static int requested = -1;
    if (requested < 0) {
        const char *v = getenv("WINMAC_METALFX_FG_EARLY");
        requested = v && !strcmp(v, "1") && winmac_family(device) == 1010;
    }
    if (!requested) return;
    NSView *view = (__bridge NSView *)metal_view;
    NSScreen *screen = [view isKindOfClass:[NSView class]] ? view.window.screen : nil;
    NSNumber *number = screen.deviceDescription[@"NSScreenNumber"];
    int eligible = number && CGDisplayIsBuiltin(number.unsignedIntValue)
        && screen.maximumFramesPerSecond == 120 && layer.displaySyncEnabled;
    if (atomic_exchange(&fg_early_panel, eligible) != eligible)
        fprintf(stderr, "winmac_metal: early real frames %s (built-in 120 Hz panel)\n",
                eligible ? "eligible" : "off");
}
