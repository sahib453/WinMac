#include <sys/sysctl.h>
#import <IOKit/IOKitLib.h>
static uint8_t hud_char_code(char ch)
{
    if (ch >= '0' && ch <= '9') return (uint8_t)(ch - '0');
    switch (ch) {
    case '.': return 10;
    case ' ': return 11;
    case 'F': return 12;
    case 'P': return 13;
    case 'S': return 14;
    case 'm': return 15;
    case 's': return 16;
    case '-': return 17;
    case '|': return 18;
    case 'C': return 19;
    case 'U': return 20;
    case '%': return 21;
    case 'R': return 22;
    case 'A': return 23;
    case 'M': return 24;
    case 'G': return 25;
    case 'o': return 26;
    case 'p': return 27;
    case 'i': return 28;
    case 'l': return 29;
    case 'n': return 30;
    case 'g': return 31;
    case 'T': return 32;
    case 'e': return 33;
    case 'x': return 34;
    case 't': return 35;
    case 'u': return 36;
    case 'r': return 37;
    case 'h': return 38;
    case 'a': return 39;
    case 'd': return 40;
    case 'f': return 41;
    case ':': return 42;
    case 'E': return 43;
    default:  return 11;
    }
}

// When frame generation presented each of its last made frames, for the counter (to show the rate frame generation
// presents at beside the title's). Written and read on the presenting thread.
static u64 fg_shown_ts[64];
static unsigned fg_shown_head;
static void fg_note_shown(void)
{
    fg_shown_ts[fg_shown_head++ & 63] = now_ns();
}

// The pipeline queue as the PE side last told it (each present): pipelines queued and not made yet, and made so far.
static _Atomic u64 hud_pipes_left, hud_pipes_done;

// HUD coordinates are half-points, matching the original 2x layout. Use the full drawable
// for pixel density and only the picture viewport for placement. Keep thin strokes at least one pixel.
static void fit_fps_hud(struct fps_hud_uniform *hud, float width, float height, float view_w, float view_h)
{
    float sx = hud_window_points.width > 0 ? width / hud_window_points.width : 1.0f;
    float sy = hud_window_points.height > 0 ? height / hud_window_points.height : 1.0f;
    float minimum = 1.0f / hud->inv_target[2];
    hud->inv_target[0] = fmaxf(minimum, 0.5f * sx) / view_w;
    hud->inv_target[1] = fmaxf(minimum, 0.5f * sy) / view_h;
}

// The counter of a real frame. `fg_armed`: frame generation is on and this Mac has it (whether or not it made frames).
static void fill_fps_hud(struct fps_hud_uniform *hud, int fg_armed)
{
    static u64 ts[64];
    static int head = 0, count = 0;
    static double disp_fps = -1.0, disp_ms = -1.0, disp_shown = -1.0;
    static u64 last_update = 0;
    static double disp_cpu = -1.0, disp_ram_gb = -1.0;
    static u64 last_sys_update = 0;
    static int have_cpu = 0;
    static u64 prev_active = 0, prev_total = 0;

    u64 now = now_ns();
    ts[head] = now;
    head = (head + 1) & 63;
    if (count < 64) count++;

    if (count >= 2 && (last_update == 0 || now - last_update >= 200000000ull)) {
        // Walk back up to ~500 ms (at least 2 samples) for a smooth live reading.
        int n = 1;
        u64 oldest = now;
        for (int i = 1; i < count; i++) {
            u64 t = ts[(head - 1 - i) & 63];
            if (now - t > 500000000ull && n >= 2) break;
            oldest = t;
            n++;
        }
        if (n >= 2 && now > oldest) {
            double dt = (double)(now - oldest) * 1e-9;
            disp_fps = (double)(n - 1) / dt;
            disp_ms = (disp_fps > 0.01) ? (1000.0 / disp_fps) : 999.9;
            // The pictures shown in the same stretch: the title's and the ones frame generation made between them.
            int made = 0;
            for (int i = 0; i < 64; i++) if (fg_shown_ts[i] > oldest && fg_shown_ts[i] <= now) made++;
            disp_shown = made ? (double)(n - 1 + made) / dt : -1.0;
            last_update = now;
        }
    }

    // The Mac's CPU (all cores, from the host's tick counts) and the program's memory (its physical footprint, the
    // figure Activity Monitor shows, Metal's buffers and textures in it), twice a second: two kernel calls.
    if (last_sys_update == 0 || now - last_sys_update >= 500000000ull) {
        last_sys_update = now;
        host_cpu_load_info_data_t cpu;
        mach_msg_type_number_t ccnt = HOST_CPU_LOAD_INFO_COUNT;
        if (host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, (host_info_t)&cpu, &ccnt) == KERN_SUCCESS) {
            u64 active = (u64)cpu.cpu_ticks[CPU_STATE_USER]
                       + (u64)cpu.cpu_ticks[CPU_STATE_SYSTEM]
                       + (u64)cpu.cpu_ticks[CPU_STATE_NICE];
            u64 total = active + (u64)cpu.cpu_ticks[CPU_STATE_IDLE];
            if (have_cpu && total > prev_total) {
                double pct = 100.0 * (double)(active - prev_active) / (double)(total - prev_total);
                if (pct < 0.0) pct = 0.0;
                if (pct > 100.0) pct = 100.0;
                disp_cpu = pct;
            }
            prev_active = active;
            prev_total = total;
            have_cpu = 1;
        }
        task_vm_info_data_t vm;
        mach_msg_type_number_t vcnt = TASK_VM_INFO_COUNT;
        if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &vcnt) == KERN_SUCCESS) {
            u64 bytes = vm.phys_footprint ? (u64)vm.phys_footprint : (u64)vm.resident_size;
            disp_ram_gb = (double)bytes / 1073741824.0;
        }
    }

    // Rows are text with '\x01' switching dim (labels, units) on and off and '\x02' frame generation's chip.
    char row0[64], row1[48], row2[48], row3[48];
    int fps_len = 4;
    if (disp_fps >= 0.0) {
        double f = disp_fps > 999.9 ? 999.9 : disp_fps;
        double m = disp_ms > 999.9 ? 999.9 : disp_ms;
        fps_len = snprintf(row0, sizeof(row0), "%4.1f", f);
        if (fps_len < 0 || fps_len > 8) fps_len = 5;
        if (disp_shown >= 0.0) {
            // Frame generation making frames ("40 FG", not "20 FPS 40 FG"): the rate the window
            // shows, on its chip in place of the title's rate, then the title's frame time.
            double g = disp_shown > 999.9 ? 999.9 : disp_shown;
            fps_len = 0;
            snprintf(row0, sizeof(row0), "\x02 %4.1f FG \x02\x01 | \x01%4.1f\x01 ms", g, m);
        } else if (fg_armed) {
            // On, but no frame made in the last half second (a menu, a loading screen, a history starting over).
            snprintf(row0 + fps_len, sizeof(row0) - (size_t)fps_len, "\x01 FPS | \x01%4.1f\x01 ms | FG idle", m);
        } else {
            snprintf(row0 + fps_len, sizeof(row0) - (size_t)fps_len, "\x01 FPS | \x01%4.1f\x01 ms", m);
        }
    } else {
        snprintf(row0, sizeof(row0), "--.-\x01 FPS | \x01--.-\x01 ms");
    }
    char cpu[8], ram[8];
    if (disp_cpu >= 0.0) snprintf(cpu, sizeof(cpu), "%3.0f%%", disp_cpu); else snprintf(cpu, sizeof(cpu), " --%%");
    if (disp_ram_gb >= 0.0) snprintf(ram, sizeof(ram), "%4.1fG", disp_ram_gb > 99.9 ? 99.9 : disp_ram_gb);
    else snprintf(ram, sizeof(ram), "--.-G");
    snprintf(row1, sizeof(row1), "\x01" "CPU\x01 %s\x01 | RAM\x01 %s", cpu, ram);

    // The pipeline queue: a session runs from the first queued pipeline until the queue has been empty for 3 s. Its rows
    // are shown while pipelines are queued and 0.75 s after (so a queue emptied and filled again does not blink). ETA
    // from the last 20 s of progress.
    static u64 sess_start = 0, sess_done0 = 0, empty_since = 0, last_busy = 0;
    static u64 rate_t[48], rate_d[48];
    static int rate_head = 0, rate_n = 0;
    static u64 rate_last = 0;
    u64 pipes_left = atomic_load_explicit(&hud_pipes_left, memory_order_relaxed);
    u64 pipes_done = atomic_load_explicit(&hud_pipes_done, memory_order_relaxed);
    if (pipes_left > 0) last_busy = now;
    int compiling = pipes_left > 0 || (last_busy > 0 && now - last_busy < 750000000ull);
    if (compiling) {
        empty_since = 0;
        if (sess_start == 0) { sess_start = now; sess_done0 = pipes_done; rate_n = 0; }
    } else if (sess_start != 0) {
        if (empty_since == 0) empty_since = now;
        else if (now - empty_since > 3000000000ull) sess_start = 0;
    }
    if (sess_start != 0 && (rate_last == 0 || now - rate_last >= 500000000ull)) {
        rate_last = now;
        rate_t[rate_head] = now; rate_d[rate_head] = pipes_done;
        rate_head = (rate_head + 1) % 48;
        if (rate_n < 48) rate_n++;
    }
    row2[0] = row3[0] = 0;
    float bar_frac = 0.0f;
    if (compiling && sess_start != 0) {
        u64 done_s = pipes_done > sess_done0 ? pipes_done - sess_done0 : 0;
        snprintf(row2, sizeof(row2), "Pipelines %llu\x01 left | \x01%llu\x01 done",
                 (unsigned long long)pipes_left, (unsigned long long)done_s);
        u64 spent = (now - sess_start) / 1000000000ull;
        double rate = 0.0;
        if (rate_n >= 4) {
            int newest = (rate_head + 47) % 48, oldest = (rate_head + 48 - rate_n) % 48;
            double dt = (double)(rate_t[newest] - rate_t[oldest]) * 1e-9;
            if (dt > 0.5 && rate_d[newest] >= rate_d[oldest]) rate = (double)(rate_d[newest] - rate_d[oldest]) / dt;
        }
        char eta[16];
        if (pipes_left == 0) snprintf(eta, sizeof(eta), "0:00");
        else if (rate > 0.01) {
            u64 s = (u64)((double)pipes_left / rate);
            if (s >= 6000) snprintf(eta, sizeof(eta), "%llu:%02llu:%02llu", s / 3600, s / 60 % 60, s % 60);
            else snprintf(eta, sizeof(eta), "%llu:%02llu", s / 60, s % 60);
        } else snprintf(eta, sizeof(eta), "--:--");
        snprintf(row3, sizeof(row3), "\x01" "spent\x01 %llu:%02llu\x01 | ETA\x01 %s",
                 (unsigned long long)(spent / 60), (unsigned long long)(spent % 60), eta);
        u64 all = done_s + pipes_left;
        bar_frac = all ? (float)((double)done_s / (double)all) : 1.0f;
    }

    memset(hud, 0, sizeof(*hud));
    const char *rows[4] = { row0, row1, row2, row3 };
    uint32_t lens[4] = { 0, 0, 0, 0 };
    for (int r = 0; r < 4; r++) {
        int dim = 0, chip = 0;
        for (const char *c = rows[r]; *c && lens[r] < 32; c++) {
            if (*c == '\x01') { dim = !dim; continue; }
            if (*c == '\x02') { chip = !chip; continue; }
            uint8_t g = hud_char_code(*c);
            if (chip) g |= 0x40;
            else if (dim || *c == '|') g |= 0x80;
            hud->chars[32u * (uint32_t)r + lens[r]++] = g;
        }
    }
    hud->count0 = lens[0];
    hud->fps_chars = (uint32_t)fps_len;
    hud->count1 = lens[1];
    hud->count2 = lens[2];
    hud->count3 = lens[3];

    uint32_t max_len = 1;
    for (int r = 0; r < 4; r++) if (lens[r] > max_len) max_len = lens[r];
    // WINMAC_METAL_HUD_SCALE=1 to 6 in half-points per glyph pixel. Default to one point.
    static float sc_env = -1.0f;
    if (sc_env < 0.0f) {
        const char *e = getenv("WINMAC_METAL_HUD_SCALE");
        int v = e ? atoi(e) : 0;
        sc_env = (v >= 1 && v <= 6) ? (float)v : 0.0f;
    }
    float sc = sc_env > 0.0f ? sc_env : 2.0f;
    float text_w = (float)(max_len * 6u - 1u);
    hud->bar_on = lens[2] > 0 ? 1u : 0u;
    hud->bar_frac = bar_frac;
    hud->bar_w = text_w;
    // Padding 5 x 3 glyph pixels; rows 10 apart; the bar ends at 41.
    float box_w = (text_w + 10.0f) * sc;
    float box_h = ((lens[2] > 0 ? 41.0f : 17.0f) + 6.0f) * sc;
    float margin = 6.0f * sc;
    hud->rect[0] = margin;
    hud->rect[1] = margin;
    hud->rect[2] = box_w;
    hud->rect[3] = box_h;
    hud->inv_target[2] = sc;
    hud->inv_target[3] = 0.0f;

    if (disp_fps < 0.0 || disp_fps >= 28.0) {
        hud->color[0] = 0.35f; hud->color[1] = 0.96f; hud->color[2] = 0.55f; hud->color[3] = 1.0f;
    } else if (disp_fps >= 20.0) {
        hud->color[0] = 1.00f; hud->color[1] = 0.82f; hud->color[2] = 0.25f; hud->color[3] = 1.0f;
    } else {
        hud->color[0] = 1.00f; hud->color[1] = 0.38f; hud->color[2] = 0.35f; hud->color[3] = 1.0f;
    }
}

// The whole Mac's GPU load (the driver's own figure, the one Activity Monitor shows) and memory in use (apps, wired and
// compressed, as Activity Monitor counts it), in percent; -1 not known. Asked for away from the presenting thread: the
// driver's statistics are a dictionary it makes for the call.
static _Atomic int hud_gpu_pct = -1, hud_sys_pct = -1;
static void hud_sample_mac(void)
{
    static _Atomic int busy;
    if (atomic_exchange(&busy, 1)) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        int gpu = -1, sys = -1;
        io_iterator_t it = 0;
        if (IOServiceGetMatchingServices(MACH_PORT_NULL, IOServiceMatching("IOAccelerator"), &it) == KERN_SUCCESS) {
            io_object_t s;
            while ((s = IOIteratorNext(it))) {
                CFTypeRef stats = IORegistryEntryCreateCFProperty(s, CFSTR("PerformanceStatistics"), kCFAllocatorDefault, 0);
                if (stats && CFGetTypeID(stats) == CFDictionaryGetTypeID()) {
                    CFTypeRef v = CFDictionaryGetValue(stats, CFSTR("Device Utilization %"));
                    int pct;
                    if (v && CFGetTypeID(v) == CFNumberGetTypeID() && CFNumberGetValue(v, kCFNumberIntType, &pct) && pct > gpu)
                        gpu = pct > 100 ? 100 : pct;
                }
                if (stats) CFRelease(stats);
                IOObjectRelease(s);
            }
            IOObjectRelease(it);
        }
        vm_statistics64_data_t vm;
        mach_msg_type_number_t n = HOST_VM_INFO64_COUNT;
        mach_port_t host = mach_host_self();
        uint64_t total = 0;
        size_t len = sizeof total;
        if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm, &n) == KERN_SUCCESS
            && !sysctlbyname("hw.memsize", &total, &len, NULL, 0) && total) {
            u64 apps = vm.internal_page_count > vm.purgeable_count ? vm.internal_page_count - vm.purgeable_count : 0;
            u64 used = (apps + vm.wire_count + vm.compressor_page_count) * (u64)vm_kernel_page_size;
            sys = used >= total ? 100 : (int)(100.0 * (double)used / (double)total + 0.5);
        }
        mach_port_deallocate(mach_task_self(), host);
        atomic_store(&hud_gpu_pct, gpu);
        atomic_store(&hud_sys_pct, sys);
        atomic_store(&busy, 0);
    });
}
