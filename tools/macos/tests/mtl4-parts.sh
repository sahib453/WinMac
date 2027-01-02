#!/bin/bash
# What a submission made for itself stays in the residency set, and alive, until the last of its command buffers has
# ended, also when it is cut into several (M4_FLUSH_MID_CB in tools/metal/bridge/mtl4-cmd-submit.h) and when it breaks
# off behind a cut. The bridge's own text on stand-in objects: no GPU work, no Metal device and no residency set.
set -euo pipefail
cd "$(dirname "$0")/../../.."
case "$(xcrun --show-sdk-version)" in
    1[0-9]*|[0-9].*) echo "mtl4-parts: SKIPPED (needs macOS 26's SDK)"; exit 0;;
esac
submit=tools/metal/bridge/mtl4-cmd-submit.h
tmp=$(mktemp -d "${TMPDIR:-/tmp}/winmac-parts.XXXXXX")
trap 'rm -f "$tmp/test.m" "$tmp/test"; rmdir "$tmp"' EXIT
text() { sed -n "$1" "$submit" | grep . || { echo "FAILED: $submit has no $1" >&2; exit 1; }; }
{
    cat <<'E'
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
typedef uint64_t u64;
typedef uint32_t NTSTATUS;
#pragma clang diagnostic ignored "-Wprotocol"
#pragma clang diagnostic ignored "-Wincomplete-implementation"
#pragma clang diagnostic ignored "-Wunguarded-availability-new"
static int bad;
static const char *how = "";
#define CHECK(ok, ...) do { \
    if (!(ok)) { bad = 1; printf("FAILED: %s: ", how); printf(__VA_ARGS__); puts(""); } \
} while (0)

// What one submission goes through; 0 is the usual case.
static struct plan {
    int cuts;    // how often it is cut
    int breaks;  // it breaks off behind the last cut, or at once without one
    int no_slot; // no command buffer is free at the last cut
    int pooled;  // pooled scratch buffers were free: it has nothing of its own before the cut
    int kept;    // it also made something before the cut that is kept alive, but is not taken out of the set
    int early;   // the first part ends before its commit returns
    int error;   // every part ends with a GPU error
} plan;
#define PLAN(...) (struct plan){__VA_ARGS__}
static int alive, left_set; // things not freed yet; how many were taken out of the residency set
static __weak id late;      // what was made behind the last cut
static int late_left;       // it was taken out of the residency set
@interface Memory : NSObject <MTLBuffer> @end
@implementation Memory
- (instancetype)init { if ((self = [super init])) alive++; return self; }
- (void)dealloc { alive--; }
@end
@interface Feedback : NSObject @end
@implementation Feedback
- (NSError *)error { return plan.error ? [NSError errorWithDomain:@"test" code:1 userInfo:nil] : nil; }
- (double)GPUStartTime { return 1; }
- (double)GPUEndTime { return 1.001; }
@end
@interface Options : NSObject { @public void (^handler)(id<MTL4CommitFeedback>); } @end
@implementation Options
- (void)addFeedbackHandler:(void (^)(id<MTL4CommitFeedback>))h { handler = [h copy]; }
@end
#define MTL4CommitOptions Options
static NSMutableArray *running; // one handler for each part committed; NSNull once it has ended
static void end_part(NSUInteger i)
{
    @autoreleasepool {
        void (^done)(id<MTL4CommitFeedback>) = running[i];
        running[i] = [NSNull null];
        done((id)[Feedback new]);
    }
}
@interface Queue : NSObject @end
@implementation Queue
- (void)commit:(id const __strong [])c count:(NSUInteger)n options:(Options *)o
{
    (void)c; (void)n;
    [running addObject:o->handler];
    if (!plan.early || running.count > 1) return;
    end_part(0);
    CHECK(left_set == 0, "%d left the residency set before the next part was written", left_set);
}
- (void)signalEvent:(id)e value:(u64)v { (void)e; (void)v; }
@end
@interface Commands : NSObject @end
@implementation Commands
- (void)beginCommandBufferWithAllocator:(id)a { (void)a; }
- (void)endCommandBuffer {}
@end
@interface Allocator : NSObject @end
@implementation Allocator
- (void)reset {}
@end

// What the bridge's text names.
enum { MTL4_CMD_RING = 8, GT_MAX = 4, M4Q_MAIN = 0 };
struct submit_args { u64 serial, ok, bad, words; };
struct gt_rec { int n; };
static id<MTLDevice> device;
static id<MTLSharedEvent> event, mtl4_xev;
static id<MTLResidencySet> residency;
static Queue *q4;
static id mtl4_alloc[MTL4_CMD_RING], mtl4_cb[MTL4_CMD_RING];
static id<MTLBuffer> mtl4_tlab_buf[MTL4_CMD_RING];
static uint8_t *mtl4_tlab_ptr[MTL4_CMD_RING];
static uint64_t mtl4_tlab_gpu[MTL4_CMD_RING];
static size_t mtl4_tlab_cap[MTL4_CMD_RING];
static dispatch_semaphore_t mtl4_sem[MTL4_CMD_RING];
static os_unfair_lock residency_lock = OS_UNFAIR_LOCK_INIT;
static pthread_mutex_t submit_lock = PTHREAD_MUTEX_INITIALIZER;
static int residency_dirty, mtl4_last_on_m3, mtl4_alias_due, mtl4_alias_due_cpass, mtl4_alias_due_render, mtl4_alias_due_pass;
static int no_slot; // no command buffer of the ring is free
static u64 mtl4_ring_idx, last_serial, m4_scratch_serial[32], m4_rt_serial[8];
static _Atomic u64 mtl4_xval, mtl4_last_serial_pub, *error_word, *gpu_word, cb_last_done_ns, cb_last_commit_ns;
static _Atomic int cb_inflight;
static u64 now_ns(void) { return 1; }
static int keep_ms(void) { return 0; }
static int detach_on(void) { return 0; }
static void keep_resident(void) {}
static void drain_pending_residency(void) {}
static void pace_residency(id s) { (void)s; }
static u64 commit_begin(void) { return 0; }
static void commit_took(u64 t, const char *w) { (void)t; (void)w; }
static uint32_t m4q_epoch(int which) { (void)which; return 1; }
static void m4q_note_sent(u64 s) { (void)s; }
static void mtl4_comp_mark(u64 s) { (void)s; }
static int mtl4_wait_secs(void) { return 1; }
static int mtl4_wait_sem(dispatch_semaphore_t s, const char *w) { (void)s; (void)w; return !no_slot; }
static void mtl4_slow_note(const char *w, u64 c, double a, double b, double s, double e)
{
    (void)w; (void)c; (void)a; (void)b; (void)s; (void)e;
}
static int mtl4_note_fault_gen(const char *w, u64 s, uint32_t g, NSError *e)
{
    (void)w; (void)s; (void)g; (void)e;
    return 0;
}
static id mtl4_gt_acquire(u64 w) { (void)w; return nil; }
static void mtl4_gt_release(id h) { (void)h; }
static void mtl4_gt_account_and_release(id h, const struct gt_rec *r, int n) { (void)h; (void)r; (void)n; }
static NSMutableArray *defer_unresident_take(void) { return nil; }
static void defer_unresident_drain(NSMutableArray *l) { (void)l; }
static void make_resident(id a) { (void)a; }
static void unresident(id a) { left_set++; if (a == late) late_left = 1; }
#define M4_END_CE4() do {} while (0)
#define M4_END_R4() do {} while (0)
E
    [ ! -e tools/metal/bridge/mtl4-parts.h ] || echo '#include "mtl4-parts.h"'
    text '/^#define M4_FLUSH_MID_CB(wait_cpu) do {/,/^} while (0)$/p'
    cat <<'E'

// One submission as `plan` has it, with two scratch buffers of its own (every pooled one is busy) unless `pooled`, and
// one more piece of memory made behind the last cut.
static NTSTATUS submission(struct submit_args *a) API_AVAILABLE(macos(26.0))
{
    pthread_mutex_lock(&submit_lock);
    {
        id<MTLBuffer> scratch = plan.pooled ? nil : (id)[Memory new], rt_scratch = plan.pooled ? nil : (id)[Memory new];
        int scratch_used_slot = -1, rt_used_slot = -1, ok = 1, gt_n = 0, blas_cb_count = 0;
        int slot = (int)(mtl4_ring_idx++ & (MTL4_CMD_RING - 1));
        const size_t want_tlab = 0; const int noted = 0; const u64 at = 0;
        uint8_t *tlab_ptr = NULL; uint64_t tlab_gpu = 0; size_t tlab_cap = 0, tlab_used = 0;
        id gt4_heap = nil; struct gt_rec gt_rec[GT_MAX] = {{0}}, *gt_cur = NULL;
        id alloc = mtl4_alloc[slot], cb4 = mtl4_cb[slot];
E
    text '/^        NSMutableArray \*cb_retain = nil;$/,/^        id<MTLBuffer> rect_scratch = nil;$/p' | sed '$d'
    text '/^        int cb_open = 1, mid_committed = 0;$/,/^$/p'
    cat <<'E'
        if (plan.kept) {
            if (!cb_retain) cb_retain = [NSMutableArray new];
            [cb_retain addObject:[Memory new]];
        }
        for (int i = 0; i < plan.cuts && ok; i++) {
            no_slot = plan.no_slot && i == plan.cuts - 1;
            M4_FLUSH_MID_CB(0);
        }
        no_slot = 0;
        if (ok) {
            id made = [Memory new];
            late = made;
            if (!cb_retain) cb_retain = [NSMutableArray new];
            [cb_retain addObject:made];
            if (!unres_list) unres_list = [NSMutableArray new];
            [unres_list addObject:made];
            ok = !plan.breaks;
        }
        scratch = rt_scratch = nil;
        (void)gt_cur; (void)alloc; (void)tlab_ptr; (void)tlab_gpu; (void)tlab_cap; (void)tlab_used; (void)blas_cb_count;
E
    text '/^        if (!ok) {$/,/^    }$/p'
    cat <<'E'
}

// Submits, lets the parts end in the order given, and looks at the memory before each of them does.
static void scenario(const char *name, struct plan p, const char *order) API_AVAILABLE(macos(26.0))
{
    how = name; plan = p;
    [running removeAllObjects];
    left_set = alive = late_left = 0;
    const int listed = (p.pooled ? 0 : 2) + !p.no_slot, all = listed + p.kept, failed_before = bad;
    // What was made behind the last cut is used by the last part alone: it may go when that has ended or is never committed.
    int spare = p.breaks;
    bad = 0;
    struct submit_args a = {0};
    @autoreleasepool { submission(&a); }
    CHECK(a.ok == !(p.breaks || p.no_slot), "ok is %llu", a.ok);
    CHECK(running.count == strlen(order) + (NSUInteger)p.early, "%lu parts committed", (unsigned long)running.count);
    for (const char *c = order; *c && !bad; c++) {
        CHECK(left_set <= (spare && late_left), "%d of %d left the residency set while a part may still use them", left_set, listed);
        CHECK(alive >= all - (spare && !late), "%d of %d were freed while a part may still use them", all - alive, all);
        end_part((NSUInteger)(*c - '0'));
        if (*c - '0' == p.cuts) spare = 1;
    }
    if (!bad) CHECK(left_set == listed && !alive,
                    "%d of %d left the residency set at the end, %d are never freed", left_set, listed, alive);
    if (!bad) printf("ok: %s\n", name);
    bad |= failed_before;
}

int main(void)
{
    setvbuf(stdout, NULL, _IOLBF, 0); // a crash still shows how far it got
    @autoreleasepool {
        if (@available(macOS 26.0, *)) {
            q4 = [Queue new]; running = [NSMutableArray new];
            for (int i = 0; i < MTL4_CMD_RING; i++) {
                mtl4_alloc[i] = [Allocator new]; mtl4_cb[i] = [Commands new]; mtl4_sem[i] = dispatch_semaphore_create(0);
            }
            scenario("in one piece", PLAN(0), "0");
            scenario("cut once", PLAN(.cuts = 1), "01");
            scenario("cut once, the last part ends first", PLAN(.cuts = 1), "10");
            scenario("cut once, the first part ends before its commit returns", PLAN(.cuts = 1, .early = 1), "1");
            scenario("cut once, nothing of its own before the cut", PLAN(.cuts = 1, .pooled = 1), "10");
            scenario("cut once, something only kept alive", PLAN(.cuts = 1, .kept = 1), "01");
            scenario("cut once, something only kept alive, the last part ends first", PLAN(.cuts = 1, .kept = 1), "10");
            scenario("cut once, every part ends with a GPU error", PLAN(.cuts = 1, .error = 1), "01");
            scenario("cut twice", PLAN(.cuts = 2), "012");
            scenario("cut twice: last, first, middle", PLAN(.cuts = 2), "201");
            scenario("broken off, nothing committed", PLAN(.breaks = 1), "");
            scenario("broken off behind a cut", PLAN(.cuts = 1, .breaks = 1), "0");
            scenario("broken off behind a cut, something only kept alive", PLAN(.cuts = 1, .breaks = 1, .kept = 1), "0");
            scenario("broken off behind two cuts", PLAN(.cuts = 2, .breaks = 1), "01");
            scenario("broken off behind two cuts, the second part ends first", PLAN(.cuts = 2, .breaks = 1), "10");
            scenario("broken off at a cut, no command buffer free", PLAN(.cuts = 1, .no_slot = 1), "0");
            return bad;
        }
        puts("SKIPPED: needs macOS 26");
        return 0;
    }
}
E
} > "$tmp/test.m"
xcrun clang -fobjc-arc -mmacosx-version-min=15.0 -Wall -Wno-objc-protocol-property-synthesis -Wno-unused-function \
    -iquote tools/metal/bridge -framework Foundation -framework Metal "$tmp/test.m" -o "$tmp/test"
"$tmp/test"
