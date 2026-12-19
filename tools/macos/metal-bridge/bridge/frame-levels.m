// Measures of presented frames: grey levels, pass counts and captures of a present.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// mac: WINMAC_METAL_FRAME_LEVELS=1, a measure: each presented frame's picture (the title's plane, without the
// counter or panels) is drawn at 320x180 and read back; its mean grey level (0 to 255, x10) and its count of pixels
// at 250 or over (a lamp's bloom) go to the log, 60 frames a line:
//   winmac_metal: frame levels t=<unix s of the line> n=60 m=<mean,...> w=<white,...>
// so flashing can be counted from the game's own frames whatever is in front of the window. With
// WINMAC_METAL_FRAME_SHOTS=<folder> every 250th of those small pictures is also written there (levels-<n>.ppm).
enum { LV_W = 320, LV_H = 180, LV_RING = 4, LV_LINE = 60 };
static id<MTLTexture> lv_tex[LV_RING];
static id<MTLBuffer> lv_buf[LV_RING];
static u64 lv_next;
static os_unfair_lock lv_lock = OS_UNFAIR_LOCK_INIT;
static unsigned lv_mean[LV_LINE], lv_white[LV_LINE];
static u64 lv_done;

// mac: WINMAC_METAL_FRAME_SHOTS_AT=<unix s>:<seconds>[,...] (with WINMAC_METAL_FRAME_SHOTS): every small picture
// presented inside one of those windows is written too, so local flicker (shadows, light edges) can be counted from
// The title's own frames whatever window is in front. Up to 8 windows.
static int lv_shot_window(long now)
{
    static long from[8], len[8];
    static int count = -1;
    if (count < 0) {
        count = 0;
        const char *e = getenv("WINMAC_METAL_FRAME_SHOTS_AT");
        while (e && *e && count < 8) {
            char *end;
            long t = strtol(e, &end, 10);
            if (end == e || *end != ':') break;
            long s = strtol(end + 1, &end, 10);
            from[count] = t; len[count] = s; count++;
            if (*end != ',') break;
            e = end + 1;
        }
    }
    for (int i = 0; i < count; i++)
        if (now >= from[i] && now < from[i] + len[i]) return 1;
    return 0;
}

static int frame_levels_on(void)
{
    static int on = -1;
    if (on < 0) { const char *e = getenv("WINMAC_METAL_FRAME_LEVELS"); on = e && e[0] ? atoi(e) : 0; if (on < 0) on = 0; }
    return on;
}

// WINMAC_METAL_FRAME_LEVELS=2: also, per frame, the draws of each render pipeline and the dispatches of each compute
// pipeline (by the handle the layer logs as "metal: render/compute pipeline made"), counted as encoded under the submit
// lock; every 60 frames, one line for each pipeline whose count on even frames and on odd frames differs (by 2 or more
// and a fifth of the larger):
//   winmac_metal: frame pipes from=<frame> <handle>=<count,...>
// on the frame numbering of the level lines (from=), so a pass that runs on one frame of two shows against the bloom.
// Blits are counted too, by their destination with a tag in the low bits: 1 buffer copy, 2 fill, 3 upload (to the
// texture), 4 texture copy (to the texture), 5 download (from the texture), 6 UAV clear.
enum { FP_SLOTS = 8192 };
static struct { u64 h; uint16_t c[LV_LINE]; } fp[FP_SLOTS];
static unsigned fp_col;
static u64 fp_rp;
static void fp_count(u64 h)
{
    if (!h) return;
    unsigned at = (unsigned)((h >> 4) * 0x9E3779B1u) & (FP_SLOTS - 1);
    for (int j = 0; j < FP_SLOTS; j++, at = (at + 1) & (FP_SLOTS - 1)) {
        if (fp[at].h == h) { if (fp[at].c[fp_col] < 65535) fp[at].c[fp_col]++; return; }
        if (!fp[at].h) { fp[at].h = h; fp[at].c[fp_col] = 1; return; }
    }
}
// Each render pipeline's instances (or a mesh draw's threadgroups) are summed too, under the handle with 7 in its low bits
// (capped at 65535 a frame); indirect draws add nothing there (their counts are on the GPU).
static void fp_add(u64 h, u64 n)
{
    if (!h || !n) return;
    h |= 7;
    unsigned at = (unsigned)((h >> 4) * 0x9E3779B1u) & (FP_SLOTS - 1);
    for (int j = 0; j < FP_SLOTS; j++, at = (at + 1) & (FP_SLOTS - 1)) {
        if (fp[at].h == h || !fp[at].h) {
            fp[at].h = h;
            u64 v = fp[at].c[fp_col] + n;
            fp[at].c[fp_col] = v > 65535 ? 65535 : (uint16_t)v;
            return;
        }
    }
}
#define FP_COUNT(h) do { if (frame_levels_on() == 2) fp_count(h); } while (0)
#define FP_ADD(h, n) do { if (frame_levels_on() == 2) fp_add(h, n); } while (0)
// At a present, under the submit lock: the work counted since the last is frame `seq`'s.
static void fp_frame(u64 seq)
{
    if (++fp_col < LV_LINE) return;
    char line[LV_LINE * 6 + 96];
    for (int i = 0; i < FP_SLOTS; i++) {
        if (!fp[i].h) continue;
        // Only a pipeline whose even frames and odd frames differ: by 2 or more and a fifth of the larger.
        u64 even = 0, odd = 0;
        for (int j = 0; j < LV_LINE; j++) { if (j & 1) odd += fp[i].c[j]; else even += fp[i].c[j]; }
        u64 big = even > odd ? even : odd, diff = even > odd ? even - odd : odd - even;
        if (diff >= 2 && diff * 5 >= big) {
            int k = snprintf(line, sizeof line, "winmac_metal: frame pipes from=%llu %#llx=", (unsigned long long)(seq + 1 - LV_LINE), (unsigned long long)fp[i].h);
            for (int j = 0; j < LV_LINE; j++) k += snprintf(line + k, sizeof line - k, j ? ",%u" : "%u", fp[i].c[j]);
            fprintf(stderr, "%s\n", line);
        }
    }
    memset(fp, 0, sizeof fp);
    fp_col = 0;
}

// mac: WINMAC_METAL_CAPTURE=<folder> (with WINMAC_METAL_FRAME_LEVELS, and MTL_CAPTURE_ENABLED=1 in the environment):
// once, when the frame levels see the lamps' bloom alternating (eight frames in a row, every other one with under half
// the near-white pixels of the frames beside it), the next two frames are captured as a GPU trace
// (<folder>/burst-<frame>.gputrace) for Xcode: one lit frame and one dark one, every pass of both.
static _Atomic int cap_state; // 0 waiting, 1 wanted, 2 capturing, 3 done
static u64 cap_from;
static unsigned cap_w[8];
static void cap_note(u64 seq, unsigned white)
{
    static const char *dir = (const char *)1;
    if (dir == (const char *)1) dir = getenv("WINMAC_METAL_CAPTURE");
    if (!dir || dir[0] != '/' || atomic_load(&cap_state) != 0) return;
    cap_w[seq % 8] = white;
    if (seq < 8) return;
    unsigned lo[2] = {~0u, ~0u}, hi[2] = {0, 0};
    for (int i = 0; i < 8; i++) {
        unsigned w = cap_w[(seq - i) % 8];
        if (w < lo[i & 1]) lo[i & 1] = w;
        if (w > hi[i & 1]) hi[i & 1] = w;
    }
    int alt = (lo[0] >= 20 && 2 * hi[1] < lo[0]) || (lo[1] >= 20 && 2 * hi[0] < lo[1]);
    if (alt) { int z = 0; atomic_compare_exchange_strong(&cap_state, &z, 1); }
}
// At the end of a present (frame `seq` presented): starts the capture when wanted, stops it two frames later.
static void cap_present(u64 seq)
{
    int st = atomic_load(&cap_state);
    if (st == 1) {
        const char *dir = getenv("WINMAC_METAL_CAPTURE");
        MTLCaptureManager *m = [MTLCaptureManager sharedCaptureManager];
        if (![m supportsDestination:MTLCaptureDestinationGPUTraceDocument]) {
            fprintf(stderr, "winmac_metal: WINMAC_METAL_CAPTURE: no GPU trace capture here (MTL_CAPTURE_ENABLED=1 unset?)\n");
            atomic_store(&cap_state, 3);
            return;
        }
        MTLCaptureDescriptor *d = [MTLCaptureDescriptor new];
        d.captureObject = device;
        d.destination = MTLCaptureDestinationGPUTraceDocument;
        d.outputURL = [NSURL fileURLWithPath:[NSString stringWithFormat:@"%s/burst-%llu.gputrace", dir, (unsigned long long)seq + 1]];
        NSError *e = nil;
        if ([m startCaptureWithDescriptor:d error:&e]) {
            cap_from = seq;
            atomic_store(&cap_state, 2);
            fprintf(stderr, "winmac_metal: WINMAC_METAL_CAPTURE: the lamps alternate; frames %llu and %llu are captured to %s\n",
                    (unsigned long long)seq + 1, (unsigned long long)seq + 2, d.outputURL.path.UTF8String);
        } else {
            fprintf(stderr, "winmac_metal: WINMAC_METAL_CAPTURE: the capture did not start: %s\n", e.localizedDescription.UTF8String ?: "?");
            atomic_store(&cap_state, 3);
        }
    } else if (st == 2 && seq >= cap_from + 2) {
        [[MTLCaptureManager sharedCaptureManager] stopCapture];
        atomic_store(&cap_state, 3);
        fprintf(stderr, "winmac_metal: WINMAC_METAL_CAPTURE: the capture ended after frame %llu\n", (unsigned long long)seq);
    }
}

static void frame_levels(id<MTLCommandBuffer> commands, id<MTLTexture> plane)
{
    id<MTLRenderPipelineState> pipe = present_linear_pipeline ?: present_pipeline;
    if (!pipe || !plane) return;
    u64 seq = lv_next++;
    unsigned slot = (unsigned)(seq % LV_RING);
    if (frame_levels_on() == 2) fp_frame(seq);
    if (!lv_tex[slot]) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                     width:LV_W height:LV_H mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget;
        d.storageMode = MTLStorageModePrivate;
        d.hazardTrackingMode = MTLHazardTrackingModeTracked;
        lv_tex[slot] = [device newTextureWithDescriptor:d];
        lv_buf[slot] = [device newBufferWithLength:LV_W * LV_H * 4 options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeTracked];
        if (!lv_tex[slot] || !lv_buf[slot]) return;
    }
    id<MTLTexture> small = lv_tex[slot];
    id<MTLBuffer> out = lv_buf[slot];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = small;
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [commands renderCommandEncoderWithDescriptor:pass];
    [enc waitForFence:fence beforeStages:MTLRenderStageFragment];
    [enc setRenderPipelineState:pipe];
    [enc setFragmentTexture:plane atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc updateFence:fence afterStages:MTLRenderStageFragment];
    [enc endEncoding];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromTexture:small sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(LV_W, LV_H, 1) toBuffer:out destinationOffset:0
      destinationBytesPerRow:LV_W * 4 destinationBytesPerImage:LV_W * LV_H * 4];
    [blit endEncoding];
    [commands addCompletedHandler:^(id<MTLCommandBuffer> done) {
        if (done.status != MTLCommandBufferStatusCompleted) return;
        const uint8_t *px = out.contents;
        u64 sum = 0;
        unsigned white = 0;
        for (int i = 0; i < LV_W * LV_H; i++) {
            const uint8_t *p = px + i * 4; // B, G, R, A
            unsigned y = (77u * p[2] + 150u * p[1] + 29u * p[0]) >> 8;
            sum += y;
            white += y >= 250;
        }
        os_unfair_lock_lock(&lv_lock);
        cap_note(seq, white);
        u64 n = seq;
        lv_done++;
        const char *dir = getenv("WINMAC_METAL_FRAME_SHOTS");
        if (dir && dir[0] == '/' && (n % 250 == 0 || lv_shot_window(time(NULL)))) {
            char path[1024];
            snprintf(path, sizeof path, "%s/levels-%llu.ppm", dir, (unsigned long long)n);
            FILE *f = fopen(path, "wb");
            if (f) {
                fprintf(f, "P6 %d %d 255\n", LV_W, LV_H);
                for (int i = 0; i < LV_W * LV_H; i++) { uint8_t rgb[3] = {px[i * 4 + 2], px[i * 4 + 1], px[i * 4]}; fwrite(rgb, 1, 3, f); }
                fclose(f);
            }
        }
        lv_mean[seq % LV_LINE] = (unsigned)(sum * 10 / (LV_W * LV_H));
        lv_white[seq % LV_LINE] = white;
        if (seq % LV_LINE == LV_LINE - 1) {
            char line[LV_LINE * 24 + 128];
            int k = snprintf(line, sizeof line, "winmac_metal: frame levels t=%ld n=%d from=%llu m=", (long)time(NULL), LV_LINE,
                             (unsigned long long)(seq + 1 - LV_LINE));
            for (int i = 0; i < LV_LINE; i++) k += snprintf(line + k, sizeof line - k, i ? ",%u" : "%u", lv_mean[i]);
            k += snprintf(line + k, sizeof line - k, " w=");
            for (int i = 0; i < LV_LINE; i++) k += snprintf(line + k, sizeof line - k, i ? ",%u" : "%u", lv_white[i]);
            fprintf(stderr, "%s\n", line);
        }
        os_unfair_lock_unlock(&lv_lock);
    }];
}
