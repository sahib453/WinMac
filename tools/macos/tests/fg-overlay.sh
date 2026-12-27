#!/bin/sh
# Apple family 10 settle path. Exercise the actual overlay kernels on synthetic
# straight-alpha planes with an odd width, short and long marker movements,
# a floating translucent card, a nearby reticle and stationary type.
set -eu
cd "$(dirname "$0")/../../.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cat > "$dir/test.m" <<'OBJC'
#import <Metal/Metal.h>
#include "fg-overlay-source.h"
#include <math.h>
#include <string.h>

typedef struct { uint8_t r, g, b, a; } Pixel;
enum { W = 801, H = 131, N = W * H, X = (W + 15) / 16, Y = (H + 15) / 16 };
enum Feature { MARKER, CARD, CROSSING };

static void cross(Pixel *plane, int cx, int cy, Pixel colour)
{
    for (int y = -19; y <= 19; ++y) for (int x = -19; x <= 19; ++x)
        if (abs(x) <= 3 || abs(y) <= 3) plane[(cy + y) * W + cx + x] = colour;
}

static int run(id<MTLDevice> d, id<MTLLibrary> lib, int dx, int dy, BOOL cut, int map, enum Feature feature)
{
    static Pixel cur[N], old[N], out[N], expected[N];
    memset(cur, 0, sizeof cur);
    memset(old, 0, sizeof old);
    int activeW = 120;
    if (map) for (int y = 0; y < H; ++y) for (int x = 0; x < activeW; ++x) {
        for (int k = 0; k < 2; ++k) {
            int u = x - k * dx, v = y - k * dy;
            int gray = map == 2 && ((u & 31) < 4 || (v & 15) < 3) ? 96 : 55;
            (k ? cur : old)[y * W + x] = (Pixel){ gray, gray, gray, 255 };
        }
    }
    BOOL fade = abs(dx) >= 300;
    if (feature == CROSSING) {
        // The moving marker's tile box touches the reticle's box at an empty corner.
        // The marker must cross the reticle without dragging it along.
        Pixel pink = { 240, 40, 110, 255 }, white = { 255, 255, 255, 255 };
        memset(expected, 0, sizeof expected);
        cross(old, 456, 40, pink);
        cross(cur, 456 + dx, 40 + dy, pink);
        cross(expected, 456 + dx / 2, 40 + dy / 2, pink);
        cross(old, 152, 72, white);
        cross(cur, 152, 72, white);
        cross(expected, 152, 72, white);
    } else if (feature == CARD) {
        // Floating translucent mission card with bright header bar and flat interior.
        int x0 = 60, y0 = 24, cw = 112, ch = 64;
        for (int y = 0; y < ch; ++y) for (int x = 0; x < cw; ++x) {
            Pixel c = y < 5 ? (Pixel){ 235, 50, 125, 255 }
                    : ((y >= 16 && y < 22 && (x % 9) < 6 && x > 10 && x < cw - 12) ? (Pixel){ 245, 245, 245, 255 }
                    : (Pixel){ 36, 40, 46, 220 });
            old[(y0 + y) * W + x0 + x] = cur[(y0 + y + dy) * W + x0 + x + dx] = c;
        }
    } else {
        for (int y = -8; y <= 8; ++y) for (int x = -8; x <= 8; ++x) {
            if (x * x + y * y > 64) continue;
            Pixel marker = { 240, 40, 110, 255 };
            int start = dx < -56 ? 540 : 56;
            old[(44 + y) * W + start + x] = marker;
            if (fade) marker.a = 191;
            cur[(44 + y + dy) * W + start + x + dx] = marker;
        }
    }
    // Stationary high-contrast glyph stroke and translucent antialiased outline.
    for (int y = 12; y < 84; ++y) {
        cur[y * W + 660] = old[y * W + 660] = (Pixel){ 255, 255, 255, 255 };
        cur[y * W + 661] = old[y * W + 661] = (Pixel){ 255, 255, 255, 255 };
        cur[y * W + 662] = old[y * W + 662] = (Pixel){ 255, 255, 255, 255 };
        cur[y * W + 663] = old[y * W + 663] = (Pixel){ 220, 200, 180, 128 };
    }
    // A new indicator has no correspondence and must not disappear or move.
    for (int y = 70; y < 88; ++y) for (int x = 710; x < 730; ++x) cur[y * W + x] = (Pixel){ 0, 255, 0, 255 };

    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> tex[3] = {
        [d newTextureWithDescriptor:desc],
        [d newTextureWithDescriptor:desc],
        [d newTextureWithDescriptor:desc]
    };
    MTLRegion rect = MTLRegionMake2D(0, 0, W, H);
    [tex[0] replaceRegion:rect mipmapLevel:0 withBytes:cur bytesPerRow:4 * W];
    [tex[1] replaceRegion:rect mipmapLevel:0 withBytes:old bytesPerRow:4 * W];
    id<MTLBuffer> field = [d newBufferWithLength:FG_HUD_HEADER + FG_HUD_CELL * X * Y options:0];
    memset(field.contents, 0xff, field.length);
    memset(field.contents, 0, FG_HUD_HEADER);
    id<MTLCommandBuffer> cb = [[d newCommandQueue] commandBuffer];
    float scene = cut ? 0.5f : 0.0f;
    NSString *names[] = { @"wmHudTiles", @"wmHudIcons", @"wmHudMotion", @"wmHudMid" };
    for (int k = 0; k < 4; ++k) {
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        NSError *e = nil;
        id<MTLFunction> f = [lib newFunctionWithName:names[k]];
        id<MTLComputePipelineState> kernel = f ? [d newComputePipelineStateWithFunction:f error:&e] : nil;
        if (!kernel) { fprintf(stderr, "%s: %s\n", names[k].UTF8String, e.localizedDescription.UTF8String); return 1; }
        [ce setComputePipelineState:kernel];
        [ce setTextures:tex withRange:NSMakeRange(0, 3)];
        [ce setBuffer:field offset:FG_HUD_HEADER atIndex:0];
        [ce setBytes:&scene length:4 atIndex:1];
        [ce setBuffer:field offset:0 atIndex:2];
        if (!k) [ce dispatchThreadgroups:MTLSizeMake(X, Y, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        else [ce dispatchThreads:MTLSizeMake(k == 3 ? W : X, k == 3 ? H : Y, 1) threadsPerThreadgroup:MTLSizeMake(k == 3 ? 16 : 8, 8, 1)];
        [ce endEncoding];
    }
    [cb commit]; [cb waitUntilCompleted];
    if (cb.error) { fprintf(stderr, "%s\n", cb.error.localizedDescription.UTF8String); return 1; }
    [tex[2] getBytes:out bytesPerRow:4 * W fromRegion:rect mipmapLevel:0];
    if (cut) return memcmp(cur, out, sizeof cur) != 0;

    double sx = 0, sy = 0, weight = 0;
    for (int y = 0; y < H; ++y) for (int x = 0; x < W; ++x) {
        Pixel p = out[y * W + x];
        if (x < 620 && feature == CROSSING) {
            if (memcmp(&p, &expected[y * W + x], sizeof p)) {
                fprintf(stderr, "marker crossing reticle differs at %d,%d\n", x, y);
                return 1;
            }
        } else if (x < 620) {
            double a = map ? (p.r - p.g) / 200.0 : p.a / 255.0;
            sx += x * a; sy += y * a; weight += a;
            if (!map && feature == MARKER && p.a && abs(p.r - 240) > 2) { fprintf(stderr, "transparent colour bled into marker\n"); return 1; }
        } else if (memcmp(&p, &cur[y * W + x], sizeof p)) {
            fprintf(stderr, "fixed or newly visible overlay changed at %d,%d (%d,%d,%d,%d vs %d,%d,%d,%d)\n",
                    x, y, p.r, p.g, p.b, p.a, cur[y*W+x].r, cur[y*W+x].g, cur[y*W+x].b, cur[y*W+x].a);
            return 1;
        }
    }
    if (feature == CROSSING) return 0;
    if (feature == CARD) {
        double wantArea = 5 * 112 + (64 - 5) * 112 * (220.0 / 255.0);
        // White text inside the card has alpha 255 instead of 220; allow its small positive contribution.
        if (weight < wantArea - 20 || weight > wantArea + 120
            || fabs(sx / weight - (60 + 55.5 + dx * 0.5)) > 1.2 || fabs(sy / weight - (24 + 31.5 + dy * 0.5)) > 1.2) {
            fprintf(stderr, "card moving %d,%d has area %.2f and centre %.2f,%.2f\n", dx, dy, weight, sx / weight, sy / weight);
            return 1;
        }
        return 0;
    }
    double area = 197 * (fade ? 191.0 / 255.0 : 1.0);
    int start = dx < -56 ? 540 : 56;
    if (fabs(weight - area) > 3 || fabs(sx / weight - (start + dx * 0.5)) > 0.4 || fabs(sy / weight - (44 + dy * 0.5)) > 0.4) {
        fprintf(stderr, "marker moving %d,%d has area %.2f and centre %.2f,%.2f\n", dx, dy, weight, sx / weight, sy / weight);
        return 1;
    }
    return 0;
}

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> d = MTLCreateSystemDefaultDevice();
        if (!d) { puts("fg-overlay: Metal unavailable"); return 0; }
        NSError *e = nil;
        MTLCompileOptions *o = [MTLCompileOptions new];
        o.languageVersion = MTLLanguageVersion2_3;
        id<MTLLibrary> lib = [d newLibraryWithSource:FG_OVERLAY_SOURCE options:o error:&e];
        if (!lib) { fprintf(stderr, "%s\n", e.localizedDescription.UTF8String); return 1; }
        if (run(d, lib, 11, 0, NO, 0, MARKER) || run(d, lib, 0, 16, NO, 0, MARKER) || run(d, lib, -13, -9, NO, 0, MARKER)
            || run(d, lib, 0, 0, NO, 0, MARKER) || run(d, lib, 11, 0, YES, 0, MARKER) || run(d, lib, -23, 0, NO, 1, MARKER)
            || run(d, lib, 11, 0, NO, 2, MARKER) || run(d, lib, 214, -18, NO, 0, MARKER) || run(d, lib, 186, -8, NO, 0, CARD)
            || run(d, lib, -340, 7, NO, 0, MARKER) || run(d, lib, 467, 32, NO, 0, MARKER)
            || run(d, lib, 467, 32, YES, 0, MARKER) || run(d, lib, -352, 0, NO, 0, CROSSING)) return 1;
        puts("FG overlay checks passed");
    }
    return 0;
}
OBJC
clang -Wall -Werror -fobjc-arc -mmacosx-version-min=15.0 -framework Foundation -framework Metal -Itools/metal/bridge "$dir/test.m" -o "$dir/test"
"$dir/test"
