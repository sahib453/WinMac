// The table Wine calls through, with the wrappers that time each call.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// WINMAC_METAL_CPU_TIMES=1: the time every call into this library takes on the calling thread, summed per
// entry and printed every 5 s with the call counts (threads overlap, so the sums can pass the wall time).
// For finding where a frame's CPU time goes when the GPU time does not explain it; off by default.
#define CT_N 19
static const char *const ct_names[CT_N] = { "init", "nop", "layer", "present", "wrap", "release", "pipeline", "submit", "wait", "texture", "sampler",
    "tex_region", "graphics", "depth", "view", "buffer_view", "buffer", "resident", "panel" };
static _Atomic u64 ct_ns[CT_N], ct_calls[CT_N], ct_last;
static void ct_note(int i, u64 ns)
{
    atomic_fetch_add(&ct_ns[i], ns);
    atomic_fetch_add(&ct_calls[i], 1);
    u64 now = now_ns(), last = atomic_load(&ct_last);
    if (!last) { atomic_compare_exchange_strong(&ct_last, &last, now); return; }
    if (now - last < 5000000000ull || !atomic_compare_exchange_strong(&ct_last, &last, now)) return;
    char line[4096]; int n = snprintf(line, sizeof line, "winmac_metal: cpu in calls (5 s):");
    for (int k = 0; k < CT_N; k++) {
        u64 t = atomic_exchange(&ct_ns[k], 0), c = atomic_exchange(&ct_calls[k], 0);
        if (c && k != 8 && n < (int)sizeof line - 60) n += snprintf(line + n, sizeof line - n, " %s %llu ms/%llu", ct_names[k], t / 1000000, c);
        else if (c && k == 8 && n < (int)sizeof line - 60) n += snprintf(line + n, sizeof line - n, " (wait %llu ms/%llu)", t / 1000000, c);
    }
    n += snprintf(line + n, sizeof line - n, " | wrap split: protect %llu ms newbuffer %llu ms resident %llu ms",
                  atomic_exchange(&wrap_split_ns[0], 0) / 1000000, atomic_exchange(&wrap_split_ns[1], 0) / 1000000, atomic_exchange(&wrap_split_ns[2], 0) / 1000000);
    n += snprintf(line + n, sizeof line - n, " | residency: lock wait %llu ms/%llu add %llu ms/%llu commit %llu ms/%llu bg commit %llu ms/%llu",
                  atomic_exchange(&rs_ns[0], 0) / 1000000, atomic_exchange(&rs_n[0], 0), atomic_exchange(&rs_ns[1], 0) / 1000000, atomic_exchange(&rs_n[1], 0),
                  atomic_exchange(&rs_ns[2], 0) / 1000000, atomic_exchange(&rs_n[2], 0),
                  atomic_exchange(&rs_ns[3], 0) / 1000000, atomic_exchange(&rs_n[3], 0));
    n += snprintf(line + n, sizeof line - n, " | dispatches %llu barriers sent %llu skipped %llu at a pipeline change %llu",
                  atomic_exchange(&disp_n, 0), atomic_exchange(&bar_sent, 0), atomic_exchange(&bar_skipped, 0), atomic_exchange(&bar_auto, 0));
    n += snprintf(line + n, sizeof line - n, " | indirect dispatches: direct %llu clamped %llu in %llu clamp batches, %llu encoders ended for a direct one (%llu switch only)",
                  atomic_exchange(&ind_direct, 0), atomic_exchange(&ind_clamped, 0), atomic_exchange(&ind_clamp_batches, 0), atomic_exchange(&ind_direct_splits, 0),
                  atomic_exchange(&ind_switch_splits, 0));
    n += snprintf(line + n, sizeof line - n, " | encoders: compute %llu blit %llu (copy %llu fill %llu upload %llu copytex %llu download %llu clearuav %llu)",
                  atomic_exchange(&enc_compute, 0), atomic_exchange(&enc_blit, 0), atomic_exchange(&cmd_copy, 0), atomic_exchange(&cmd_fill, 0),
                  atomic_exchange(&cmd_upload, 0), atomic_exchange(&cmd_copytex, 0), atomic_exchange(&cmd_download, 0), atomic_exchange(&cmd_clearuav, 0));
    n += snprintf(line + n, sizeof line - n, " | passes %llu adjacent %llu same-targets %llu mergeable %llu (barrier between %llu: same-targets %llu mergeable %llu)",
                  atomic_exchange(&bp_passes, 0), atomic_exchange(&bp_pairs, 0), atomic_exchange(&bp_same, 0), atomic_exchange(&bp_merge, 0), atomic_exchange(&bp_bar, 0),
                  atomic_exchange(&bp_bar_same, 0), atomic_exchange(&bp_bar_merge, 0));
    n += snprintf(line + n, sizeof line - n, " | gpu busy %llu ms idle %llu ms (gaps>1ms %llu ms/%llu) in %llu CBs",
                  atomic_exchange(&gap_busy_ns, 0) / 1000000, atomic_exchange(&gap_idle_ns, 0) / 1000000,
                  atomic_exchange(&gap_big_ns, 0) / 1000000, atomic_exchange(&gap_big_n, 0), atomic_exchange(&gap_cbs, 0));
    snprintf(line + n, sizeof line - n, " (before commit %llu ms) | indirect scratch skipped %llu submits, %llu KiB avoided",
             atomic_exchange(&gap_late_ns, 0) / 1000000, atomic_exchange(&scratch_skips, 0), atomic_exchange(&scratch_saved, 0) / 1024);
    fprintf(stderr, "%s\n", line);
}
// WINMAC_METAL_COMMIT_LOG=1 (with WINMAC_METAL_HITCH_MS): a line for each call of 5 ms or more but the wait for a
// serial (its number, ms, when it ended in the commits' clock, its thread), to set beside the long commits.
static int call_log_on(void)
{
    static int on = -1;
    if (on < 0) on = commit_lines_on() && getenv("WINMAC_METAL_COMMIT_LOG") != NULL;
    return on;
}
#define CT(i, fn) static NTSTATUS fn##_ct(void *p) { int lg = call_log_on(); if (!ct_on() && !lg && !(i == 5 && pace_on())) return fn(p); u64 t = now_ns(); NTSTATUS r = fn(p); \
    u64 d = now_ns() - t; if (ct_on()) ct_note(i, d); if (i == 5 && pace_on()) pace_note(&pace_release, d); \
    if (lg && i != 8 && d >= 5000000ull) fprintf(stderr, "winmac_metal: call %d %.2f %.2f %u\n", i, d / 1e6, tl_now() * 1e3, pthread_mach_thread_np(pthread_self())); \
    return r; }
CT(0, init) CT(1, nop) CT(2, make_layer) CT(3, present) CT(4, wrap) CT(5, release_handle) CT(6, make_pipeline) CT(7, submit) CT(8, wait_serial)
CT(9, make_texture) CT(10, make_sampler) CT(11, texture_region) CT(12, make_graphics) CT(13, make_depth) CT(14, make_view) CT(15, make_buffer_view)
CT(16, make_buffer) CT(17, resident) CT(18, panel)


__attribute__((visibility("default"))) const void *__wine_unix_call_funcs[] = {
    init_ct,
    nop_ct,
    make_layer_ct,
    present_ct,
    wrap_ct,
    release_handle_ct,
    make_pipeline_ct,
    submit_ct,
    wait_serial_ct,
    make_texture_ct,
    make_sampler_ct,
    texture_region_ct,
    make_graphics_ct,
    make_depth_ct,
    make_view_ct,
    make_buffer_view_ct,
    make_buffer_ct,
    resident_ct,
    panel_ct,
    set_thread_qos,
    memory,
    placed,
    structure,
    poll_mouse,
    flush_archive,
    wm_dualsense_call,
    archive_stats,
};
