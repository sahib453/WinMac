#!/bin/sh
# WINMAC_METAL_DISPLAY_SYNC=0 with frame generation (fg_present_paced, tools/macos/metal-bridge.sh): the real frame is shown
# once, by a timer that starts when the made one was done, and never after a newer frame. No display and no GPU work.
set -eu
cd "$(dirname "$0")/../../.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/winmac-display-sync.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
{
    cat <<'OBJC'
#import <QuartzCore/QuartzCore.h>
#include <assert.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <unistd.h>
typedef uint64_t u64;
OBJC
    sed -n '/^static u64 now_ns(void)/,/^}/p; /^static int display_sync_off;/p; /^static _Atomic u64 fg_interp_done_ns;/p
        /^static void fg_note_interp_done(void)/,/^}/p; /^static int fg_in_turns;/p; /^static u64 fg_turns;/p; /^static os_unfair_lock fg_turn_lock/p
        /^static u64 fg_turn_shown;/p; /^static void fg_present_turn(/,/^}/p; /^static void fg_present_paced(/,/^}/p' tools/macos/metal-bridge.sh
    cat <<'OBJC'
@interface Shown : NSObject { @public _Atomic int times; _Atomic u64 at; }
@end
@implementation Shown
- (void)present { atomic_store(&at, now_ns()); atomic_fetch_add(&times, 1); }
@end
static Shown *show(double after)
{
    Shown *s = [Shown new];
    fg_present_paced((id<CAMetalDrawable>)s, after, ++fg_turns);
    return s;
}
int main(void)
{
    @autoreleasepool {
        assert(!display_sync_off && !fg_in_turns); // display sync is on unless asked otherwise
        assert(show(0.016)->times == 1); // no made frame yet: at once
        fg_note_interp_done();
        u64 made = fg_interp_done_ns;
        Shown *s = show(0.030);
        usleep(300000);
        assert(s->times == 1 && s->at >= made + 30000000ull);
        assert(show(0.030)->times == 1); // the time is over already: at once
        fg_note_interp_done();
        assert(show(1.0)->times == 1); // never holds a drawable for long
        for (int i = 0; i < 20; i++) { // a newer frame takes over: the waiting one is not shown after it
            fg_note_interp_done();
            Shown *old = show(0.030), *newer = [Shown new];
            fg_present_turn((id<CAMetalDrawable>)newer, ++fg_turns);
            usleep(50000);
            assert(newer->times == 1);
            assert(!old->times || (old->times == 1 && old->at <= newer->at));
        }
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
grep -q 'if (real_turn) { ' tools/metal/bridge/mtl4-fx.h
grep -q 'if (!display_sync_off) show_real = spacing_show(' tools/metal/bridge/mtl4-fx.h
grep -q 'if (made_turn) return;' tools/metal/bridge/mtl4-fx.h
# Both paths note when the made frame is done and hand the real one to the timer.
grep -q '^ *fg_note_interp_done();' tools/macos/metal-bridge.sh
grep -q '^ *if (paced) fg_present_paced(shown, after, turn);' tools/macos/metal-bridge.sh
grep -q 'fg_present_turn(made_turn, iturn);' tools/metal/bridge/mtl4-fx.h
grep -q 'if (real_turn && real_paced) fg_present_paced(real_turn, paced_after, rturn);' tools/metal/bridge/mtl4-fx.h
# So do the frames that wait for no timer, or one of them could be shown before an older frame.
grep -q '^ *fg_present_turn(made, turn);' tools/macos/metal-bridge.sh
grep -q '^ *else fg_present_turn(shown, turn);' tools/macos/metal-bridge.sh
grep -q 'else if (real_turn) fg_present_turn(real_turn, rturn);' tools/metal/bridge/mtl4-fx.h
