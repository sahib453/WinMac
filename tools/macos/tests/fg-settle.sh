#!/bin/sh
# WINMAC_METALFX_FG_SETTLE: on by default and off on request, and its shaders compile in every Metal version Wine may
# hand out (native ARM64 Wine gets an older one than Rosetta's). Then the step itself, as the bridge encodes it, on made-up
# pictures: a box that moves stands halfway, what it uncovers and what it is about to cover is whole, and the HUD stays as it is.
# No Wine, no title files.
set -eu
cd "$(dirname "$0")/../../.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/tools/macos"
cp tools/macos/play-main-mac.sh "$root/tools/macos/"
printf '#!/bin/sh\nprintf "%%s\\n" "${WINMAC_METALFX_FG_SETTLE-unset}"\n' > "$root/tools/macos/winmac.sh"
chmod +x "$root/tools/macos/winmac.sh"
for want in 1 0 swap; do
    given=; [ "$want" = 1 ] || given=WINMAC_METALFX_FG_SETTLE=$want
    got=$(env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin WINMAC_GPU=metal RAYS=0 $given sh "$root/tools/macos/play-main-mac.sh" test.exe 2>/dev/null)
    [ "$got" = "$want" ] || { echo "WINMAC_METALFX_FG_SETTLE is $got, not $want" >&2; exit 1; }
done
{
    printf '#import <Foundation/Foundation.h>\n#import <Metal/Metal.h>\n#include "%s"\nstatic NSString *projection(void)\n{\n' "$PWD/tools/metal/bridge/fg-settle-source.h"
    awk '/NSString \*code =/{on=1} on{print} on && /@"}\\n";$/{exit}' tools/metal/fg-projection/projected.h
    cat <<'TEST'
    return [code stringByAppendingString:FG_SETTLE_SOURCE];
}
int main(void)
{
    @autoreleasepool {
        id<MTLDevice> d = MTLCreateSystemDefaultDevice();
        if (!d) { puts("fg-settle: no Metal device, shaders not compiled"); return 0; }
        static const MTLLanguageVersion versions[] = { MTLLanguageVersion2_3, MTLLanguageVersion2_4, MTLLanguageVersion3_0, MTLLanguageVersion3_1, MTLLanguageVersion3_2 };
        for (int i = 0; i < 5; i++) for (int k = 0; k < 2; k++) {
            MTLCompileOptions *o = [MTLCompileOptions new];
            o.languageVersion = versions[i];
            NSError *e = nil;
            if (![d newLibraryWithSource:k ? FG_FLOW_SOURCE : projection() options:o error:&e]) {
                fprintf(stderr, "Metal %lu.%lu, %s: %s\n", (unsigned long)versions[i] >> 16, (unsigned long)versions[i] & 0xffff, k ? "flow" : "settle", e.localizedDescription.UTF8String);
                return 1;
            }
        }
    }
    return 0;
}
TEST
} > "$root/t.m"
clang -Wall -Wno-unused-function -fobjc-arc -mmacosx-version-min=15.0 -framework Foundation -framework Metal "$root/t.m" -o "$root/t"
"$root/t"
# The step's encoder cut out of the bridge, with stand-ins for what it takes from there.
mkdir "$root/x"
sed -n '/^static BOOL fg_project_encode_mtl4(/,/^}/p' tools/metal/bridge/mtl4-fx.h > "$root/x/encode.h"
cat > "$root/step.m" <<'STEP'
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <stdatomic.h>
#include <time.h>
typedef uint64_t u64;
static id<MTLDevice> device;
static id<MTLResidencySet> residency;
static id<MTLFence> mtl4_fence, mtl4_rfence;
static int mtl4_rfence_armed, mtl4_need_queue_bar, mtl4_last_was_render;
static _Atomic int mtl4_post_fault_bar;
static u64 now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static void make_resident(id<MTLAllocation> a) { [residency addAllocation:a]; [residency commit]; }
static void defer_unresident(id<MTLAllocation> a) { (void)a; }
static uint64_t mtl4_pres_push(id<MTLBuffer> b, size_t *used, const void *p, size_t n, NSMutableArray *r, NSMutableArray **u)
{
    (void)r; (void)u;
    size_t at = (*used + 255) & ~(size_t)255;
    memcpy((char *)b.contents + at, p, n);
    *used = at + n;
    return b.gpuAddress + at;
}
#include "tools/metal/fg-projection/projected.h"
#include "tools/metal/bridge/fg-settle.h"
static void mtl4_fg_project_sync_residency(void)
{
    static id last;
    if (last == fg_project_map) return;
    last = fg_project_map;
    make_resident(fg_project_map); make_resident(fg_project_camera); make_resident(fg_project_depth); make_resident(fg_project_motion);
}
#include "encode.h"

enum { W = 640, H = 360, OW = 1280, OH = 720, BOX_W = 260, BOX_H = 200, BOX_Y = 240, STEP = 48 };
static float grain(int x, int y) { return 0.2f + 0.3f * (float)(((unsigned)(x >> 2) * 7349u ^ (unsigned)(y >> 2) * 9151u) % 97u) / 96.0f; }
// What is behind the box: how far it moves in a frame (the camera turns), and how strong its pattern is.
static const struct { int pan; float rough; } SCENES[] = { { 0, 1.0f }, { 0, 0.15f }, { 16, 1.0f } };
// 3: a car that keeps its place in the picture while the road runs out from under it (FALL pixels a frame), and its shadow
// on the road, which stays with it though the road's pixels carry the road's motion.
enum { CAR = 3, FALL = 70, SHADOW = 60, SOFT = 24 };
static int scene;
static float shade(int x, int y, int box)
{
    if (x < box || x >= box + BOX_W || y < BOX_Y + BOX_H) return 1.0f;
    return 0.25f + 0.75f * fminf(fmaxf((float)(y - BOX_Y - BOX_H - SHADOW) / SOFT, 0.0f), 1.0f);
}
// The colour at (x, y) with the box's left edge at `box`, what is behind it moved on by `back`; the box carries a pattern of its
// own along.
static float colour(int x, int y, int box, int back)
{
    if (x >= box && x < box + BOX_W && y >= BOX_Y && y < BOX_Y + BOX_H) return 0.45f + grain(x - box, y - BOX_Y);
    if (scene == CAR) return (0.5f + 0.1f * (grain(x, y + 512 - back) - 0.35f)) * shade(x, y, box);
    return 0.35f + SCENES[scene].rough * (grain(x + 512 - back, y) - 0.35f);
}
static uint32_t pixel(float c)
{
    uint32_t v = (uint32_t)(fminf(c, 1.0f) * 255.0f);
    return v | v << 8 | v << 16 | 255u << 24;
}
static float value(uint32_t p) { return (float)(p & 255u) / 255.0f; }
static int hud(int x, int y) { return x < 200 && y > OH - 100; }
static id<MTLTexture> picture(MTLPixelFormat f, NSUInteger w, NSUInteger h)
{
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    d.storageMode = MTLStorageModeShared;
    id<MTLTexture> t = [device newTextureWithDescriptor:d];
    make_resident(t);
    return t;
}
static double off(const uint32_t *made, int x0, int x1, int box, int back)
{
    double sum = 0;
    int n = 0;
    for (int y = BOX_Y + 20; y < BOX_Y + BOX_H - 20; y++) for (int x = x0; x < x1; x++, n++) sum += fabs(value(made[y * OW + x]) - colour(x, y, box, back));
    return sum / n;
}
static void go(id<MTL4CommandQueue> q, id<MTL4CommandBuffer> cb, dispatch_semaphore_t done)
{
    __block NSError *bad = nil;
    MTL4CommitOptions *o = [MTL4CommitOptions new];
    [o addFeedbackHandler:^(id<MTL4CommitFeedback> fb) { bad = fb.error; dispatch_semaphore_signal(done); }];
    [q commit:&cb count:1 options:o];
    assert(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)));
    if (bad) { fprintf(stderr, "%s\n", bad.localizedDescription.UTF8String); exit(1); }
}
// What the last step made of the two pictures as a whole: over 0.22 it is a cut.
static float cut_seen(id<MTL4CommandQueue> q, id<MTL4CommandAllocator> al, id<MTL4CommandBuffer> cb, dispatch_semaphore_t done)
{
    id<MTLBuffer> b = [device newBufferWithLength:256 options:MTLResourceStorageModeShared];
    make_resident(b);
    [al reset];
    [cb beginCommandBufferWithAllocator:al];
    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce copyFromBuffer:fg_flow_scene sourceOffset:0 toBuffer:b destinationOffset:0 size:256];
    [ce endEncoding];
    [cb endCommandBuffer];
    go(q, cb, done);
    return *(const float *)b.contents;
}
int main(void)
{
    @autoreleasepool {
        device = MTLCreateSystemDefaultDevice();
        if (!device || ![device supportsFamily:MTLGPUFamilyMetal4]) { puts("fg-settle: no Metal 4, the step not run"); return 0; }
        residency = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
        mtl4_fence = [device newFence]; mtl4_rfence = [device newFence];
        id<MTL4CommandQueue> q = [device newMTL4CommandQueue];
        [q addResidencySet:residency];
        id<MTL4CommandAllocator> al = [device newCommandAllocator];
        id<MTL4CommandBuffer> cb = [device newCommandBuffer];
        MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
        ad.maxBufferBindCount = 6; ad.maxTextureBindCount = 8; // the bridge's own table
        id<MTL4ArgumentTable> at = [device newArgumentTableWithDescriptor:ad error:nil];
        id<MTLBuffer> numbers = [device newBufferWithLength:65536 options:MTLResourceStorageModeShared];
        make_resident(numbers);
        assert(fg_project_compile(device));
        assert(fg_settle_pso);
        const char *which = getenv("SCENE");
        scene = which ? atoi(which) : 0;
        MTLPixelFormat f = MTLPixelFormatRGBA8Unorm;
        id<MTLTexture> pic[3] = { picture(f, OW, OH), picture(f, OW, OH), picture(f, OW, OH) }, ui = picture(f, OW, OH), made = picture(f, OW, OH);
        id<MTLTexture> depth[3], motion[3];
        for (int n = 0; n < 3; n++) { depth[n] = picture(MTLPixelFormatR32Float, W, H); motion[n] = picture(MTLPixelFormatRG32Float, W, H); }
        uint32_t *px = malloc(OW * OH * 4);
        float *z = malloc(W * H * 4), *m = calloc(W * H, 8);
        const int step = scene == CAR ? 0 : STEP, was = 400, is = was + step, pan = scene == CAR ? FALL : SCENES[scene].pan; // in the last two pictures of three: the step looks at the motion before as well
        for (int n = 0; n < 3; n++) {
            int here = was + (n - 1) * step;
            for (int y = 0; y < OH; y++) for (int x = 0; x < OW; x++) px[y * OW + x] = pixel(colour(x, y, here, n * pan));
            [pic[n] replaceRegion:MTLRegionMake2D(0, 0, OW, OH) mipmapLevel:0 withBytes:px bytesPerRow:OW * 4];
            for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
                int in = 2 * x >= here && 2 * x < here + BOX_W && 2 * y >= BOX_Y && 2 * y < BOX_Y + BOX_H;
                z[y * W + x] = in ? 0.5f : 0.01f;
                m[2 * (y * W + x)] = scene == CAR ? 0.0f : (in ? -STEP : -pan) / 2.0f; // in drawn pixels, to where it was
                m[2 * (y * W + x) + 1] = scene == CAR && !in ? -FALL / 2.0f : 0.0f;
            }
            [depth[n] replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:z bytesPerRow:W * 4];
            [motion[n] replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:m bytesPerRow:W * 8];
        }
        for (int y = 0; y < OH; y++) for (int x = 0; x < OW; x++) if (hud(x, y)) px[y * OW + x] = pixel(0.9f);
        [ui replaceRegion:MTLRegionMake2D(0, 0, OW, OH) mipmapLevel:0 withBytes:px bytesPerRow:OW * 4];
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        id<MTLBuffer> map = [device newBufferWithLength:W * H * 4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> near = [device newBufferWithLength:W * H * 8 options:MTLResourceStorageModeShared];
        make_resident(map); make_resident(near);
        for (int part = 0; part < 3; part++) {
            [al reset];
            [cb beginCommandBufferWithAllocator:al];
            size_t used = 0;
            if (part < 2) {
                assert(fg_project_encode_mtl4(cb, at, numbers, &used, pic[part + 1], pic[part], ui, made, depth[part + 1], motion[part + 1], 1.0f, 1.0f,
                                              60.0f, YES, !part, [NSMutableArray new], YES));
            } else {
                id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
                [ce copyFromBuffer:fg_project_map sourceOffset:0 toBuffer:map destinationOffset:0 size:W * H * 4];
                [ce copyFromBuffer:fg_flow_around sourceOffset:0 toBuffer:near destinationOffset:0 size:W * H * 8];
                [ce endEncoding];
            }
            [cb endCommandBuffer];
            go(q, cb, done);
        }
        [made getBytes:px bytesPerRow:OW * 4 fromRegion:MTLRegionMake2D(0, 0, OW, OH) mipmapLevel:0];
        const int mid = was + step / 2;
        const int half = pan + pan / 2;
        if (scene == CAR) {
            // Right under the car, where the road came out half a frame ago, and below, to the end of the shadow.
            double under = 0, below = 0;
            for (int y = 4; y < FALL + SHADOW; y++) for (int x = was + 20; x < was + BOX_W - 20; x++) {
                double e = fabs(value(px[(BOX_Y + BOX_H + y) * OW + x]) - colour(x, BOX_Y + BOX_H + y, was, half)) / (BOX_W - 40);
                if (y < FALL / 2) under += e / (FALL / 2 - 4); else below += e / (FALL / 2 + SHADOW);
            }
            printf("fg-settle: a car's shadow, flow 1/%lu: off by %.4f where the road comes out, %.4f below\n", (unsigned long)fg_flow_div(), under, below);
            assert(under < 0.02 && below < 0.02);
            return 0;
        }
        double box = off(px, mid + 12, mid + BOX_W - 12, mid, half), behind = off(px, was, mid - 6, mid, half), ahead = off(px, mid + BOX_W + 6, is + BOX_W, mid, half);
        // What the same places would be off by in a picture that only repeats the one before or the one after.
        double stale = off(px, mid + 12, mid + BOX_W - 12, was, half), moved = off(px, mid + 12, mid + BOX_W - 12, is, half);
        printf("fg-settle: scene %d, flow 1/%lu: off by %.4f in the box halfway, %.4f where it left, %.4f where it comes (the box elsewhere: %.3f, %.3f)\n",
               scene, (unsigned long)fg_flow_div(), box, behind, ahead, stale, moved);
        // The strip it leaves is whole in the second picture, the one it comes to in the first.
        assert(box < 0.01 && stale > 0.05 && moved > 0.05 && behind < 0.01 && ahead < 0.01);
        for (int y = 0; y < OH; y++) for (int x = 0; x < OW; x++) if (hud(x, y)) assert(px[y * OW + x] == pixel(0.9f));
        // What stands around each drawn pixel is what looking there one by one finds.
        const uint32_t *k = map.contents, (*got)[2] = near.contents;
        int box_cells = 0;
#define AT(X, Y) k[MIN(MAX(y + (Y), 0), H - 1) * W + MIN(MAX(x + (X), 0), W - 1)]
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
            uint32_t key = AT(0, 0), thin = key;
            for (int j = -2; j <= 2; j++) for (int i = -2; i <= 2; i++) thin = MAX(thin, AT(i, j));
            uint32_t fill = MAX(MAX(MIN(AT(-1, 0), AT(1, 0)), MIN(AT(0, -1), AT(0, 1))), MAX(MIN(AT(-1, -1), AT(1, 1)), MIN(AT(1, -1), AT(-1, 1))));
            fill = MAX(fill, MAX(MAX(MIN(AT(-1, 0), AT(2, 0)), MIN(AT(-2, 0), AT(1, 0))), MAX(MIN(AT(0, -1), AT(0, 2)), MIN(AT(0, -2), AT(0, 1)))));
            if (fill >> 22 > (key >> 22) + 2) key = fill;
            assert(got[y * W + x][0] == key && got[y * W + x][1] == thin);
            box_cells += key != AT(0, 0) || thin != key;
        }
        assert(box_cells > 100); // the picture has places where it matters
        // A hard cut, to a brighter place: no mix of the two, the new picture as it is. Without one it was not taken for one.
        const float calm = cut_seen(q, al, cb, done);
        for (int y = 0; y < OH; y++) for (int x = 0; x < OW; x++) px[y * OW + x] = pixel(0.45f + 1.2f * grain(x + y / 3, y + 40));
        for (int n = 0; n < 2; n++) [n ? ui : pic[0] replaceRegion:MTLRegionMake2D(0, 0, OW, OH) mipmapLevel:0 withBytes:px bytesPerRow:OW * 4];
        [al reset];
        [cb beginCommandBufferWithAllocator:al];
        size_t used = 0;
        assert(fg_project_encode_mtl4(cb, at, numbers, &used, pic[0], pic[2], ui, made, depth[0], motion[0], 1.0f, 1.0f, 60.0f, YES, NO, [NSMutableArray new], YES));
        [cb endCommandBuffer];
        go(q, cb, done);
        const float cut = cut_seen(q, al, cb, done);
        uint32_t *got_px = malloc(OW * OH * 4);
        [made getBytes:got_px bytesPerRow:OW * 4 fromRegion:MTLRegionMake2D(0, 0, OW, OH) mipmapLevel:0];
        printf("fg-settle: flow 1/%lu: %.3f for the box, %.3f for a hard cut (over 0.22 is one)\n", (unsigned long)fg_flow_div(), calm, cut);
        assert(calm < 0.22f && cut > 0.22f && !memcmp(got_px, px, OW * OH * 4));
    }
    return 0;
}
STEP
clang -Wall -Wno-unused-function -Wno-unused-variable -fobjc-arc -mmacosx-version-min=26.0 -I. -I"$root/x" -framework Foundation -framework Metal "$root/step.m" -o "$root/step"
for div in 2 4; do for scene in 0 1 2 3; do
    SCENE=$scene WINMAC_METALFX_FG_SETTLE=1 WINMAC_METALFX_FG_FLOW_DIV=$div "$root/step"
done; done
echo 'FG settle checks passed'
