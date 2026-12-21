#!/bin/sh
# WINMAC_METAL_DISPLAY_SYNC=0 with frame generation (fg_present_paced, tools/macos/metal-bridge.sh): the real frame is shown
# once, by a timer that starts when the made one was done. No display and no GPU work.
set -eu
cd "$(dirname "$0")/../../.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/winmac-display-sync.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
{
    cat <<'OBJC'
#import <QuartzCore/QuartzCore.h>
#include <assert.h>
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <unistd.h>
typedef uint64_t u64;
OBJC
    sed -n '/^static u64 now_ns(void)/,/^}/p; /^static int display_sync_off;/p; /^static _Atomic u64 fg_interp_done_ns;/p
        /^static void fg_note_interp_done(void)/,/^}/p; /^static void fg_present_paced(/,/^}/p' tools/macos/metal-bridge.sh
    cat <<'OBJC'
@interface Shown : NSObject { @public _Atomic int times; _Atomic u64 at; }
@end
@implementation Shown
- (void)present { atomic_store(&at, now_ns()); atomic_fetch_add(&times, 1); }
@end
static Shown *show(double after)
{
    Shown *s = [Shown new];
    fg_present_paced((id<CAMetalDrawable>)s, after);
    return s;
}
int main(void)
{
    @autoreleasepool {
        assert(!display_sync_off); // display sync is on unless asked otherwise
        assert(show(0.016)->times == 1); // no made frame yet: at once
        fg_note_interp_done();
        u64 made = fg_interp_done_ns;
        Shown *s = show(0.030);
        assert(!s->times);
        usleep(300000);
        assert(s->times == 1 && s->at >= made + 30000000ull);
        assert(show(0.030)->times == 1); // the time is over already: at once
        fg_note_interp_done();
        assert(show(1.0)->times == 1); // never holds a drawable for long
        puts("display-sync-off: PASS");
    }
    return 0;
}
OBJC
} > "$tmp/test.m"
/usr/bin/clang -arch arm64 -mmacosx-version-min=15.0 -O2 -fobjc-arc -Wall -Werror "$tmp/test.m" \
    -framework Foundation -framework QuartzCore -o "$tmp/test"
"$tmp/test"
# Every present that names a time is left out without display sync.
grep -q 'layer.displaySyncEnabled = NO; display_sync_off = 1;' tools/metal/bridge/layer-hud.h
grep -q 'if (fg_paced_real && !display_sync_off) \[commands presentDrawable:drawable afterMinimumDuration:' tools/macos/metal-bridge.sh
grep -q '!frame_levels_on() && !display_sync_off;' tools/macos/metal-bridge.sh
grep -q 'if (paced_shown) { ' tools/metal/bridge/mtl4-fx.h
grep -q 'if (!display_sync_off) show_real = spacing_show(' tools/metal/bridge/mtl4-fx.h
grep -q 'in_turn && !display_sync_off ? on_step_show(' tools/metal/bridge/mtl4-fx.h
# Both paths note when the made frame is done and hand the real one to the timer.
grep -q '^ *fg_note_interp_done();' tools/macos/metal-bridge.sh
grep -q '^ *fg_present_paced(shown, after);' tools/macos/metal-bridge.sh
grep -q 'if (display_sync_off) fg_note_interp_done();' tools/metal/bridge/mtl4-fx.h
grep -q 'if (paced_shown) fg_present_paced(paced_shown, paced_after);' tools/metal/bridge/mtl4-fx.h
