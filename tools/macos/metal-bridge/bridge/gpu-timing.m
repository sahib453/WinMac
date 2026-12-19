// GPU time per encoder (WINMAC_METAL_GPU_TIMES).
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

static id<MTLCounterSet> gt_set;
// WINMAC_METAL_GPU_TIMES=1: GPU timestamps at the start and end of every
// compute and render encoder, summed per kind and printed every 5 s with the
// five longest encoders (their dispatch or draw count, the first dispatch's
// groups and threads, a pass's size). For finding what the GPU time is spent
// on; off by default (a counter sample buffer is made for every submission).
#define GT_MAX 1024
struct gt_rec { uint32_t kind, calls, w, h, gx, gy, gz, tx, ty, tz; u64 pipe; uint32_t pipes; u64 last_pipe;
                // What was encoded untimed since the encoder ahead: buffer copies, fills, texture copies (uploads, downloads), and the buffers' bytes.
                uint32_t pre_copies, pre_fills, pre_tex; u64 pre_bytes; };
static int gt_env_level(void)
{
    static int lvl = -1;
    if (lvl < 0) {
        const char *e = getenv("WINMAC_METAL_GPU_TIMES");
        lvl = (e && e[0]) ? atoi(e) : 0;
        if (lvl < 0) lvl = 0;
    }
    return lvl;
}
static int gt_enabled(void)
{
    static int on = -1;
    if (on < 0) {
        on = 0;
        if (gt_env_level() > 0 && [device supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary]) {
            for (id<MTLCounterSet> cs in device.counterSets)
                if ([cs.name isEqualToString:MTLCommonCounterSetTimestamp]) { gt_set = cs; on = 1; }
        }
        fprintf(stderr, "winmac_metal: GPU timestamps per encoder %s\n", on ? "on" : "off (WINMAC_METAL_GPU_TIMES unset or not supported)");
    }
    return on;
}
static os_unfair_lock gt_lock = OS_UNFAIR_LOCK_INIT;
static struct {
    int clock_set; u64 cpu0, gpu0; double ns_per_tick;
    double ms[2]; u64 enc[2], calls[2], submits, last_ns;
    double top_ms[5]; struct gt_rec top[5];
    // Render passes summed per size (the top five hide how many small ones add up).
    struct { uint32_t w, h; u64 passes, draws; double ms; } sz[12];
    // Compute encoders summed by their first pipeline: encoders, dispatches, those with more than one pipeline, ms.
    struct { u64 pipe, enc, calls, mixed; double ms; uint32_t gx, gy, gz, tx, ty, tz; } pp[2048];
} gt;
static void gt_account_timestamps(const uint64_t *t, const struct gt_rec *rec, int n, int raw_ticks)
{
    if (!t || n <= 0) return;
    MTLTimestamp cpu = 0, gpu = 0;
    if (!raw_ticks) [device sampleTimestamps:&cpu gpuTimestamp:&gpu];
    os_unfair_lock_lock(&gt_lock);
    double ns_per_tick = 0;
    if (raw_ticks) {
        static double gt_mtl4_ns_per_tick = 0;
        if (gt_mtl4_ns_per_tick <= 0) {
            if (@available(macOS 26.0, *)) {
                if ([device respondsToSelector:@selector(queryTimestampFrequency)]) {
                    uint64_t freq = [device queryTimestampFrequency];
                    if (freq > 0) gt_mtl4_ns_per_tick = 1e9 / (double)freq;
                }
            }
        }
        ns_per_tick = gt_mtl4_ns_per_tick > 0 ? gt_mtl4_ns_per_tick : gt.ns_per_tick;
    } else {
        if (!gt.clock_set) { gt.clock_set = 1; gt.cpu0 = cpu; gt.gpu0 = gpu; }
        else if (cpu > gt.cpu0 + 200000000ull && gpu > gt.gpu0) {
            gt.ns_per_tick = (double)(cpu - gt.cpu0) / (double)(gpu - gt.gpu0);
        }
        ns_per_tick = gt.ns_per_tick;
    }
    if (ns_per_tick > 0) {
        // WINMAC_METAL_GPU_TIMES=4: every encoder of a submission with its start and length on the GPU's clock, in
        // the order encoded, and what was encoded untimed ahead of it, for four submissions of 60 encoders or more
        // (the 300th, 600th, 900th and 1,200th). For seeing whose time an interval is: the encoders run one after
        // another, each starting where the one ahead ended.
        { static int line_on = -1; static unsigned seen;
          if (line_on < 0) { const char *e = getenv("WINMAC_METAL_GPU_TIMES"); line_on = e && atoi(e) == 4; }
          if (line_on && n >= 60) {
              unsigned k = ++seen;
              if (k == 300 || k == 600 || k == 900 || k == 1200) {
                  uint64_t base = ~0ull;
                  double sum = 0, hi = 0;
                  for (int j = 0; j < n; j++) { uint64_t a = t[2 * j], b = t[2 * j + 1]; if (!a || a == ~0ull || b == ~0ull || b < a) continue;
                      sum += (double)(b - a); if (a < base) base = a; if ((double)b > hi) hi = (double)b; }
                  fprintf(stderr, "winmac_metal: timeline %u: %d encoders in the submission, their times add up to %.2f ms, first start to last end %.2f ms\n",
                          k, n, sum * ns_per_tick / 1e6, (hi - (double)base) * ns_per_tick / 1e6);
                  for (int j = 0; j < n; j++) {
                      uint64_t a = t[2 * j], b = t[2 * j + 1];
                      if (rec[j].pre_copies || rec[j].pre_fills || rec[j].pre_tex)
                          fprintf(stderr, "winmac_metal:     untimed ahead of %d: %u buffer copies, %u fills (%.2f MiB together), %u texture copies\n",
                                  j, rec[j].pre_copies, rec[j].pre_fills, (double)rec[j].pre_bytes / 1048576.0, rec[j].pre_tex);
                      if (!a || a == ~0ull || b == ~0ull) { fprintf(stderr, "winmac_metal:   %d: no sample\n", j); continue; }
                      double at = ((double)a - (double)base) * ns_per_tick / 1e3, len = ((double)b - (double)a) * ns_per_tick / 1e3;
                      if (rec[j].kind == 0) fprintf(stderr, "winmac_metal:   %d: compute start %.0f us, %.0f us long, %u dispatches, first %ux%ux%u of %ux%ux%u, pipeline %#llx\n",
                                                    j, at, len, rec[j].calls, rec[j].gx, rec[j].gy, rec[j].gz, rec[j].tx, rec[j].ty, rec[j].tz, rec[j].pipe);
                      else fprintf(stderr, "winmac_metal:   %d: render %ux%u start %.0f us, %.0f us long, %u draws\n", j, rec[j].w, rec[j].h, at, len, rec[j].calls);
                  }
              }
          } }
        for (int i = 0; i < n; i++) {
            uint64_t a = t[2 * i], b = t[2 * i + 1];
            if (a == ~0ull || b == ~0ull || b < a) continue;
            double ms = (double)(b - a) * ns_per_tick / 1e6;
            int k = rec[i].kind;
            gt.ms[k] += ms; gt.enc[k]++; gt.calls[k] += rec[i].calls;
            if (k == 1) {
                int b = -1;
                for (int j = 0; j < 12; j++) if (gt.sz[j].passes && gt.sz[j].w == rec[i].w && gt.sz[j].h == rec[i].h) { b = j; break; }
                if (b < 0) for (int j = 0; j < 12; j++) if (!gt.sz[j].passes) { b = j; gt.sz[j].w = rec[i].w; gt.sz[j].h = rec[i].h; break; }
                if (b >= 0) { gt.sz[b].passes++; gt.sz[b].draws += rec[i].calls; gt.sz[b].ms += ms; }
            }
            if (k == 0 && rec[i].pipe) {
                int b = -1;
                for (unsigned j = 0, at = (unsigned)((rec[i].pipe >> 4) * 0x9E3779B1u) & 2047; j < 2048; j++, at = (at + 1) & 2047) {
                    // A mixed encoder's first pipeline does not own its whole time.
                    // Keep separate rows so an unsplit run still has usable samples.
                    if (!gt.pp[at].pipe || (gt.pp[at].pipe == rec[i].pipe &&
                        (gt.pp[at].mixed != 0) == (rec[i].pipes > 1))) { b = (int)at; break; }
                }
                if (b >= 0) {
                    if (!gt.pp[b].pipe) { gt.pp[b].pipe = rec[i].pipe; gt.pp[b].gx = rec[i].gx; gt.pp[b].gy = rec[i].gy; gt.pp[b].gz = rec[i].gz;
                                          gt.pp[b].tx = rec[i].tx; gt.pp[b].ty = rec[i].ty; gt.pp[b].tz = rec[i].tz; }
                    gt.pp[b].enc++; gt.pp[b].calls += rec[i].calls; gt.pp[b].ms += ms; if (rec[i].pipes > 1) gt.pp[b].mixed++;
                }
            }
            int worst = 0;
            for (int j = 1; j < 5; j++) if (gt.top_ms[j] < gt.top_ms[worst]) worst = j;
            if (ms > gt.top_ms[worst]) { gt.top_ms[worst] = ms; gt.top[worst] = rec[i]; }
        }
    }
    gt.submits++;
    u64 now = now_ns();
    if (now - gt.last_ns > 5000000000ull) {
        if (gt.last_ns) {
            fprintf(stderr, "winmac_metal: gpu times (5 s, %llu submits): compute %.0f ms in %llu encoders (%llu dispatches), render %.0f ms in %llu passes (%llu draws)\n",
                    gt.submits, gt.ms[0], gt.enc[0], gt.calls[0], gt.ms[1], gt.enc[1], gt.calls[1]);
            for (int j = 0; j < 5; j++) {
                const struct gt_rec *r = &gt.top[j];
                if (gt.top_ms[j] <= 0) continue;
                if (r->kind == 0) fprintf(stderr, "winmac_metal:   %6.2f ms compute, %u dispatches, first %ux%ux%u groups of %ux%ux%u, first pipeline %#llx\n", gt.top_ms[j], r->calls, r->gx, r->gy, r->gz, r->tx, r->ty, r->tz, r->pipe);
                else fprintf(stderr, "winmac_metal:   %6.2f ms render %ux%u, %u draws\n", gt.top_ms[j], r->w, r->h, r->calls);
            }
        }
        if (gt.last_ns) {
            char line[400]; int n = snprintf(line, sizeof line, "winmac_metal: render passes by size (5 s):");
            for (int j = 0; j < 12; j++) if (gt.sz[j].passes && n < (int)sizeof line - 70)
                n += snprintf(line + n, sizeof line - n, " %ux%u %llu passes %llu draws %.0f ms;", gt.sz[j].w, gt.sz[j].h, gt.sz[j].passes, gt.sz[j].draws, gt.sz[j].ms);
            fprintf(stderr, "%s\n", line);
        }
        if (gt.last_ns) {
            // The forty first pipelines whose encoders took most, for telling which programs the compute time is
            // (WINMAC_METAL_GPU_TIMES_ROWS=<n>: that many, and tenths of a millisecond, for a program far down).
            static int gt_rows = 0;
            if (!gt_rows) { const char *v = getenv("WINMAC_METAL_GPU_TIMES_ROWS"); gt_rows = v && atoi(v) > 0 ? atoi(v) : 40; }
            for (int shown = 0; shown < gt_rows; shown++) {
                int best = -1;
                for (int j = 0; j < 2048; j++) if (gt.pp[j].pipe && (best < 0 || gt.pp[j].ms > gt.pp[best].ms)) best = j;
                if (best < 0 || gt.pp[best].ms <= 0) break;
                fprintf(stderr, "winmac_metal:   by pipeline %#llx: %.*f ms in %llu encoders (%llu with other pipelines too), %llu dispatches, first %ux%ux%u groups of %ux%ux%u\n",
                        gt.pp[best].pipe, gt_rows == 40 ? 0 : 1, gt.pp[best].ms, gt.pp[best].enc, gt.pp[best].mixed, gt.pp[best].calls,
                        gt.pp[best].gx, gt.pp[best].gy, gt.pp[best].gz, gt.pp[best].tx, gt.pp[best].ty, gt.pp[best].tz);
                gt.pp[best].ms = 0;
            }
        }
        memset(gt.pp, 0, sizeof gt.pp);
        memset(gt.sz, 0, sizeof gt.sz);
        memset(gt.ms, 0, sizeof gt.ms); memset(gt.enc, 0, sizeof gt.enc); memset(gt.calls, 0, sizeof gt.calls);
        memset(gt.top_ms, 0, sizeof gt.top_ms); gt.submits = 0; gt.last_ns = now;
    }
    os_unfair_lock_unlock(&gt_lock);
}
static void gt_account(id<MTLCounterSampleBuffer> sb, const struct gt_rec *rec, int n)
{
    NSData *data = [sb resolveCounterRange:NSMakeRange(0, 2 * (NSUInteger)n)];
    if (!data || data.length < 16 * (NSUInteger)n) return;
    gt_account_timestamps((const uint64_t *)data.bytes, rec, n, 0);
}
