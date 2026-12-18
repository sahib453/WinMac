// The detailed counter (WINMAC_METAL_FPS_OVERLAY=detail, or F10 > Frame-rate counter > detail): where a frame's time
// goes, for a screenshot to say what to work on. Part of tools/macos/metal-bridge.sh, after its counters; the text is
// drawn twice a second by the processor on a queue of its own and shown as one of the layer's panels. What is per frame
// is a mean over the last report (5 s) of the encoders' GPU times and of the command counters, which this mode turns on.
#pragma once
#import <CoreText/CoreText.h>
#include <sys/resource.h>

enum { DT_PROGRAMS = 7, DT_PASSES = 3, DT_FRAMES = 1024, DT_NAMES = 4096 };

struct detail_gpu {
    double ms[2], secs;
    u64 enc[2], calls[2], frames;
    struct { u64 pipe, calls, enc, mixed; double ms; uint32_t g[3], t[3]; } top[DT_PROGRAMS];
    struct { uint32_t w, h; u64 passes, draws; double ms; } pass[DT_PASSES];
};
struct detail_cpu { u64 frames, compute, blit, splits, barriers, dispatches, tail, clamps, copies, uploads; };

static os_unfair_lock detail_lock = OS_UNFAIR_LOCK_INIT;
static struct detail_gpu detail_gpu;   // under detail_lock, as all below
static struct detail_cpu detail_cpu;
static u64 detail_at[DT_FRAMES];       // when each real frame was presented
static unsigned detail_n;
static id<MTLTexture> detail_tex;
static _Atomic u64 detail_frames, detail_render, detail_output;
static struct { u64 pipe; char name[56]; } detail_names[DT_NAMES];

// A pipeline's program, told by the PE side when it makes one.
static void detail_name(u64 pipe, const char *name, size_t len)
{
    if (!pipe) return;
    os_unfair_lock_lock(&detail_lock);
    unsigned at = (unsigned)((pipe >> 4) * 0x9E3779B1u) % DT_NAMES;
    for (unsigned i = 0; i < DT_NAMES; i++, at = (at + 1) % DT_NAMES) {
        if (detail_names[at].pipe && detail_names[at].pipe != pipe) continue;
        detail_names[at].pipe = pipe;
        if (len > sizeof detail_names[at].name - 1) len = sizeof detail_names[at].name - 1;
        memcpy(detail_names[at].name, name, len);
        detail_names[at].name[len] = 0;
        break;
    }
    os_unfair_lock_unlock(&detail_lock);
}

static const char *detail_named(u64 pipe) // under detail_lock
{
    unsigned at = (unsigned)((pipe >> 4) * 0x9E3779B1u) % DT_NAMES;
    for (unsigned i = 0; i < DT_NAMES && detail_names[at].pipe; i++, at = (at + 1) % DT_NAMES)
        if (detail_names[at].pipe == pipe) return detail_names[at].name;
    return NULL;
}

static void detail_set_gpu(struct detail_gpu g)
{
    static u64 last;
    u64 f = atomic_load(&detail_frames);
    os_unfair_lock_lock(&detail_lock);
    g.frames = f - last; last = f;
    detail_gpu = g;
    os_unfair_lock_unlock(&detail_lock);
}

static void detail_set_cpu(struct detail_cpu c)
{
    static u64 last;
    u64 f = atomic_load(&detail_frames);
    os_unfair_lock_lock(&detail_lock);
    c.frames = f - last; last = f;
    detail_cpu = c;
    os_unfair_lock_unlock(&detail_lock);
}

struct detail_pace { double fps, shown, ms, low1, low01, longest; unsigned n; float bar[160]; };
static int detail_longer(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? 1 : x > y ? -1 : 0; }
// The rate over the last second, and over all frames kept the mean of the slowest hundredth and thousandth.
static struct detail_pace detail_pace(const u64 *at, unsigned n, u64 now)
{
    struct detail_pace p = {0};
    unsigned have = n < DT_FRAMES ? n : DT_FRAMES;
    if (have < 2) return p;
    double ms[DT_FRAMES], sum = 0;
    unsigned m = have - 1, recent = 0;
    for (unsigned i = 0; i < m; i++) { // newest first
        u64 a = at[(n - 1 - i) % DT_FRAMES], b = at[(n - 2 - i) % DT_FRAMES];
        ms[i] = (double)(a - b) / 1e6;
        if (i < 160) p.bar[i] = (float)ms[i];
        if (!recent || now - b <= 1000000000ull) { sum += ms[i]; recent++; }
    }
    p.n = m;
    p.ms = sum / recent;
    p.fps = p.ms > 0 ? 1000.0 / p.ms : 0;
    qsort(ms, m, sizeof *ms, detail_longer);
    p.longest = ms[0];
    unsigned k1 = (m + 99) / 100, k01 = (m + 999) / 1000;
    for (unsigned i = 0; i < k1; i++) p.low1 += ms[i] / k1;
    for (unsigned i = 0; i < k01; i++) p.low01 += ms[i] / k01;
    return p;
}

// The program's processor time in cores, and its busiest thread.
static void detail_threads(double *cores, double *busiest, char *name, size_t len)
{
    static u64 last_cpu, last_at; // the one drawing at a time
    struct rusage ru;
    getrusage(RUSAGE_SELF, &ru);
    u64 cpu = (u64)(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) * 1000000ull + (u64)(ru.ru_utime.tv_usec + ru.ru_stime.tv_usec), now = now_ns();
    *cores = last_at && now > last_at ? (double)(cpu - last_cpu) * 1000.0 / (double)(now - last_at) : 0;
    last_cpu = cpu; last_at = now;
    *busiest = 0;
    name[0] = 0;
    thread_act_array_t list;
    mach_msg_type_number_t n;
    if (task_threads(mach_task_self(), &list, &n) != KERN_SUCCESS) return;
    for (mach_msg_type_number_t i = 0; i < n; i++) {
        thread_extended_info_data_t e;
        mach_msg_type_number_t c = THREAD_EXTENDED_INFO_COUNT;
        if (thread_info(list[i], THREAD_EXTENDED_INFO, (thread_info_t)&e, &c) == KERN_SUCCESS) {
            double pct = 100.0 * e.pth_cpu_usage / TH_USAGE_SCALE;
            if (pct > *busiest) { *busiest = pct; snprintf(name, len, "%s", e.pth_name); }
        }
        mach_port_deallocate(mach_task_self(), list[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)list, n * sizeof *list);
}

struct detail_line { char left[64], right[96]; uint32_t color; int bar; }; // bar: of the GPU time, in thousandths
#define DT_GREY 0x9AA3AEu
#define DT_WHITE 0xE8ECF2u
#define DT_GOOD 0x59F58Cu
#define DT_WARN 0xFFD140u
#define DT_BAD 0xFF6159u
#define DT_HOT 0xFF9A4Du
#define DT_COOL 0x5FD0FFu

static void detail_text(CGContextRef c, CTFontRef font, const char *s, uint32_t color, CGFloat x, CGFloat y, int right)
{
    CGColorRef col = CGColorCreateSRGB((color >> 16) / 255.0, (color >> 8 & 255) / 255.0, (color & 255) / 255.0, 1);
    NSDictionary *at = @{ (id)kCTFontAttributeName: (__bridge id)font, (id)kCTForegroundColorAttributeName: (__bridge id)col };
    NSString *str = [NSString stringWithUTF8String:s] ?: @"?";
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)[[NSAttributedString alloc] initWithString:str attributes:at]);
    if (right) x -= CTLineGetTypographicBounds(line, NULL, NULL, NULL);
    CGContextSetTextPosition(c, x, y);
    CTLineDraw(line, c);
    CFRelease(line);
    CGColorRelease(col);
}

static void detail_rect(CGContextRef c, uint32_t color, CGFloat x, CGFloat y, CGFloat w, CGFloat h)
{
    CGContextSetRGBFillColor(c, (color >> 16) / 255.0, (color >> 8 & 255) / 255.0, (color & 255) / 255.0, 1);
    CGContextFillRect(c, CGRectMake(x, y, w, h));
}

// What the switches of this run are, as short as a screenshot can say it.
static void detail_switches(char *out, size_t len)
{
    static const char *const names[][2] = {
        { "WINMAC_APPLE78", "profile" }, { "WINMAC_METAL_DIRECT_INDIRECT_COMPUTE", "indirect" },
        { "WINMAC_SHADER_CLEAN", "clean" }, { "WINMAC_FAST_MATH", "math" }, { "WINMAC_METAL_RT", "rt" }, { "WINMAC_SET", "set" },
    };
    size_t n = 0;
    out[0] = 0;
    for (size_t i = 0; i < sizeof names / sizeof *names; i++) {
        const char *v = getenv(names[i][0]);
        if (v && *v && n < len - 1) n += (size_t)snprintf(out + n, len - n, "%s%s=%.12s", n ? " " : "", names[i][1], v);
    }
}

static id<MTLTexture> detail_draw(const struct detail_pace *p, const struct detail_line *rows, int n, u64 target_h)
{
    // Text a 48th of the picture's height, 11 to 26 pixels.
    CGFloat size = fmin(26, fmax(11, (double)target_h / 56)), lh = ceil(size * 1.32), pad = ceil(size * 0.7);
    CTFontRef font = CTFontCreateWithName(CFSTR("Menlo"), size, NULL), big = CTFontCreateWithName(CFSTR("Menlo-Bold"), size * 1.9, NULL);
    CGFloat graph = ceil(size * 2.6), head = ceil(size * 2.3);
    size_t w = (size_t)ceil(size * 30.5 + 2 * pad), h = (size_t)(pad * 2 + head + graph + lh * n + size * 0.4), row = w * 4;
    NSMutableData *px = [NSMutableData dataWithLength:row * h];
    CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(px.mutableBytes, w, h, 8, row, rgb, kCGImageAlphaPremultipliedFirst | (CGBitmapInfo)kCGBitmapByteOrder32Little);
    id<MTLTexture> t = nil;
    if (c) {
        CGFloat W = (CGFloat)w, y = (CGFloat)h - pad;
        detail_rect(c, 0x0B0D11, 0, 0, W, (CGFloat)h);
        char s[64];
        uint32_t pace = p->fps >= 28 ? DT_GOOD : p->fps >= 20 ? DT_WARN : DT_BAD;
        snprintf(s, sizeof s, "%.1f fps", p->fps);
        detail_text(c, big, s, pace, pad, y - size * 1.5, 0);
        if (p->shown > p->fps) {
            snprintf(s, sizeof s, "(%.0f)", p->shown); // With the frames frame generation made.
            detail_text(c, font, s, DT_GOOD, pad + size * 1.16 * 10, y - size * 1.5, 0);
        }
        snprintf(s, sizeof s, "%.1f ms", p->ms);
        detail_text(c, font, s, DT_HOT, W - pad, y - size * 1.5, 1);
        y -= head + graph;
        // The last frames, newest on the right; the top is 2.5 times the mean.
        CGFloat bw = (W - 2 * pad) / 160, top = p->ms > 0 ? p->ms * 2.5 : 1;
        detail_rect(c, 0x171B22, pad, y, W - 2 * pad, graph - size * 0.4);
        for (int i = 0; i < 160 && i < (int)p->n; i++) {
            CGFloat v = fmin(1, p->bar[i] / top);
            detail_rect(c, p->bar[i] > p->ms * 1.5 ? DT_BAD : DT_HOT, W - pad - bw * (i + 1), y, bw * 0.8, v * (graph - size * 0.4));
        }
        for (int i = 0; i < n; i++) {
            y -= lh;
            if (rows[i].bar > 0) detail_rect(c, 0x3A2A1C, pad, y - size * 0.28, (W - 2 * pad) * fmin(1, rows[i].bar / 1000.0), lh);
            detail_text(c, font, rows[i].left, rows[i].color == DT_GREY ? DT_GREY : rows[i].bar > 0 ? DT_WHITE : DT_GREY, pad, y, 0);
            detail_text(c, font, rows[i].right, rows[i].color, W - pad, y, 1);
        }
        CGContextFlush(c);
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead;
        d.storageMode = MTLStorageModeShared;
        t = [device newTextureWithDescriptor:d];
        [t replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:px.bytes bytesPerRow:row];
        CGContextRelease(c);
    }
    CGColorSpaceRelease(rgb);
    CFRelease(font); CFRelease(big);
    return t;
}

static void detail_update(u64 target_h)
{
    static struct detail_line r[48]; // the one drawing at a time
    static u64 last_gpu, last_frames, last_swap, last_ns, last_said;
    int n = 0;
#define ROW(color_, bar_, left_, ...) do { if (n < 48) { r[n].color = (color_); r[n].bar = (bar_); \
        snprintf(r[n].left, sizeof r[n].left, "%s", left_); snprintf(r[n].right, sizeof r[n].right, __VA_ARGS__); n++; } } while (0)
    u64 now = now_ns(), at[DT_FRAMES], gpu_ns = gpu_word ? atomic_load(gpu_word) : 0, frames = atomic_load(&detail_frames);
    os_unfair_lock_lock(&detail_lock);
    memcpy(at, detail_at, sizeof at);
    unsigned count = detail_n;
    struct detail_gpu g = detail_gpu;
    struct detail_cpu c = detail_cpu;
    char names[DT_PROGRAMS][56];
    for (int i = 0; i < DT_PROGRAMS; i++) {
        const char *s = g.top[i].pipe ? detail_named(g.top[i].pipe) : NULL;
        if (s && *s) snprintf(names[i], sizeof names[i], "%s", s);
        else snprintf(names[i], sizeof names[i], "%ux%ux%u at %#llx", g.top[i].t[0], g.top[i].t[1], g.top[i].t[2], (unsigned long long)g.top[i].pipe);
    }
    os_unfair_lock_unlock(&detail_lock);
    struct detail_pace p = detail_pace(at, count, now);
    int made = 0;
    for (int i = 0; i < 64; i++) { u64 t = fg_shown_ts[i]; made += t <= now && now - t <= 1000000000ull; }
    if (made) p.shown = p.fps + made;
    double secs = last_ns ? (double)(now - last_ns) / 1e9 : 0, gpu_ms = frames > last_frames ? (double)(gpu_ns - last_gpu) / 1e6 / (double)(frames - last_frames) : 0;

    u64 in = atomic_load(&detail_render), out = atomic_load(&detail_output);
    ROW(DT_HOT, 0, "Render", "%llu×%llu → %llu×%llu", in >> 32, in & 0xffffffff, out >> 32, out & 0xffffffff);
    ROW(DT_WHITE, 0, "1% low", "%.1f fps %7.1f ms", p.low1 > 0 ? 1000 / p.low1 : 0, p.low1);
    ROW(DT_WHITE, 0, "0.1% low", "%.1f fps %7.1f ms", p.low01 > 0 ? 1000 / p.low01 : 0, p.low01);
    ROW(DT_WHITE, 0, "longest", "%.1f ms", p.longest);

    int pct = atomic_load(&hud_gpu_pct);
    ROW(pct >= 90 ? DT_BAD : DT_HOT, 0, "GPU", "%d%%   %.1f ms/frame", pct < 0 ? 0 : pct, gpu_ms);
    double f = g.frames ? (double)g.frames : 1, all = (g.ms[0] + g.ms[1]) / f;
    if (g.frames) {
        double top = gpu_ms > all ? gpu_ms : all;
        if (top <= 0) top = 1;
#define OF(x) ((int)(1000 * (x) / top))
        ROW(DT_HOT, OF(g.ms[0] / f), " compute", "%.1f ms %5.0f enc %5.0f disp", g.ms[0] / f, g.enc[0] / f, g.calls[0] / f);
        ROW(DT_HOT, OF(g.ms[1] / f), " render", "%.1f ms %5.0f pass %5.0f draw", g.ms[1] / f, g.enc[1] / f, g.calls[1] / f);
        if (gpu_ms > all) ROW(DT_HOT, OF(gpu_ms - all), " MetalFX, copies, rest", "%.1f ms", gpu_ms - all);
        for (int i = 0; i < DT_PROGRAMS; i++) if (g.top[i].ms > 0) {
            char l[64];
            snprintf(l, sizeof l, " %.34s%s", names[i], g.top[i].mixed ? " +" : "");
            ROW(DT_COOL, OF(g.top[i].ms / f), l, "%.2f ms %4.0f×", g.top[i].ms / f, g.top[i].calls / f);
        }
        for (int i = 0; i < DT_PASSES; i++) if (g.pass[i].ms > 0) {
            char l[64];
            snprintf(l, sizeof l, " passes %u×%u", g.pass[i].w, g.pass[i].h);
            ROW(DT_COOL, OF(g.pass[i].ms / f), l, "%.2f ms %4.0f× %5.0f draw", g.pass[i].ms / f, g.pass[i].passes / f, g.pass[i].draws / f);
        }
#undef OF
    } else ROW(DT_GREY, 0, " encoder times", "after 5 s");
    if (c.frames) {
        f = (double)c.frames;
        ROW(DT_WHITE, 0, "encoders", "%.0f compute %.0f blit", c.compute / f, c.blit / f);
        ROW(c.splits / f > 50 ? DT_BAD : DT_WHITE, 0, " ended for indirect args", "%.0f", c.splits / f);
        ROW(DT_WHITE, 0, " clamps, barriers", "%.0f  %.0f (%.0f spared)", c.clamps / f, c.barriers / f, c.tail / f);
        ROW(DT_WHITE, 0, " copies", "%.0f", c.copies / f);
    }

    double cores, busiest;
    char tn[64];
    detail_threads(&cores, &busiest, tn, sizeof tn);
    ROW(DT_HOT, 0, "CPU", "%.1f of %ld cores", cores, (long)NSProcessInfo.processInfo.activeProcessorCount);
    char l[96];
    snprintf(l, sizeof l, "busiest thread %.18s", tn);
    ROW(busiest >= 90 ? DT_BAD : DT_HOT, 0, l, "%.0f%%", busiest);

    task_vm_info_data_t vm;
    mach_msg_type_number_t vn = TASK_VM_INFO_COUNT;
    double ram = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &vn) == KERN_SUCCESS ? (double)vm.phys_footprint / 1073741824.0 : 0;
    ROW(DT_HOT, 0, "RAM", "game %.1f GB   Mac %d%%", ram, atomic_load(&hud_sys_pct));
    ROW(DT_HOT, 0, "Metal", "%.1f of %.1f GB", device.currentAllocatedSize / 1073741824.0, device.recommendedMaxWorkingSetSize / 1073741824.0);
    ROW(DT_WHITE, 0, " textures, buffers, title", "%.1f  %.1f  %.1f GB", mem_tex / 1073741824.0, mem_buf / 1073741824.0, mem_wrap / 1073741824.0);
    struct xsw_usage sw = {0};
    size_t sl = sizeof sw;
    sysctlbyname("vm.swapusage", &sw, &sl, NULL, 0);
    vm_statistics64_data_t vs;
    mach_msg_type_number_t vc = HOST_VM_INFO64_COUNT;
    mach_port_t host = mach_host_self();
    u64 swap = last_swap;
    if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vs, &vc) == KERN_SUCCESS) swap = (vs.swapins + vs.swapouts) * (u64)vm_kernel_page_size;
    mach_port_deallocate(mach_task_self(), host);
    double rate = secs > 0 ? (double)(swap - last_swap) / 1048576.0 / secs : 0;
    int level = 0;
    sl = sizeof level;
    sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &sl, NULL, 0);
    ROW(rate > 5 ? DT_BAD : DT_WHITE, 0, "swap", "%.1f GB   %.0f MB/s", (double)sw.xsu_used / 1073741824.0, rate);
    static const char *const heat[] = { "normal", "fair", "serious", "critical" };
    long th = NSProcessInfo.processInfo.thermalState;
    ROW(level > 1 || th > 1 ? DT_BAD : DT_WHITE, 0, "pressure, heat", "%s, %s%s", level >= 4 ? "critical" : level >= 2 ? "warning" : "normal",
        heat[th >= 0 && th < 4 ? th : 0], NSProcessInfo.processInfo.lowPowerModeEnabled ? ", low power mode" : "");
    ROW(DT_WHITE, 0, "pipelines", "%llu left  %llu made", (unsigned long long)atomic_load(&hud_pipes_left), (unsigned long long)atomic_load(&hud_pipes_done));
    char sw_text[256];
    detail_switches(sw_text, sizeof sw_text);
    ROW(DT_GREY, 0, device.name.UTF8String ?: "GPU", "%s", "");
    // Two rows of the switches at most, broken at a space.
    for (char *s = sw_text; *s && n < 47;) {
        size_t len = strlen(s), cut = len;
        if (len > 48) {
            cut = 48;
            while (cut && s[cut] != ' ') cut--;
            if (!cut) cut = 48;
        }
        char part[64];
        snprintf(part, sizeof part, "%.*s", (int)cut, s);
        ROW(DT_GREY, 0, part, "%s", "");
        s += cut;
        while (*s == ' ') s++;
    }
#undef ROW
    last_gpu = gpu_ns; last_frames = frames; last_swap = swap; last_ns = now;
    id<MTLTexture> t = detail_draw(&p, r, n, target_h);
    os_unfair_lock_lock(&detail_lock);
    detail_tex = t;
    os_unfair_lock_unlock(&detail_lock);
    // The same in the log, every 10 s, for a run without a screenshot.
    if (now - last_said > 10000000000ull) {
        last_said = now;
        fprintf(stderr, "winmac_metal: detail: %.1f fps, %.1f ms\n", p.fps, p.ms);
        for (int i = 0; i < n; i++) fprintf(stderr, "winmac_metal: detail: %-40s %s\n", r[i].left, r[i].right);
    }
}

// A real frame goes to the window (presenting thread).
static void detail_frame(u64 target_h)
{
    static u64 last;
    static _Atomic int busy;
    u64 now = now_ns();
    atomic_fetch_add(&detail_frames, 1);
    os_unfair_lock_lock(&detail_lock);
    detail_at[detail_n++ % DT_FRAMES] = now;
    os_unfair_lock_unlock(&detail_lock);
    if (now - last < 500000000ull || atomic_exchange(&busy, 1)) return;
    last = now;
    hud_sample_mac();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool { detail_update(target_h); }
        atomic_store(&busy, 0);
    });
}

static id<MTLTexture> detail_picture(void)
{
    os_unfair_lock_lock(&detail_lock);
    id<MTLTexture> t = detail_tex;
    os_unfair_lock_unlock(&detail_lock);
    return t;
}
