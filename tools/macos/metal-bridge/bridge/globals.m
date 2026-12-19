// State the parts share: the device and its queue, switches read once at setup, the residency set and the counters the reports print.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static id<MTLSharedEvent> event;
// Every resource is untracked, so Metal orders nothing by itself: every
// encoder waits for this fence when it starts and updates it when it ends,
// which keeps all work on the queue in order (to be relaxed later).
static id<MTLFence> fence;
// WINMAC_METALFX_FG: MetalFX frame interpolation is on and this Mac has it.
static int mfx_fg_enabled;
// Immutable after device setup. Pipeline creation can run on worker threads.
static BOOL fg_project_enabled;
static BOOL fg_ui_split_enabled;
static char fg_composite_tag;
static BOOL fg_ui_split_env(BOOL proj, const char *uopt)
{
    // Opt-in: on main the split ran only with M5 projection. Unset stays off on every chip until it is
    // measured per Apple family (an FG-on run on M5, family 10, was 0.8 fps slower with it on by default).
    if (proj) return YES;
    if (!uopt || !uopt[0]) return NO;
    return strcmp(uopt, "1") == 0 || strcasecmp(uopt, "on") == 0 || strcasecmp(uopt, "true") == 0;
}
#ifdef WINMAC_HAVE_FSR4
// mac: WINMAC_FSR4=1 or 412 (in a bridge built with WINMAC_BUILD_FSR4=1): FSR 4.1.2 INT8 Lite upscales in MetalFX
// temporal's place, from the same color, depth, motion and jitter (tools/macos/fsr4/README.md). Runtime opt-in is
// separate from build support. A frame the adapter refuses goes to MetalFX temporal as before.
static _Atomic int fsr4_failed;
static _Atomic u64 fsr4_presents, fsr4_encoded;
static int fsr4_requested(void)
{
    static dispatch_once_t once;
    static int wanted;
    dispatch_once(&once, ^{
        const char *e = getenv("WINMAC_FSR4");
        wanted = e && (!strcmp(e, "1") || !strcmp(e, "412"));
    });
    return wanted;
}
#endif
static id<MTLResidencySet> residency;
static os_unfair_lock residency_lock = OS_UNFAIR_LOCK_INIT;
static int residency_dirty;
#include "mtl4-pipeline.h"
static id<MTLBuffer> ambient_cells, ambient_points;
static BOOL ambient_unroll_ao;
static id<MTLBuffer> ambient_depth;
static id<MTLComputePipelineState> cached_gather, cached_raise;
static MTLSize cached_raise_threads;
static BOOL ambient_large_groups; // initialized by ambient_pipeline's dispatch_once
// Serials are taken and committed under this lock, so they rise in the
// queue's order.
static pthread_mutex_t submit_lock = PTHREAD_MUTEX_INITIALIZER;
static u64 last_serial;
// PE memory: the last serial the GPU finished, and how many command buffers
// ended in an error.
static _Atomic u64 *completion_word;
// WINMAC_METAL_CPU_TIMES=1: GPU busy time and the idle gaps between one command buffer's end and the next one's start.
static os_unfair_lock gap_lock = OS_UNFAIR_LOCK_INIT;
static double gap_last_end;
static _Atomic u64 gap_busy_ns, gap_idle_ns, gap_big_ns, gap_big_n, gap_cbs, gap_late_ns;
static _Atomic u64 scratch_skips, scratch_saved;
// Barriers the title asked for inside compute encoders: sent / left out (WINMAC_METAL_SERIAL_NO_BARRIER), and dispatches.
static _Atomic u64 bar_sent, bar_skipped, disp_n;
// Barriers the bridge sent of itself at a change of pipeline (WINMAC_METAL_SERIAL_COMPUTE=pipeline or direct).
static _Atomic u64 bar_auto;
// Indirect compute dispatches run from the title's own arguments (WINMAC_METAL_DIRECT_INDIRECT_COMPUTE), those run from
// clamped copies, the clamp dispatches made for them, and the encoders ended for a direct one (`=2`).
static _Atomic u64 ind_direct, ind_clamped, ind_clamp_batches, ind_direct_splits, ind_switch_splits;
// Render passes that follow one another with nothing between: all / same targets / same targets and no clear (one pass would do).
static _Atomic u64 bp_pairs, bp_same, bp_merge, bp_bar, bp_passes;
// Of the pairs with only barriers between: same targets / same targets and no clear.
static _Atomic u64 bp_bar_same, bp_bar_merge;
// Encoders made, and the blit-type commands behind the blit ones.
static _Atomic u64 enc_compute, enc_blit, cmd_copy, cmd_fill, cmd_upload, cmd_copytex, cmd_download, cmd_clearuav;
