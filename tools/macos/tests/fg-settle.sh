#!/bin/sh
# WINMAC_METALFX_FG_SETTLE: on by default and off on request, and its shaders compile in every Metal version Wine may
# hand out (native ARM64 Wine gets an older one than Rosetta's). Then the step itself, as the bridge encodes it, on made-up
# pictures: a box that moves stands halfway and the HUD stays as it is. No Wine, no title files.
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
    printf '#import <Foundation/Foundation.h>\n#import <Metal/Metal.h>\n#include <math.h>\n#include "%s"\nstatic NSString *projection(void)\n{\n' "$PWD/tools/metal/bridge/fg-settle-source.h"
    awk '/NSString \*code =/{on=1} on{print} on && /@"}\\n";$/{exit}' tools/metal/fg-projection/projected.h
    cat <<'TEST'
    return [code stringByAppendingString:FG_SETTLE_SOURCE];
}
// Specialize wmSettle for layered (HDR10) or SDR.
static id<MTLComputePipelineState> settle_pso(id<MTLDevice> d, id<MTLLibrary> lib, BOOL layered)
{
    bool v = layered != NO;
    MTLFunctionConstantValues *fc = [MTLFunctionConstantValues new];
    [fc setConstantValue:&v type:MTLDataTypeBool atIndex:0];
    NSError *e = nil;
    id<MTLFunction> fn = [lib newFunctionWithName:@"wmSettle" constantValues:fc error:&e];
    id<MTLComputePipelineState> run = fn ? [d newComputePipelineStateWithFunction:fn error:&e] : nil;
    if (!run) fprintf(stderr, "wmSettle: %s\n", e.localizedDescription.UTF8String);
    return run;
}
// What the step before wmSettle makes of the map: the surface at each drawn pixel and the nearest around it.
static id<MTLBuffer> around(id<MTLDevice> d, id<MTLLibrary> lib, id<MTLBuffer> mid, const void *numbers, NSUInteger w, NSUInteger h)
{
    id<MTLBuffer> out = [d newBufferWithLength:w * h * (mid.length >= w * h * 8 ? 16 : 8) options:0];
    id<MTLComputePipelineState> run = [d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"wmAround"] error:nil];
    id<MTLCommandBuffer> cb = [[d newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:run];
    [ce setBuffer:mid offset:0 atIndex:0]; [ce setBytes:numbers length:48 atIndex:1]; [ce setBuffer:out offset:0 atIndex:3];
    [ce dispatchThreadgroups:MTLSizeMake((w + 15) / 16, (h + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
    [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
    return out;
}
// The cheaper divisions give what the exact ones do: every float for 1 / x and for some steps, many pairs, every place in a picture.
static int divisions(id<MTLDevice> d)
{
    NSString *code = [projection() stringByAppendingString:
        @"#define SAME(k, a, b) if (as_type<uint>(a) != as_type<uint>(b)) atomic_fetch_add_explicit(bad + k, 1, memory_order_relaxed);\n"
        @"inline uint mix32(uint h) { h ^= h >> 16; h *= 0x7feb352du; h ^= h >> 15; h *= 0x846ca68bu; return h ^ h >> 16; }\n"
        @"inline float some(uint h) { return as_type<float>((h & 0x807fffffu) | (110u + (h >> 23 & 255u) % 34u) << 23); }\n"
        @"kernel void everyFloat(device atomic_uint *bad [[buffer(0)]], constant uint &part [[buffer(1)]], uint2 p [[thread_position_in_grid]])\n"
        @"{\n"
        @"    uint n = part << 28 | p.y << 14 | p.x; float x = as_type<float>(n), a = some(mix32(n)), b = some(mix32(n ^ 0x9e3779b9u));\n"
        @"    if (isnan(x)) return;\n"
        @"    SAME(0, smoothstep(0.05f, 0.14f, x), sstepf(0.05f, 0.14f, x)) SAME(0, smoothstep(24.0f, 80.0f, x), sstepf(24.0f, 80.0f, x)) SAME(0, smoothstep(.003f, .018f, x), sstepf(.003f, .018f, x))\n"
        @"    SAME(1, a / b, divided(a, b)) SAME(1, a / b, quot(a, b, 1.0f / b))\n"
        @"    if (abs(x) > 1e-18f && abs(x) < 1e18f) SAME(2, 1.0f / x, recip(x))\n"
        @"}\n"
        @"kernel void everyPlace(device atomic_uint *bad [[buffer(0)]], uint2 p [[thread_position_in_grid]])\n"
        @"{\n"
        @"    MotionParams a = {}; a.w = p.y + 400u;\n"
        @"    uint y = uint(quot(float(p.x) + 0.5f, float(a.w), 1.0f / float(a.w)));\n"
        @"    if (y != p.x / a.w) atomic_fetch_add_explicit(bad + 3, 1, memory_order_relaxed);\n"
        @"}\n"];
    MTLCompileOptions *o = [MTLCompileOptions new];
    o.mathMode = MTLMathModeSafe; // as the bridge has it
    NSError *e = nil;
    id<MTLLibrary> lib = [d newLibraryWithSource:code options:o error:&e];
    if (!lib) { fprintf(stderr, "divisions: %s\n", e.localizedDescription.UTF8String); return 1; }
    id<MTLBuffer> bad = [d newBufferWithLength:16 options:0];
    id<MTLCommandQueue> q = [d newCommandQueue];
    for (uint32_t part = 0; part < 17; part++) {
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:[d newComputePipelineStateWithFunction:[lib newFunctionWithName:part < 16 ? @"everyFloat" : @"everyPlace"] error:&e]];
        [ce setBuffer:bad offset:0 atIndex:0]; [ce setBytes:&part length:4 atIndex:1];
        [ce dispatchThreads:part < 16 ? MTLSizeMake(16384, 16384, 1) : MTLSizeMake(1 << 22, 3441, 1) threadsPerThreadgroup:MTLSizeMake(32, 8, 1)];
        [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
        if (cb.error) { fprintf(stderr, "divisions: %s\n", cb.error.localizedDescription.UTF8String); return 1; }
    }
    const uint32_t *n = bad.contents;
    printf("cheaper divisions that are not exact: %u steps, %u quotients, %u of 1 / x, %u places\n", n[0], n[1], n[2], n[3]);
    return n[0] || n[1] || n[2] || n[3];
}
// A car that stays still in both pictures above a fast road, and the road's motion landing on its lower part, as that of
// something that passes close by the camera does: the car must still be there between them.
enum Cases { CAR, ROAD, OUTLINE };
static int settle(id<MTLDevice> d, id<MTLLibrary> lib, enum Cases test)
{
    enum { W = 512, H = 320, EDGE = 256, FAST = 80, N = W * H };
    static uint8_t pic[N * 4], prev[N * 4], back[N * 4];
    static float z[N], oldZ[N], mv[N * 2], old[N * 2];
    struct { uint32_t w, h, ow, oh; float sx, sy; uint32_t reverse, flags; float f, invF, aspect, pad; } a = { W, H, W, H, 1, 1, 1, 1, 500, 1 / 500.f, 1, 0 };
    id<MTLBuffer> mid = [d newBufferWithLength:N * 8 options:0], camera = [d newBufferWithLength:16 options:0], field = [d newBufferWithLength:N * 8 options:0];
    id<MTLBuffer> scene = [d newBufferWithLength:256 + (W / 8) * (H / 8) * 16 options:0];
    memset(pic, 0, sizeof pic);
    memset(mv, 0, sizeof mv);
    float *light = (float *)scene.contents + 64; // behind the scene check
    for (int i = 0; i < (W / 8) * (H / 8) * 4; i++) light[i] = i % 4 == 3 ? 1.0f : 0.3f;
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        int i = y * W + x, car = y < EDGE, from = y + FAST / 2;
        pic[i * 4] = car ? 200 : 70; pic[i * 4 + 1] = car ? 40 : 70; pic[i * 4 + 2] = car ? 30 : 70; pic[i * 4 + 3] = 255;
        z[i] = 0.5f; mv[i * 2 + 1] = car ? 0 : -FAST;
        ((uint32_t *)mid.contents)[i] = from >= EDGE && from < H ? 1000u << 22 | (uint32_t)(from * W + x) : 900u << 22 | (uint32_t)i;
    }
    memcpy(old, mv, sizeof old);
    memcpy(oldZ, z, sizeof z);
    if (test == ROAD) {
        // Left half. At row 316 no projection lands. Extrapolating the road velocity outside the picture
        // follows the perspective slope past the edge rather than resetting to -64 (which hits the shadow at 284).
        for (int y = EDGE; y < H; ++y) for (int x = 0; x < W / 2; ++x) {
            int i = y * W + x;
            ((uint32_t *)mid.contents)[i] = 0;
            mv[i * 2 + 1] = 252 - y;
            memset(pic + 4 * i, y == 284 ? 15 : 70, 3);
        }
        // Right half. Row 264 stays dark and row 273 sits inside the sharp shadow rim where the coarse
        // lighting grid already reads bright road (0.3). Road visible at 304..314 in the newer picture
        // was behind the car in the older one. A bright stripe in the last quarter must still move in.
        for (int y = EDGE; y < H; ++y) for (int x = W / 2; x < W; ++x) {
            int i = y * W + x;
            memset(pic + 4 * i, y < 276 ? 20 : x >= 3 * W / 4 ? 225 : 80, 3);
            int k = ((y / 8) * (W / 8) + x / 8) * 4;
            for (int c = 0; c < 3; ++c) light[k + c] = y < 272 ? 0.18f : 0.3f;
        }
    }
    if (test == OUTLINE) {
        uint32_t *map = mid.contents;
        for (int y = 0; y < H; ++y) for (int x = 0; x < W; ++x) {
            int i = y * W + x;
            // A narrow cast shadow on fast asphalt. Both motion endpoints
            // show bare road at the shadow's midpoint, and vice versa.
            memset(pic + 4*i, x >= 152 && x <= 168 ? 50 : 150, 3);
            mv[2*i] = old[2*i] = -FAST;
            mv[2*i+1] = old[2*i+1] = 0;
            map[i] = x + FAST/2 < W ? 800u << 22 | (uint32_t)(i + FAST/2) : 0;
            // The coarse light estimate changes sharply at the right edge.
            if (x >= W-40) {
                int k = ((y / 8) * (W / 8) + x / 8) * 4;
                for (int c = 0; c < 3; ++c) light[k+c] = 0.12f;
            }
        }
        memcpy(prev, pic, sizeof pic);
        // The only visible endpoint crosses a fixed glyph. Sampling the
        // other endpoint would stretch the dark last column into the scene.
        for (int y = 24; y < 64; ++y) for (int x = 439; x < W; ++x) {
            int i = y * W + x;
            int value = x == 441 || x == 442 ? 245 : x <= 444 || x == W-1 ? 10 : 150;
            memset(pic + 4*i, value, 3);
            memset(prev + 4*i, value, 3);
        }
        // Current projection has a gap next to an actor. A bright foreground
        // covers the current sample. Only the older frame sees the wall.
        for (int y = 80; y < 144; ++y) for (int x = 214; x < 388; ++x) {
            int i = y * W + x;
            mv[2*i] = old[2*i] = -144;
            map[i] = 0;
            map[N+i] = 700u << 22 | (uint32_t)(i - 72);
            z[i] = 0.6f;
            oldZ[i] = 0.03f;
            memset(pic + 4*i, 220, 3);
            memset(prev + 4*i, 35, 3);
        }
        // The last visible end is in shadow where the other end crosses
        // the right edge. The light grid has no confidence at the source.
        for (int y = 224; y < 280; ++y) for (int x = 400; x < W; ++x) {
            int i = y * W + x, dim = x < 448;
            memset(prev + 4*i, dim ? 24 : 150, 3);
            int k = ((y / 8) * (W / 8) + x / 8) * 4;
            for (int c = 0; c < 3; ++c) light[k+c] = dim ? 0.1f : 0.6f;
            light[k+3] = dim ? 0 : 1;
        }
        // A fixed two-pixel stroke with a black border, already in the scene.
        // The bright background behind it moves by eight pixels between frames.
        for (int y = 176; y < 207; ++y) for (int x = 244; x < 340; ++x) {
            int i = y * W + x;
            mv[2*i] = old[2*i] = -8;
            map[i] = 800u << 22 | (uint32_t)(i + 4);
            int stroke = x >= 291 && x <= 292, rim = x >= 289 && x <= 294;
            memset(pic + 4*i, stroke ? 245 : rim ? 10 : x < 296 ? 90 : 140, 3);
            memset(prev + 4*i, stroke ? 245 : rim ? 10 : x < 288 ? 90 : 140, 3);
        }
        // A marking enters the sunlight beside a shadow, a foreground at gameplay depth
        // uncovers the sky, and a crosswalk enters the picture over dark asphalt.
        for (int y = 286; y < 314; ++y) {
            for (int x = 188; x < 236; ++x) memset(pic + 4*(y*W + x), 235, 3);
            for (int x = 250; x < 360; ++x) {
                int i = y * W + x;
                mv[2*i] = old[2*i] = -96;
                map[i] = 0;
                map[N+i] = 650u << 22 | (uint32_t)(i - 48);
                z[i] = 0.0055f;
                oldZ[i] = 0.0004f;
                memset(pic + 4*i, 220, 3);
                memset(prev + 4*i, 35, 3);
            }
            for (int x = 400; x < W; ++x) {
                int i = y * W + x;
                memset(prev + 4*i, 30, 3);
                memset(pic + 4*i, x >= 465 ? 235 : 30, 3);
                int k = ((y / 8) * (W / 8) + x / 8) * 4;
                for (int c = 0; c < 3; ++c) light[k+c] = 0.25f;
                light[k+3] = 1.0f;
            }
        }
    } else memcpy(prev, pic, sizeof pic);
    if (test == ROAD) {
        // A bright feature passes just beyond the contact shadow. At row 264 both
        // frames are nearly black and the older projected sample is on the car.
        // The dim light grid makes the visible feature look like bright paint.
        for (int y = EDGE; y < H; ++y) for (int x = 264; x < 304; ++x) {
            int i = y * W + x, k = ((y / 8) * (W / 8) + x / 8) * 4;
            memset(pic + 4*i, y >= 296 && y < 312 ? 64 : 3, 3);
            memset(prev + 4*i, 3, 3);
            for (int c = 0; c < 3; ++c) light[k+c] = 0.025f;
        }
        // Below the shadow, one sample leaves the screen. The visible end is
        // just outside the car, on dark road. The light grid has no confidence.
        for (int y = EDGE; y < H; ++y) for (int x = 344; x < 376; ++x) {
            int i = y * W + x, k = ((y / 8) * (W / 8) + x / 8) * 4;
            memset(pic + 4*i, y < 276 ? 5 : 50, 3);
            memset(prev + 4*i, y < 276 ? 5 : 50, 3);
            for (int c = 0; c < 3; ++c) light[k+c] = 0.06f;
            light[k+3] = 0.0f;
        }
        // A grey road beyond a stable shadow has the same coarse lighting
        // estimate. Projecting it straight through produces a one-frame flash.
        for (int y = EDGE; y < H; ++y) for (int x = 400; x < 424; ++x) {
            int i = y * W + x, k = ((y / 8) * (W / 8) + x / 8) * 4;
            memset(pic + 4*i, y < 276 ? 61 : 150, 3);
            memset(prev + 4*i, y < 276 ? 55 : 150, 3);
            for (int c = 0; c < 3; ++c) light[k+c] = 0.235f;
        }
    }
    id<MTLTexture> t[8];
    for (int i = 0; i < 8; i++) {
        BOOL depth = i == 0 || i == 6, motion = i == 1 || i == 7;
        MTLTextureDescriptor *q = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:depth ? MTLPixelFormatR32Float : motion ? MTLPixelFormatRG32Float : MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
        q.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        t[i] = [d newTextureWithDescriptor:q];
        void *data = depth ? (void *)(i == 6 ? oldZ : z) : motion ? (void *)(i == 7 ? old : mv) : (void *)(i == 3 ? prev : pic);
        [t[i] replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:data bytesPerRow:W * (motion ? 8 : 4)];
    }
    id<MTLComputePipelineState> run = settle_pso(d, lib, NO);
    if (!run) return 1;
    id<MTLCommandBuffer> cb = [[d newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    int32_t fl[4] = { W / 16, H / 16, 2, 0 };
    [ce setComputePipelineState:run];
    [ce setTextures:t withRange:NSMakeRange(0, 8)]; [ce setTexture:t[4] atIndex:8];
    [ce setBuffer:around(d, lib, mid, &a, W, H) offset:0 atIndex:0]; [ce setBytes:&a length:sizeof a atIndex:1]; [ce setBuffer:camera offset:0 atIndex:2];
    [ce setBuffer:field offset:0 atIndex:3]; [ce setBuffer:scene offset:0 atIndex:4]; [ce setBytes:fl length:sizeof fl atIndex:5];
    [ce dispatchThreads:MTLSizeMake(W, H, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
    if (cb.error) { fprintf(stderr, "wmSettle: %s\n", cb.error.localizedDescription.UTF8String); return 1; }
    [t[5] getBytes:back bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    if (test == ROAD) {
        int contact = back[(264 * W + 284) * 4], below = back[(304 * W + 360) * 4];
        int flash = back[(264 * W + 412) * 4];
        if (contact > 12 || abs(below - 50) > 3 || flash < 50 || flash > 85) {
            fprintf(stderr, "contact shadow %d, road below it %d, grey road %d (expected <=12, 50, 50..85)\n", contact, below, flash);
            return 1;
        }
        int road_pixel = back[(316 * W + W / 4) * 4];
        int shadow = back[(264 * W + 5 * W / 8) * 4];
        int shadow_rim = back[(273 * W + 5 * W / 8) * 4];
        int stripe = back[(264 * W + 7 * W / 8) * 4];
        if (abs(road_pixel - 70) <= 2 && abs(shadow - 20) <= 2 && abs(shadow_rim - 20) <= 4 && abs(stripe - 62) <= 2) return 0;
        fprintf(stderr, "midpoint road %d, shadow %d, rim %d, stripe %d (expected 70, 20, 20, 62)\n", road_pixel, shadow, shadow_rim, stripe);
        return 1;
    }
    if (test == OUTLINE) {
        int cast = back[(100*W + 160)*4], echo = back[(100*W + 120)*4];
        int edge = back[(100*W + 474)*4], wall = back[(100*W + 300)*4];
        int ghost = back[(40*W + 481)*4];
        if (abs(ghost-150) > 2) { fprintf(stderr, "edge behind fixed text gave %d\n", ghost); return 1; }
        for (int x = 465; x < 480; ++x) {
            int v = back[(250*W + x)*4];
            if (abs(v-150) > 2) { fprintf(stderr, "edge shadow at %d gave %d\n", x, v); return 1; }
        }
        for (int x = 289; x <= 294; ++x) {
            int i = 4*(190*W + x);
            if (back[i] != pic[i]) { fprintf(stderr, "stationary stroke moved at %d\n", x); return 1; }
        }
        int shaded_mark = back[(300*W + 160)*4], far_sky = back[(300*W + 310)*4], moving_edge = back[(300*W + 475)*4];
        if (shaded_mark > 95 || shaded_mark < 48 || abs(far_sky - 35) > 2 || abs(moving_edge - 30) > 3) {
            fprintf(stderr, "shaded_mark %d, far_sky %d, moving_edge %d (expected ~78, 35, 30)\n", shaded_mark, far_sky, moving_edge);
            return 1;
        }
        if (abs(cast-50) <= 2 && abs(echo-150) <= 2 && abs(edge-150) <= 2 && abs(wall-35) <= 2) return 0;
        fprintf(stderr, "shadow %d, echo %d, border %d, wall %d (expected 50, 150, 150, 35)\n", cast, echo, edge, wall);
        return 1;
    }
    int gone = 0;
    for (int y = 100; y < EDGE - 4; y++) for (int x = 40; x < W - 40; x++) gone += abs(back[(y * W + x) * 4] - 200) > 12;
    if (gone) fprintf(stderr, "the road shows through a car that stays still: %d pixels\n", gone);
    return gone != 0;
}
// One road in two pictures that darken towards their edges by a known amount: kernel dim must find out how much.
static int edges_dark(id<MTLDevice> d)
{
    enum { W = 1024, H = 640 };
    static uint8_t pic[2][W * H * 4]; static float mv[W * H * 2];
    const float A = -0.5f, B = -0.3f;
    for (int k = 0; k < 2; k++) for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        float u = 2.0f * (x + 0.5f) / W - 1, w = 2.0f * (y + 0.5f) / H - 1, r = 0.5f * (u * u + w * w);
        int road = y + (k ? 90 : 0); // (it was 90 pixels further up)
        float l = (150 + 25 * sinf(x * 0.05f) * cosf(road * 0.04f)) * expf(A * r + B * r * r);
        for (int c = 0; c < 4; c++) pic[k][(y * W + x) * 4 + c] = c == 3 ? 255 : (uint8_t)(l + 0.5f);
        mv[(y * W + x) * 2 + 1] = -90;
    }
    id<MTLTexture> t[3];
    for (int i = 0; i < 3; i++) {
        MTLTextureDescriptor *q = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:i == 2 ? MTLPixelFormatRG32Float : MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
        t[i] = [d newTextureWithDescriptor:q];
        [t[i] replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:i == 2 ? (void *)mv : (void *)pic[i] bytesPerRow:W * (i == 2 ? 8 : 4)];
    }
    NSError *e = nil;
    id<MTLComputePipelineState> run = [d newComputePipelineStateWithFunction:[[d newLibraryWithSource:FG_FLOW_SOURCE options:nil error:nil] newFunctionWithName:@"dim"] error:&e];
    if (!run) { fprintf(stderr, "dim: %s\n", e.localizedDescription.UTF8String); return 1; }
    id<MTLBuffer> scene = [d newBufferWithLength:256 options:0];
    float one[2] = { 1, 1 };
    id<MTLCommandBuffer> cb = [[d newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:run]; [ce setTextures:t withRange:NSMakeRange(0, 3)]; [ce setBuffer:scene offset:0 atIndex:0]; [ce setBytes:one length:8 atIndex:1];
    [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(128, 1, 1)];
    [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
    if (cb.error) { fprintf(stderr, "dim: %s\n", cb.error.localizedDescription.UTF8String); return 1; }
    const float *f = (const float *)scene.contents + 48;
    const float *sdr = (const float *)scene.contents + 52;
    for (float r = 0; r <= 0.8f; r += 0.2f) {
        float off = f[0] * r + f[1] * r * r - (A * r + B * r * r);
        float offSdr = sdr[0] * r + sdr[1] * r * r - (A * r + B * r * r);
        if (!(fabsf(off) < 0.03f) || !(fabsf(offSdr) < 0.03f)) { fprintf(stderr, "dim: raw %.3f %.3f, sdr %.3f %.3f, not %.3f %.3f\n", f[0], f[1], sdr[0], sdr[1], A, B); return 1; }
    }
    // Bright headlights lower in the picture make the road appear brighter towards the edges.
    // Vignette only darkens towards edges, so kernel dim must reject this fit for SDR instead of warping colours.
    for (int k = 0; k < 2; k++) for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        float u = 2.0f * (x + 0.5f) / W - 1, w = 2.0f * (y + 0.5f) / H - 1, r = 0.5f * (u * u + w * w);
        int road = y + (k ? 90 : 0);
        float l = fminf(240.0f, (90 + 18 * sinf(x * 0.05f) * cosf(road * 0.04f)) * expf(0.45f * r));
        for (int c = 0; c < 4; c++) pic[k][(y * W + x) * 4 + c] = c == 3 ? 255 : (uint8_t)(l + 0.5f);
    }
    for (int i = 0; i < 2; i++)
        [t[i] replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:pic[i] bytesPerRow:W * 4];
    cb = [[d newCommandQueue] commandBuffer];
    ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:run]; [ce setTextures:t withRange:NSMakeRange(0, 3)]; [ce setBuffer:scene offset:0 atIndex:0]; [ce setBytes:one length:8 atIndex:1];
    [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(128, 1, 1)];
    [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
    if (cb.error) { fprintf(stderr, "dim reject: %s\n", cb.error.localizedDescription.UTF8String); return 1; }
    if (fabsf(sdr[0]) > 1e-4f || fabsf(sdr[1]) > 1e-4f) {
        fprintf(stderr, "dim accepted brightening night fit for SDR: %.3f %.3f (expected 0 0)\n", sdr[0], sdr[1]);
        return 1;
    }
    return 0;
}
// SDR border relighting, shadow-edge light confidence, history=0 foreground protection, and moving slow plate recovery.
static int unified_borders_check(id<MTLDevice> d, id<MTLLibrary> lib)
{
    enum { W = 512, H = 320, EDGE = 256, FAST = 80, N = W * H };
    static uint8_t pic[N * 4], prev[N * 4], back[N * 4];
    static float z[N], oldZ[N], mv[N * 2], old[N * 2];
    id<MTLBuffer> mid = [d newBufferWithLength:N * 8 options:0], camera = [d newBufferWithLength:16 options:0], field = [d newBufferWithLength:N * 8 options:0];
    id<MTLBuffer> scene = [d newBufferWithLength:256 + (W / 8) * (H / 8) * 16 options:0];
    float *light = (float *)scene.contents + 64;
    memset(pic, 0, sizeof pic); memset(prev, 0, sizeof prev);
    memset(mv, 0, sizeof mv); memset(old, 0, sizeof old);
    for (int i = 0; i < (W / 8) * (H / 8) * 4; i++) light[i] = i % 4 == 3 ? 1.0f : 0.3f;
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        int i = y * W + x, car = y < EDGE, from = y + FAST / 2;
        uint8_t v = car ? 200 : 60;
        pic[i * 4] = prev[i * 4] = v; pic[i * 4 + 1] = prev[i * 4 + 1] = v;
        pic[i * 4 + 2] = prev[i * 4 + 2] = v; pic[i * 4 + 3] = prev[i * 4 + 3] = 255;
        z[i] = oldZ[i] = 0.5f;
        mv[i * 2 + 1] = old[i * 2 + 1] = car ? 0 : -FAST;
        ((uint32_t *)mid.contents)[i] = from >= EDGE && from < H ? 1000u << 22 | (uint32_t)(from * W + x) : 900u << 22 | (uint32_t)i;
    }
    // Band 1 (x 32..112): bright headlight road (180) behind the car projects into dark road (30) near the bottom edge.
    for (int y = 200; y < H; y++) for (int x = 32; x < 112; x++) {
        int i = y * W + x, k = ((y / 8) * (W / 8) + x / 8) * 4;
        int dark = y >= 280;
        memset(pic + 4 * i, dark ? 30 : 180, 3);
        memset(prev + 4 * i, dark ? 30 : 180, 3);
        mv[2 * i + 1] = old[2 * i + 1] = -FAST;
        ((uint32_t *)mid.contents)[i] = y + FAST / 2 < H ? 1000u << 22 | (uint32_t)((y + FAST / 2) * W + x) : 0;
        for (int c = 0; c < 3; c++) light[k + c] = dark ? 0.12f : 0.70f;
        light[k + 3] = 1.0f;
    }
    // Band 2 (x 144..224): contact shadow under car where the visible road sample just emerged from shade (there.w == 0).
    for (int y = EDGE; y < H; y++) for (int x = 144; x < 224; x++) {
        int i = y * W + x, k = ((y / 8) * (W / 8) + x / 8) * 4;
        int emerged = y >= 296;
        memset(pic + 4 * i, emerged ? 44 : 16, 3);
        memset(prev + 4 * i, emerged ? 4 : 16, 3);
        for (int c = 0; c < 3; c++) light[k + c] = emerged ? 0.025f : 0.06f;
        light[k + 3] = emerged ? 0.0f : 1.0f;
    }
    // Band 3 (x 256..336): moving slow vehicle plate (mv = (+6, 0)) overwritten in mid by closer fast road.
    // A 4 px letter stroke at x 290..293 in pic and 296..299 in prev is dark (40) at x = 294 in both static frames;
    // recovering the car's own velocity places the stroke cleanly at x = 294 (230).
    for (int y = 216; y < 252; y++) for (int x = 256; x < 336; x++) {
        int i = y * W + x;
        mv[2 * i] = old[2 * i] = 6.0f;
        mv[2 * i + 1] = old[2 * i + 1] = 0.0f;
        memset(pic + 4 * i, (x >= 290 && x <= 293) ? 230 : 40, 3);
        memset(prev + 4 * i, (x >= 296 && x <= 299) ? 230 : 40, 3);
        ((uint32_t *)mid.contents)[i] = 1050u << 22 | (uint32_t)((y + 40) * W + x);
    }
    // Band 4 (x 368..448): departing dark pole leaves here.w == 0 at the bottom edge; steady bright sidewalk must not darken.
    for (int y = 200; y < H; y++) for (int x = 368; x < 448; x++) {
        int i = y * W + x, k = ((y / 8) * (W / 8) + x / 8) * 4;
        int pole = y >= 288;
        memset(pic + 4 * i, 150, 3);
        memset(prev + 4 * i, pole ? 15 : 150, 3);
        mv[2 * i + 1] = old[2 * i + 1] = -FAST;
        ((uint32_t *)mid.contents)[i] = y + FAST / 2 < H ? 1000u << 22 | (uint32_t)((y + FAST / 2) * W + x) : 0;
        for (int c = 0; c < 3; c++) light[k + c] = pole ? 0.06f : 0.58f;
        light[k + 3] = pole ? 0.0f : 1.0f;
    }
    id<MTLTexture> t[9];
    for (int i = 0; i < 9; i++) {
        BOOL depth = i == 0 || i == 6, motion = i == 1 || i == 7;
        MTLTextureDescriptor *q = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:depth ? MTLPixelFormatR32Float : motion ? MTLPixelFormatRG32Float : MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
        q.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        t[i] = [d newTextureWithDescriptor:q];
        void *data = depth ? (void *)(i == 6 ? oldZ : z) : motion ? (void *)(i == 7 ? old : mv) : (void *)(i == 3 ? prev : pic);
        [t[i] replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:data bytesPerRow:W * (motion ? 8 : 4)];
    }
    id<MTLComputePipelineState> run = settle_pso(d, lib, NO);
    if (!run) return 1;
    int32_t fl[4] = { W / 16, H / 16, 2, 0 };
    for (uint32_t hist = 1; ; hist--) {
        struct { uint32_t w, h, ow, oh; float sx, sy; uint32_t reverse, flags; float f, invF, aspect, pad; } a = { W, H, W, H, 1, 1, 1, hist, 500, 1 / 500.f, 1, 0 };
        id<MTLCommandBuffer> cb = [[d newCommandQueue] commandBuffer];
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:run];
        [ce setTextures:t withRange:NSMakeRange(0, 9)];
        [ce setBuffer:around(d, lib, mid, &a, W, H) offset:0 atIndex:0]; [ce setBytes:&a length:sizeof a atIndex:1]; [ce setBuffer:camera offset:0 atIndex:2];
        [ce setBuffer:field offset:0 atIndex:3]; [ce setBuffer:scene offset:0 atIndex:4]; [ce setBytes:fl length:sizeof fl atIndex:5];
        [ce dispatchThreads:MTLSizeMake(W, H, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
        if (cb.error) { fprintf(stderr, "unified_borders(%u): %s\n", hist, cb.error.localizedDescription.UTF8String); return 1; }
        [t[5] getBytes:back bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        if (hist == 1) {
            int darkBox = back[(300 * W + 72) * 4];
            int sliver = back[(264 * W + 184) * 4];
            int plate = back[(234 * W + 294) * 4];
            int sidewalk = back[(300 * W + 408) * 4];
            if (darkBox > 45 || sliver > 22 || plate < 205 || sidewalk < 135) {
                fprintf(stderr, "unified_borders(h=1): darkBox=%d (<=45) sliver=%d (<=22) plate=%d (>=205) sidewalk=%d (>=135)\n",
                        darkBox, sliver, plate, sidewalk);
                return 1;
            }
        } else {
            // Band 5 (x 460..500, y = 290): history == 0, now is off-screen (330) and then is on the car (250).
            // Must stay road (60), not duplicate the car bumper (200) below the vehicle.
            int dupCar = back[(290 * W + 480) * 4];
            if (dupCar > 75) {
                fprintf(stderr, "unified_borders(h=0): dupCar=%d (expected <=75, road 60 not car 200)\n", dupCar);
                return 1;
            }
            break;
        }
    }
    return 0;
}
// A car's shadow that stays where it is while the road runs under it, in PQ (HDR10), with the HUD in the picture: the made
// frame must not move it along with the road. Plain C but for the run, against the scene drawn at half time.
enum { SHW = 1024, SHH = 640, SHN = SHW * SHH };
static float shadow_pq(float nits) { float y = powf(nits / 10000, 0.1593017578125f); return powf((0.8359375f + 18.8515625f * y) / (1 + 18.6875f * y), 78.84375f); }
static float shadow_in(float at, float low, float high, float soft) { return fminf(1, fmaxf(0, fminf(at - low, high - at) / soft)); }
static const float shadow_top = SHH * 0.4f, shadow_f = 700; // (the horizon; pixels for a road 1 m down and 1 m away)
static int shadow_scene(float metres, uint8_t *pic, float *z, float *mv, float step)
{
    int inside = 0;
    for (int y = 0; y < SHH; y++) for (int x = 0; x < SHW; x++) {
        int i = y * SHW + x; float d = 0, vx = 0, vy = 0, nits = 220, dy = y + 0.5f - shadow_top;
        if (dy > 4) {
            float away = shadow_f / dy, side = (x + 0.5f - SHW / 2) * away / shadow_f, road = away + metres;
            float cover = shadow_in(side, -1.4f, 1.9f, 0.1f) * shadow_in(away, 2.6f, 6, 0.1f);
            float dirt = 1 + 0.06f * sinf(road * 9 + sinf(side * 5)) + 0.04f * sinf(side * 23 + road * 2), then = shadow_f / (away + step);
            nits = dirt * (160 - 115 * cover); inside += cover > 0;
            d = 0.1f / away; vx = (x + 0.5f - SHW / 2) * (then / dy - 1); vy = then - dy;
        }
        if (z) { z[i] = d; mv[i * 2] = vx; mv[i * 2 + 1] = vy; }
        for (int c = 0; c < 4; c++) pic[i * 4 + c] = c == 3 ? 255 : (uint8_t)(shadow_pq(nits) * 255 + 0.5f);
    }
    return inside;
}
static void shadow_land(const float *z, const float *mv, uint32_t *mid) // as wmProject does
{
    for (int i = 0; i < SHN; i++) {
        float fx = i % SHW + 0.5f + 0.5f * mv[i * 2], fy = i / SHW + 0.5f + 0.5f * mv[i * 2 + 1];
        if (fx < 0 || fy < 0 || fx >= SHW || fy >= SHH) continue;
        uint32_t bits; float near = fmaxf(z[i], 4.7e-10f); memcpy(&bits, &near, 4);
        uint32_t key = (1u + ((bits - 0x30000000u) >> 18)) << 22 | (uint32_t)i, *to = mid + (int)fy * SHW + (int)fx;
        if (*to < key) *to = key;
    }
}
static int shadow_wrong(const uint8_t *made, const uint8_t *truth)
{
    int wrong = 0;
    for (int i = 0; i < SHN; i++) wrong += abs(made[i * 4] - truth[i * 4]) > 12;
    return wrong;
}
static int shadow_check(float step, id<MTLDevice> d, id<MTLLibrary> lib)
{
    enum { W = SHW, H = SHH, N = SHN };
    static uint8_t pic[N * 4], old[N * 4], blank[N * 4], truth[N * 4], back[N * 4]; static float z[N], mv[N * 2];
    struct { uint32_t w, h, ow, oh; float sx, sy; uint32_t reverse, flags; float f, invF, aspect, pad; } a = { W, H, W, H, 1, 1, 1, 1, shadow_f, 1 / shadow_f, 1, 0 };
    id<MTLBuffer> mid = [d newBufferWithLength:N * 4 options:0], camera = [d newBufferWithLength:16 options:0], field = [d newBufferWithLength:N * 8 options:0];
    id<MTLBuffer> scene = [d newBufferWithLength:256 + (W / 8) * (H / 8) * 16 options:0];
    memset(mid.contents, 0, N * 4); memset(camera.contents, 0, 16); memset(scene.contents, 0, scene.length);
    shadow_scene(20, old, NULL, NULL, 0); shadow_scene(20 + step / 2, truth, NULL, NULL, 0);
    int inside = shadow_scene(20 + step, pic, z, mv, step);
    shadow_land(z, mv, (uint32_t *)mid.contents);
    id<MTLTexture> t[9];
    for (int i = 0; i < 9; i++) {
        BOOL depth = i == 0 || i == 6, motion = i == 1 || i == 7;
        MTLTextureDescriptor *q = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:depth ? MTLPixelFormatR32Float : motion ? MTLPixelFormatRG32Float : MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
        q.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        t[i] = [d newTextureWithDescriptor:q];
        [t[i] replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:depth ? (void *)z : motion ? (void *)mv : i == 8 ? (void *)blank : i == 3 ? (void *)old : (void *)pic bytesPerRow:W * (motion ? 8 : 4)];
    }
    NSError *e = nil;
    id<MTLComputePipelineState> run = settle_pso(d, lib, NO); // (the HUD is in the picture)
    id<MTLComputePipelineState> light = [d newComputePipelineStateWithFunction:[[d newLibraryWithSource:FG_FLOW_SOURCE options:nil error:&e] newFunctionWithName:@"light"] error:&e];
    if (!run || !light) { fprintf(stderr, "shadow: %s\n", e.localizedDescription.UTF8String); return 1; }
    id<MTLCommandBuffer> cb = [[d newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:light]; [ce setTexture:t[2] atIndex:0]; [ce setTexture:t[3] atIndex:1]; [ce setBuffer:scene offset:0 atIndex:0];
    [ce dispatchThreads:MTLSizeMake(W / 8, H / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [ce endEncoding]; ce = [cb computeCommandEncoder];
    int32_t fl[4] = { W / 16, H / 16, 2, 32 }; // (WINMAC_METALFX_FG_SHADOWS=1)
    [ce setComputePipelineState:run]; [ce setTextures:t withRange:NSMakeRange(0, 9)];
    [ce setBuffer:mid offset:0 atIndex:0]; [ce setBytes:&a length:sizeof a atIndex:1]; [ce setBuffer:camera offset:0 atIndex:2];
    [ce setBuffer:field offset:0 atIndex:3]; [ce setBuffer:scene offset:0 atIndex:4]; [ce setBytes:fl length:sizeof fl atIndex:5];
    [ce dispatchThreads:MTLSizeMake(W, H, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
    if (cb.error) { fprintf(stderr, "shadow: %s\n", cb.error.localizedDescription.UTF8String); return 1; }
    [t[5] getBytes:back bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    int wrong = shadow_wrong(back, truth);
    printf("shadow in HDR10, %.1f m a frame: %d of %d wrong\n", step, wrong, inside);
    return wrong > inside / 100;
}
// Read the inferred vectors instead of colour. A plane receding toward the horizon
// has a known midpoint even where it crosses the right or lower edge.
static int road_check(int step, BOOL layered, id<MTLDevice> d, id<MTLLibrary> lib)
{
    enum { W = 1728, H = 972, N = W * H };
    static _Float16 back[N*4]; static uint8_t old[N*4], blank[N*4], pic[N * 4]; static float z[N], mv[N * 2];
    struct { uint32_t w, h, ow, oh; float sx, sy; uint32_t reverse, flags; float f, invF, aspect, pad; } a = { W, H, W, H, 1, 1, 1, layered ? 3u : 1u, 500, 1 / 500.f, 1, 0 };
    id<MTLBuffer> mid = [d newBufferWithLength:N * 8 options:0], camera = [d newBufferWithLength:16 options:0], field = [d newBufferWithLength:N * 8 options:0];
    id<MTLBuffer> scene = [d newBufferWithLength:256 + (W / 8) * (((H + 7) / 8)) * 16 options:0];
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        int i=y*W+x;
        float dy=fmaxf(y+.5f-H*.5f,0), d=step*.01f*dy/(.5f*H);
        float s=d/(1+d);
        float vx=-(x+.5f-W*.5f)*s, vy=-dy*s;
        mv[2*i]=vx;mv[2*i+1]=vy;
        int fx=(int)(x+.5f+.5f*vx),fy=(int)(y+.5f+.5f*vy);
        ((uint32_t*)mid.contents)[fy*W+fx]=(900u<<22)|(uint32_t)i;
    }
    id<MTLTexture> t[9];
    for (int i = 0; i < 9; i++) {
        BOOL depth = i == 0 || i == 6, motion = i == 1 || i == 7;
        MTLTextureDescriptor *q = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:i==5 ? MTLPixelFormatRGBA16Float : depth ? MTLPixelFormatR32Float : motion ? MTLPixelFormatRG32Float : MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
        q.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        t[i] = [d newTextureWithDescriptor:q];
        if(i!=5) [t[i] replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:depth ? (void *)z : motion ? (void *)mv : i==8 ? (void *)blank : i==3 ? (void *)old : (void *)pic bytesPerRow:W * (motion ? 8 : 4)];
    }
    id<MTLComputePipelineState> run = settle_pso(d, lib, layered);
    if (!run) return 1;
    id<MTLCommandBuffer> cb = [[d newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    int32_t fl[4] = { W / 16, H / 16, 2, layered ? 16 : 0 };

    [ce setComputePipelineState:run];
    [ce setTextures:t withRange:NSMakeRange(0, 9)];
    [ce setBuffer:around(d, lib, mid, &a, W, H) offset:0 atIndex:0]; [ce setBytes:&a length:sizeof a atIndex:1]; [ce setBuffer:camera offset:0 atIndex:2];
    [ce setBuffer:field offset:0 atIndex:3]; [ce setBuffer:scene offset:0 atIndex:4]; [ce setBytes:fl length:sizeof fl atIndex:5];
    [ce dispatchThreads:MTLSizeMake(W, H, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
    if (cb.error) { fprintf(stderr, "wmSettle: %s\n", cb.error.localizedDescription.UTF8String); return 1; }
    [t[5] getBytes:back bytesPerRow:W * 8 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    int n=0, bad=0;float largest=0,err=0;
    for(int y=H*3/4;y<H-1;y++)for(int x=W*3/5;x<W-1;x++){
        int pos=y*W+x;
        for(int off=1;off<=W;off+=W-1){
            float v=hypotf(back[4*pos]-back[4*(pos+off)],back[4*pos+1]-back[4*(pos+off)+1]);
            largest=fmaxf(largest,v);bad+=v>10;
        }
        float dy=y+.5f-H*.5f, D=step*.01f*dy/(.5f*H);
        float t=(D-1+sqrtf(1+D*D))/D;
        // t = (new y - horizon) / (midpoint y - horizon).
        float h=hypotf(x+.5f-W*.5f,dy);
        err+=fabsf(hypotf(back[4*pos],back[4*pos+1])-2*(t-1)*h);
        n++;
    }
    printf("%s D=%.2f mean vector length error %.2f px, largest adjacent jump %.2f px, >10: %d\n", layered ? "layered" : "SDR", step*.01f,err/n,largest,bad);
    return !isfinite(err) || largest > 10 || err / n > 10;
}

// Compare the midpoint of a drifting reflection over a moving texture to the
// known answer. Repeating stripes must move with the road in both paths.
static int glass_check(int test, int speed, BOOL layered, id<MTLDevice> d, id<MTLLibrary> lib)
{
    enum { W = 512, H = 320, N = W * H };
    static uint8_t old[N*4], blank[N*4], truth[N], pic[N * 4], back[N * 4]; static float z[N], mv[N * 2];
    struct { uint32_t w, h, ow, oh; float sx, sy; uint32_t reverse, flags; float f, invF, aspect, pad; } a = { W, H, W, H, 1, 1, 1, 1, 500, 1 / 500.f, 1, 0 };
    id<MTLBuffer> mid = [d newBufferWithLength:N * 8 options:0], camera = [d newBufferWithLength:16 options:0], field = [d newBufferWithLength:N * 8 options:0];
    id<MTLBuffer> scene = [d newBufferWithLength:256 + (W / 8) * (H / 8) * 16 options:0];
    float *light = (float *)scene.contents + 64; // behind the scene check
    for (int i = 0; i < (W / 8) * (H / 8) * 4; i++) light[i] = i % 4 == 3 ? 1.0f : 0.3f;
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {

        int i=y*W+x;
        int dx=speed, dy=speed/2, fx=x+dx/2, fy=y+dy/2;
        int drift=(int[]){0,4,10,0,0}[test];
        for(int k=0;k<3;k++) {
            float t=k==0?0:k==1?1:0.5f;
            float u=x+dx*t, v=y+dy*t;
            float X=x+drift*t, Y=y;
            float chord = X - 240 - 0.24f*(Y-130);
            float reflection = fminf(fminf(fabsf(chord)-8, 84-fabsf(chord)),fabsf(Y-221+0.002f*(X-170)*(X-170))-6);
            float edge = 0.5f+0.5f*tanhf(reflection*.68f);
            float scene = 88+10*sinf(.06f*u+.012f*v)+5*cosf(.081f*v-.016f*u)+2*sinf(.32f*v);
            float g=scene+edge*96;
            if(test==3) g=scene+((int)u%67<8?108:0);
            if(test==4) g=scene+((int)u%120<10?108:0);
            if(k==2){truth[i]=roundf(g);continue;}
            uint8_t *dst=k?old:pic;
            for(int j=0;j<4;j++) dst[i*4+j]=j==3?255:roundf(g);
        }
        z[i]=.5f; mv[i*2]=-dx; mv[i*2+1]=-dy;
        ((uint32_t*)mid.contents)[i]=fx<W&&fy<H?(900u<<22)|(uint32_t)(fy*W+fx):0;
    }
    id<MTLTexture> t[9];
    for (int i = 0; i < 9; i++) {
        BOOL depth = i == 0 || i == 6, motion = i == 1 || i == 7;
        MTLTextureDescriptor *q = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:depth ? MTLPixelFormatR32Float : motion ? MTLPixelFormatRG32Float : MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
        q.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        t[i] = [d newTextureWithDescriptor:q];
        [t[i] replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:depth ? (void *)z : motion ? (void *)mv : i==8 ? (void *)blank : i==3 ? (void *)old : (void *)pic bytesPerRow:W * (motion ? 8 : 4)];
    }
    id<MTLComputePipelineState> run = settle_pso(d, lib, layered);
    if (!run) return 1;
    id<MTLCommandBuffer> cb = [[d newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    int32_t fl[4] = { W / 16, H / 16, 2, layered ? 16 : 0 };

    NSError *e = nil;
    id<MTLLibrary> flow=[d newLibraryWithSource:FG_FLOW_SOURCE options:nil error:&e];
    id<MTLComputePipelineState> lightRun=[d newComputePipelineStateWithFunction:[flow newFunctionWithName:@"light"] error:&e];
    if (!lightRun) { fprintf(stderr,"light compilation failed\n"); return 1; }
    [ce setComputePipelineState:lightRun]; [ce setTexture:t[2] atIndex:0]; [ce setTexture:t[3] atIndex:1];
    [ce setBuffer:scene offset:0 atIndex:0];
    [ce dispatchThreads:MTLSizeMake(W/8,H/8,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
    [ce endEncoding]; ce=[cb computeCommandEncoder];
    [ce setComputePipelineState:run];
    [ce setTextures:t withRange:NSMakeRange(0, 9)];
    [ce setBuffer:around(d, lib, mid, &a, W, H) offset:0 atIndex:0]; [ce setBytes:&a length:sizeof a atIndex:1]; [ce setBuffer:camera offset:0 atIndex:2];
    [ce setBuffer:field offset:0 atIndex:3]; [ce setBuffer:scene offset:0 atIndex:4]; [ce setBytes:fl length:sizeof fl atIndex:5];
    [ce dispatchThreads:MTLSizeMake(W, H, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
    if (cb.error) { fprintf(stderr, "wmSettle: %s\n", cb.error.localizedDescription.UTF8String); return 1; }
    [t[5] getBytes:back bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];

    int bad=0,n=0; double err=0;
    for(int y=70;y<H-60;y++) for(int x=100;x<412;x++) {
        int i=y*W+x,v=abs(back[i*4]-truth[i]);
        err+=v; bad+=v>25; ++n;
    }
    printf("%s %-11s %3d %.3f %d/%d\n",layered ? "layered" : "SDR",(const char*[]){"glass-still","glass-4","glass-10","lane","lane-120"}[test],speed,err/n,bad,n);
    return err / n > (test >= 3 ? 1.0 : 18.0);
}
// Quarter-resolution luma from two views of a panning scene. The falloff
// depends on screen position, so it differs at the two ends of the motion.
static int scene_check(id<MTLDevice> d, BOOL cut)
{
    enum { W = 240, H = 135, DX = 42 };
    static uint8_t pic[2][W * H];
    static float mv[W * H * 2];
    id<MTLBuffer> scene = [d newBufferWithLength:256 options:0];
    id<MTLBuffer> bins = [d newBufferWithLength:(18 * 256 + 4) * 4 options:0];
    float *result = scene.contents;
    result[48] = result[52] = -0.8f; result[49] = result[53] = -0.6f;
    for (int k = 0; k < 2; ++k) for (int y = 0; y < H; ++y) for (int x = 0; x < W; ++x) {
        float u = 2 * (x + 0.5f) / W - 1, v = 2 * (y + 0.5f) / H - 1;
        float r = 0.5f * (u*u + v*v);
        float level = 150 + 60 * sinf(0.092f * (x - k * DX)) + 15 * cosf(0.08f * y);
        pic[k][y*W+x] = cut && k ? 10 : (uint8_t)(level * expf(result[48]*r + result[49]*r*r));
        mv[2*(y*W+x)] = DX;
    }
    id<MTLTexture> tex[3];
    for (int i = 0; i < 3; ++i) {
        MTLPixelFormat format = i == 2 ? MTLPixelFormatRG32Float : MTLPixelFormatR8Unorm;
        tex[i] = [d newTextureWithDescriptor:[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:W height:H mipmapped:NO]];
        [tex[i] replaceRegion:MTLRegionMake2D(0,0,W,H) mipmapLevel:0 withBytes:i == 2 ? (void *)mv : (void *)pic[i] bytesPerRow:i == 2 ? W*8 : W];
    }
    NSError *e = nil;
    id<MTLLibrary> lib = [d newLibraryWithSource:FG_FLOW_SOURCE options:nil error:&e];
    id<MTLCommandBuffer> cb = [[d newCommandQueue] commandBuffer];
    NSString *names[] = { @"histo", @"differ", @"verdict" };
    for (int k = 0; k < 3; ++k) {
        id<MTLFunction> f = [lib newFunctionWithName:names[k]];
        id<MTLComputePipelineState> kernel = f ? [d newComputePipelineStateWithFunction:f error:&e] : nil;
        if (!kernel) { fprintf(stderr, "%s: %s\n", names[k].UTF8String, e.localizedDescription.UTF8String); return 1; }
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:kernel];
        [ce setBuffer:k == 2 ? scene : bins offset:0 atIndex:0];
        if (!k) {
            float scale[] = { 1, 1 };
            [ce setTextures:tex withRange:NSMakeRange(0,3)];
            [ce setBytes:scale length:sizeof scale atIndex:1];
            [ce setBuffer:scene offset:0 atIndex:2];
        } else if (k == 1) [ce setBuffer:scene offset:0 atIndex:1];
        [ce dispatchThreads:MTLSizeMake(!k ? W : k == 1 ? 27 : 1, k ? 1 : H, 1)
            threadsPerThreadgroup:MTLSizeMake(k ? 1 : 8, k ? 1 : 8, 1)];
        [ce endEncoding];
    }
    [cb commit]; [cb waitUntilCompleted];
    if (cb.error) { fprintf(stderr, "scene: %s\n", cb.error.localizedDescription.UTF8String); return 1; }
    float raw = 1.0f;
    for (int j = 0; j < 3; ++j) {
        float sum = 0;
        for (int i = 0; i < 9; ++i) sum += result[1 + j*9 + i];
        raw = fminf(raw, sum / 9);
    }
    if (raw > 0.22f && fabsf(result[0] - raw) < 1e-5f && (result[30] > 0.22f) == cut && (result[28] > 0) != cut && result[29] == 1) return 0;
    fprintf(stderr, "cut %d, histogram %.3f, rawResult %.3f, sdrResult %.3f, pan %.0f, defocus %.0f\n", cut, raw, result[0], result[30], result[28], result[29]);
    return 1;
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
        if (edges_dark(d) || scene_check(d, NO) || scene_check(d, YES)) return 1;
        id<MTLLibrary> lib = [d newLibraryWithSource:projection() options:nil error:nil];
        if (shadow_check(0.5f, d, lib) || shadow_check(1.0f, d, lib)) return 1;
        if (settle(d, lib, CAR) || settle(d, lib, ROAD) || settle(d, lib, OUTLINE) || unified_borders_check(d, lib)) return 1;
        if (@available(macOS 26.0, *)) {
            if (![d supportsFamily:(MTLGPUFamily)1010]) return 0;
            if (divisions(d)) return 1;
            for (int k = 0; k < 5; ++k)
                for (int speed = 40; speed <= 120; speed += 40) @autoreleasepool {
                    if (glass_check(k, speed, YES, d, lib)) return 1;
                    if (k >= 3 && glass_check(k, speed, NO, d, lib)) return 1;
                }
            NSString *vectors = [projection() stringByReplacingOccurrencesOfString:@"output.write(half4(made, onTop.a), p);"
                                                                       withString:@"output.write(half4(half2(v),0.h,1.h), p);"];
            lib = [d newLibraryWithSource:vectors options:nil error:nil];
            for (int n = 50; n <= 225; n += 25) @autoreleasepool {
                if (road_check(n, YES, d, lib) || road_check(n, NO, d, lib)) return 1;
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
static id<MTLTexture> fg_scene_cover; // fg-scene.h
static BOOL fg_shadow_checks(void) { return NO; } // fg-scene.h's, off here as in the step before it grew the check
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
// The colour at (x, y) with the box's left edge at `box`; the box carries a pattern of its own along.
static float colour(int x, int y, int box)
{
    if (x >= box && x < box + BOX_W && y >= BOX_Y && y < BOX_Y + BOX_H) return 0.45f + grain(x - box, y - BOX_Y);
    return grain(x + 512, y);
}
static uint32_t pixel(float c)
{
    uint32_t v = (uint32_t)(c * 255.0f);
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
static double off(const uint32_t *made, int x0, int x1, int box)
{
    double sum = 0;
    int n = 0;
    for (int y = BOX_Y + 20; y < BOX_Y + BOX_H - 20; y++) for (int x = x0; x < x1; x++, n++) sum += fabs(value(made[y * OW + x]) - colour(x, y, box));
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
        ad.maxBufferBindCount = 6; ad.maxTextureBindCount = 9; // the bridge's own table
        id<MTL4ArgumentTable> at = [device newArgumentTableWithDescriptor:ad error:nil];
        id<MTLBuffer> numbers = [device newBufferWithLength:65536 options:MTLResourceStorageModeShared];
        make_resident(numbers);
        assert(fg_project_compile(device));
        assert(fg_settle_pso);
        MTLPixelFormat f = MTLPixelFormatRGBA8Unorm;
        id<MTLTexture> pic[3] = { picture(f, OW, OH), picture(f, OW, OH), picture(f, OW, OH) }, ui = picture(f, OW, OH), made = picture(f, OW, OH);
        id<MTLTexture> depth[3], motion[3];
        for (int n = 0; n < 3; n++) { depth[n] = picture(MTLPixelFormatR32Float, W, H); motion[n] = picture(MTLPixelFormatRG32Float, W, H); }
        uint32_t *px = malloc(OW * OH * 4);
        float *z = malloc(W * H * 4), *m = calloc(W * H, 8);
        const int was = 400, is = was + STEP; // in the last two pictures of three: the step looks at the motion before as well
        for (int n = 0; n < 3; n++) {
            int here = was + (n - 1) * STEP;
            for (int y = 0; y < OH; y++) for (int x = 0; x < OW; x++) px[y * OW + x] = pixel(colour(x, y, here));
            [pic[n] replaceRegion:MTLRegionMake2D(0, 0, OW, OH) mipmapLevel:0 withBytes:px bytesPerRow:OW * 4];
            for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
                int in = 2 * x >= here && 2 * x < here + BOX_W && 2 * y >= BOX_Y && 2 * y < BOX_Y + BOX_H;
                z[y * W + x] = in ? 0.5f : 0.01f;
                m[2 * (y * W + x)] = in ? -STEP / 2.0f : 0.0f; // in drawn pixels, to where it was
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
                                              60.0f, YES, !part, [NSMutableArray new], YES, NO));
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
        const int mid = was + STEP / 2;
        double box = off(px, mid + 12, mid + BOX_W - 12, mid), behind = off(px, was, mid - 6, mid), ahead = off(px, mid + BOX_W + 6, is + BOX_W, mid);
        // What the same places would be off by in a picture that only repeats the one before or the one after.
        double stale = off(px, mid + 12, mid + BOX_W - 12, was), moved = off(px, mid + 12, mid + BOX_W - 12, is);
        printf("fg-settle: flow 1/%lu: off by %.4f in the box halfway, %.4f where it left, %.4f where it comes (the box elsewhere: %.3f, %.3f)\n",
               (unsigned long)fg_flow_div(), box, behind, ahead, stale, moved);
        assert(box < 0.01 && stale > 0.05 && moved > 0.05 && behind < stale && ahead < stale);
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
        assert(fg_project_encode_mtl4(cb, at, numbers, &used, pic[0], pic[2], ui, made, depth[0], motion[0], 1.0f, 1.0f, 60.0f, YES, NO, [NSMutableArray new], YES, NO));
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
for div in 2 4; do
    WINMAC_METALFX_FG_SETTLE=1 WINMAC_METALFX_FG_FLOW_DIV=$div "$root/step"
done
echo 'FG settle checks passed'
