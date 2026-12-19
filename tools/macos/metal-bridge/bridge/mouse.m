// Mouse look, trackpad pressure and the entry the PE side polls them with.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// Mouse look through AppKit (`WINMAC_MOUSE_PAD`, on unless 0): clicking inside the game window hides the cursor and
// frees it from the pointer
// (CGAssociateMouseAndMouseCursorPosition), so event.deltaX/deltaY give relative motion with no screen edge; F6,
// Option+Esc or the window losing the focus give it back. Plain Esc goes to the title (its pause menu). Buttons while
// captured: bit 0 left, bit 1 right, bit 2 middle (entry 23 hands them out).
//
// `WINMAC_TRACKPAD_PRESSURE=1` (original Mac work): the Force Touch trackpad's click pressure as well. AppKit sends
// NSEventTypePressure events between a click's mouse down and up on a Force Touch trackpad, with `pressure` 0..1 and
// `stage` (1 the click, 2 the force click); a plain mouse sends none. The monitor keeps the last pressure and stage of
// the click held and whether this click had any. `WINMAC_TRACKPAD_BEHAVIOR` picks the views' pressure configuration:
// `generic` (the default: one stage, no force-click step, pressure across the whole range), `default` (the system's:
// stage 2 at the force click, with its haptic step), `accelerator`.
static os_unfair_lock mouse_lock = OS_UNFAIR_LOCK_INIT;
static double mouse_dx, mouse_dy, mouse_scroll_y;
static uint32_t mouse_held, mouse_pressed;
static int mouse_captured, mouse_cursor_hidden, mouse_monitor_installed;
static __weak NSWindow *mouse_window;
// The click held now: its last pressure (0..1), stage, and whether a pressure event came since its mouse down.
// `press_capable`: the click's mouse down came from a pressure device (its associatedEventsMask has
// NSEventMaskPressure; a plain mouse's has not).
static double press_pressure;
static int press_stage, press_seen, press_capable;
static u64 press_downs;
static u64 press_events;

static int env_off(const char *name)
{
    const char *v = getenv(name);
    return v && (!strcmp(v, "0") || !strcmp(v, "off") || !strcmp(v, "false"));
}

static int mouse_pad_enabled(void)
{
    static int on = -1;
    if (on < 0) on = !env_off("WINMAC_MOUSE_PAD");
    return on;
}

static int trackpad_pressure_enabled(void)
{
    static int on = -1;
    if (on < 0) {
        const char *v = getenv("WINMAC_TRACKPAD_PRESSURE");
        on = v && *v && !env_off("WINMAC_TRACKPAD_PRESSURE");
    }
    return on;
}

static NSPressureConfiguration *pressure_config(void)
{
    static NSPressureConfiguration *config;
    if (!config) {
        const char *b = getenv("WINMAC_TRACKPAD_BEHAVIOR");
        NSPressureBehavior behavior = NSPressureBehaviorPrimaryGeneric;
        if (b && !strcmp(b, "default")) behavior = NSPressureBehaviorPrimaryDefault;
        else if (b && !strcmp(b, "accelerator")) behavior = NSPressureBehaviorPrimaryAccelerator;
        else if (b && !strcmp(b, "click")) behavior = NSPressureBehaviorPrimaryClick;
        config = [[NSPressureConfiguration alloc] initWithPressureBehavior:behavior];
        fprintf(stderr, "winmac_metal: trackpad pressure on (WINMAC_TRACKPAD_PRESSURE=1), behavior %s\n", b && *b ? b : "generic");
    }
    return config;
}

// On the main thread: the pressure configuration on every view of the window, so whichever takes the click has it.
static void set_pressure_config_main(NSView *view)
{
    if (!view) return;
    view.pressureConfiguration = pressure_config();
    for (NSView *sub in view.subviews) set_pressure_config_main(sub);
}

static void set_mouse_captured_main(int on)
{
    if (on && !mouse_captured) {
        mouse_captured = 1;
        CGAssociateMouseAndMouseCursorPosition(false);
        if (!mouse_cursor_hidden) {
            [NSCursor hide];
            mouse_cursor_hidden = 1;
        }
    } else if (!on && mouse_captured) {
        mouse_captured = 0;
        CGAssociateMouseAndMouseCursorPosition(true);
        if (mouse_cursor_hidden) {
            [NSCursor unhide];
            mouse_cursor_hidden = 0;
        }
        os_unfair_lock_lock(&mouse_lock);
        mouse_dx = 0.0;
        mouse_dy = 0.0;
        mouse_scroll_y = 0.0;
        mouse_held = 0;
        mouse_pressed = 0;
        press_pressure = 0.0;
        press_stage = 0;
        press_seen = 0;
        press_capable = 0;
        os_unfair_lock_unlock(&mouse_lock);
    }
}

// A captured click's mouse down: a new press unless the other trigger's button is held already.
static void press_down(NSEvent *event, uint32_t bit, int pressure)
{
    int capable = pressure && (event.associatedEventsMask & NSEventMaskPressure) != 0;
    os_unfair_lock_lock(&mouse_lock);
    if (bit != 4u && !(mouse_held & 3u)) {
        press_pressure = 0.0;
        press_stage = 0;
        press_seen = 0;
        press_capable = capable;
    }
    mouse_held |= bit;
    mouse_pressed |= bit;
    u64 n = bit != 4u ? ++press_downs : 0;
    os_unfair_lock_unlock(&mouse_lock);
    if (pressure && n && n <= 5)
        fprintf(stderr, "winmac_metal: click %llu (button %u): associatedEventsMask 0x%llx, pressure device %d\n",
            (unsigned long long)n, bit, (unsigned long long)event.associatedEventsMask, capable);
}

static void install_mouse_monitor_main(void)
{
    if (mouse_monitor_installed || !mouse_pad_enabled()) return;
    mouse_monitor_installed = 1;
    NSView *view = (__bridge NSView *)metal_view;
    NSWindow *win = [view isKindOfClass:[NSView class]] ? view.window : nil;
    mouse_window = win;
    int pressure = trackpad_pressure_enabled();
    if (pressure && win) set_pressure_config_main(win.contentView);
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:NSApplicationDidResignActiveNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(__unused NSNotification *note) {
                    set_mouse_captured_main(0);
                }];
    if (win) {
        [nc addObserverForName:NSWindowDidResignKeyNotification
                        object:win
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
                        set_mouse_captured_main(0);
                    }];
    }
    NSEventMask mask = NSEventMaskMouseMoved
        | NSEventMaskLeftMouseDragged
        | NSEventMaskRightMouseDragged
        | NSEventMaskOtherMouseDragged
        | NSEventMaskLeftMouseDown
        | NSEventMaskLeftMouseUp
        | NSEventMaskRightMouseDown
        | NSEventMaskRightMouseUp
        | NSEventMaskOtherMouseDown
        | NSEventMaskOtherMouseUp
        | NSEventMaskScrollWheel
        | NSEventMaskKeyDown;
    if (pressure) mask |= NSEventMaskPressure;
    fprintf(stderr, "winmac_metal: mouse look monitor on (window %s, pressure %d)\n", win ? "found" : "not yet", pressure);
    [NSEvent addLocalMonitorForEventsMatchingMask:mask handler:^NSEvent *(NSEvent *event) {
        NSWindow *gw = mouse_window;
        if (!gw && metal_view) {
            NSView *v = (__bridge NSView *)metal_view;
            if ([v isKindOfClass:[NSView class]]) {
                gw = v.window;
                mouse_window = gw;
                if (gw && pressure) set_pressure_config_main(gw.contentView);
            }
        }
        NSEventType type = event.type;
        if (type == NSEventTypePressure) {
            double pr = event.pressure;
            int stage = (int)event.stage;
            os_unfair_lock_lock(&mouse_lock);
            int first = !press_seen;
            if (mouse_captured && (mouse_held & 3u)) {
                if (isfinite(pr)) press_pressure = pr < 0 ? 0 : pr > 1 ? 1 : pr;
                press_stage = stage;
                press_seen = 1;
            }
            u64 n = ++press_events;
            os_unfair_lock_unlock(&mouse_lock);
            if (n <= 3 || (first && mouse_captured)) fprintf(stderr, "winmac_metal: pressure event %llu: pressure %.3f stage %d captured %d held %u\n",
                (unsigned long long)n, pr, stage, mouse_captured, mouse_held);
            return event;
        }
        if (type == NSEventTypeKeyDown) {
            unsigned short kc = event.keyCode;
            const char *layout = getenv("WINMAC_KEYMAP");
            unsigned short capture_key = layout && !strcasecmp(layout, "xbox") ? 100 : 97; // F8 or F6
            if (kc == 53 && (event.modifierFlags & NSEventModifierFlagOption)) { // Option+Esc releases capture (plain Esc opens pause menu)
                if (mouse_captured) set_mouse_captured_main(0);
            } else if (kc == capture_key) {
                if (mouse_captured) {
                    set_mouse_captured_main(0);
                } else if (gw && gw.isKeyWindow && NSApp.isActive) {
                    set_mouse_captured_main(1);
                }
            }
            return event;
        }
        if (type == NSEventTypeLeftMouseUp || type == NSEventTypeRightMouseUp || type == NSEventTypeOtherMouseUp) {
            // Button 3 / 4 (back, forward) are bits 8 / 16.
            uint32_t bit = type == NSEventTypeLeftMouseUp ? 1u : type == NSEventTypeRightMouseUp ? 2u
                : event.buttonNumber == 3 ? 8u : event.buttonNumber == 4 ? 16u : 4u;
            os_unfair_lock_lock(&mouse_lock);
            mouse_held &= ~bit;
            if (!(mouse_held & 3u)) {
                press_pressure = 0.0;
                press_stage = 0;
                press_seen = 0;
                press_capable = 0;
            }
            os_unfair_lock_unlock(&mouse_lock);
            return event;
        }
        if (type == NSEventTypeLeftMouseDown) {
            if (mouse_captured) {
                if (pressure) [pressure_config() set];
                press_down(event, 1u, pressure);
            } else if (gw && event.window == gw && gw.isKeyWindow && NSApp.isActive) {
                NSView *cv = gw.contentView;
                NSPoint pt = cv ? [cv convertPoint:event.locationInWindow fromView:nil] : NSZeroPoint;
                if (cv && NSPointInRect(pt, cv.bounds)) {
                    set_mouse_captured_main(1);
                }
            }
            return event;
        }
        if (type == NSEventTypeRightMouseDown || type == NSEventTypeOtherMouseDown) {
            if (mouse_captured) {
                uint32_t bit = type == NSEventTypeRightMouseDown ? 2u
                    : event.buttonNumber == 3 ? 8u : event.buttonNumber == 4 ? 16u : 4u;
                if (pressure && bit == 2u) [pressure_config() set];
                press_down(event, bit, pressure);
            }
            return event;
        }
        if (!mouse_captured) return event;
        if (gw && (!gw.isKeyWindow || !NSApp.isActive)) {
            set_mouse_captured_main(0);
            return event;
        }
        if (type == NSEventTypeScrollWheel) {
            if (event.momentumPhase == NSEventPhaseNone) {
                double sy = event.scrollingDeltaY;
                if (isfinite(sy) && sy != 0.0) {
                    os_unfair_lock_lock(&mouse_lock);
                    mouse_scroll_y += sy;
                    os_unfair_lock_unlock(&mouse_lock);
                }
            }
            return event;
        }
        double dx = event.deltaX;
        double dy = event.deltaY;
        if (isfinite(dx) && isfinite(dy) && (dx != 0.0 || dy != 0.0)) {
            os_unfair_lock_lock(&mouse_lock);
            mouse_dx += dx;
            mouse_dy += dy;
            os_unfair_lock_unlock(&mouse_lock);
        }
        return event;
    }];
}

// 23: the mouse look's input since the last call (`install_mouse_monitor_main`): relative
// motion and scroll summed, buttons held or pressed since (bit 0 left, 1 right, 2 middle), whether the cursor is
// captured; and the click's trackpad pressure (WINMAC_TRACKPAD_PRESSURE): its last pressure 0..1 and stage, and
// `pressure_seen` 1 once this click had a pressure event, `pressure_capable` 1 when its mouse down came from a pressure
// device. `ok` 0 until the window's monitor is in.
struct poll_mouse_args { double dx, dy, scroll_y, pressure; u64 buttons, captured, stage, pressure_seen, pressure_capable, ok; };
static NTSTATUS poll_mouse(void *p)
{
    struct poll_mouse_args *a = p;
    os_unfair_lock_lock(&mouse_lock);
    a->dx = mouse_dx;
    a->dy = mouse_dy;
    a->scroll_y = mouse_scroll_y;
    a->buttons = (u64)(mouse_held | mouse_pressed);
    a->captured = (u64)mouse_captured;
    a->pressure = press_pressure;
    a->stage = (u64)(press_stage > 0 ? press_stage : 0);
    a->pressure_seen = (u64)press_seen;
    a->pressure_capable = (u64)press_capable;
    mouse_dx = 0.0;
    mouse_dy = 0.0;
    mouse_scroll_y = 0.0;
    mouse_pressed = 0;
    os_unfair_lock_unlock(&mouse_lock);
    a->ok = mouse_monitor_installed ? 1 : 0;
    return 0;
}
