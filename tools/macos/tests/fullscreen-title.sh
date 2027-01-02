#!/bin/sh
# WINMAC_METAL_FULLSCREEN_DIRECT: WinMac's title leaves the title bar in full screen and comes back after it. The bridge's
# own code on a window that is never shown; the notices of full screen are sent by hand.
set -eu
root="$(cd "$(dirname "$0")/../../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/winmac-fullscreen-title.XXXXXX")"
trap 'rm -f "$tmp/check.m" "$tmp/check"; rmdir "$tmp"' EXIT
{
    echo '#import <AppKit/AppKit.h>'
    echo '#include <assert.h>'
    awk '/^@interface WinMacTitleView/{on=1} on{print} /^static void install_left_title/{last=1} last && /^}/{exit}' "$root/tools/macos/metal-bridge.sh"
    cat <<'OBJC'
static void tell(NSNotificationName name, NSWindow *w) { [NSNotificationCenter.defaultCenter postNotificationName:name object:w]; }

int main(int argc, char **argv)
{
    @autoreleasepool {
        [NSApplication sharedApplication];
        BOOL on = argc > 1 && !strcmp(argv[1], "on");
        NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 400, 300)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable backing:NSBackingStoreBuffered defer:YES];
        w.releasedWhenClosed = NO;
        w.title = @"WinMac";
        install_left_title(w);
        for (int i = 0; i < 2; i++) {
            assert(w.titlebarAccessoryViewControllers.count == 1 && w.titleVisibility == NSWindowTitleHidden);
            tell(NSWindowWillEnterFullScreenNotification, w);
            assert(w.titlebarAccessoryViewControllers.count == (on ? 0 : 1));
            assert(w.titleVisibility == (on ? NSWindowTitleVisible : NSWindowTitleHidden));
            tell(NSWindowDidExitFullScreenNotification, w);
        }
        tell(NSWindowDidExitFullScreenNotification, w); // a second one adds no second title
        assert(w.titlebarAccessoryViewControllers.count == 1);
        [w close];
    }
}
OBJC
} > "$tmp/check.m"
xcrun clang -fobjc-arc -O1 -Wall -Werror -framework AppKit "$tmp/check.m" -o "$tmp/check"
env -u WINMAC_METAL_FULLSCREEN_DIRECT "$tmp/check" off
WINMAC_METAL_FULLSCREEN_DIRECT=0 "$tmp/check" off
WINMAC_METAL_FULLSCREEN_DIRECT=1 "$tmp/check" on
echo "fullscreen-title: PASS"
