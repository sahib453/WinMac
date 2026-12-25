#!/bin/sh
# WINMAC_HDR_SHADOWS (tools/metal/bridge/hdr.h): dark light is lifted, bright light and black stay, darker never ends up brighter, the
# colour is kept, and without the switch the picture is the one from before. The bridge's own shader on a ramp of grey and of a warm colour.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/hdr-shadows.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/test.m" <<'OBJC'
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <assert.h>
#include <dlfcn.h>
#include <math.h>
#include <pthread.h>
typedef unsigned long long u64; typedef int NTSTATUS;
static id<MTLDevice> device;
static struct { void (*on_main_thread)(dispatch_block_t); } *macdrv;
#pragma clang diagnostic ignored "-Wunused-function"
#include "hdr.h"
enum { N = 4000 };
static float pq(double y) { double p = pow(y, 0.1593017578125); return pow((0.8359375 + 18.8515625 * p) / (1 + 18.6875 * p), 78.84375); }
static double light(float v) { double p = pow(v, 1 / 78.84375); return pow(fmax(p - 0.8359375, 0) / (18.8515625 - 18.6875 * p), 1 / 0.1593017578125); }
static float in[2 * N][4], out[3][2 * N][4];
static double nits(int i) { return i ? 0.001 * pow(1e6, (i - 1) / (N - 2.0)) : 0; } // 0, then 0.001 to 1000
int main(void) { @autoreleasepool {
    device = MTLCreateSystemDefaultDevice(); id<MTLCommandQueue> q = [device newCommandQueue]; NSError *e = nil;
    const double warm[3] = { 1, 0.5, 0.2 };
    for (int i = 0; i < N; i++) for (int k = 0; k < 3; k++) in[i][k] = pq(nits(i) / 1e4), in[N + i][k] = pq(nits(i) * warm[k] / 1e4);
    const char *lifts[3] = { "0", "1.5", "4" };
    for (int s = 0; s < 3; s++) {
        setenv("WINMAC_HDR_SHADOWS", lifts[s], 1);
        id<MTLLibrary> l = hdr_library(@"kernel void ramp(device const float4 *a [[buffer(0)]], device float4 *b [[buffer(1)]], uint i [[thread_position_in_grid]]) { b[i] = float4(out_colour(a[i].xyz), 1); }", 0, &e);
        if (!l) { NSLog(@"%@", e); return 1; }
        id<MTLComputePipelineState> p = [device newComputePipelineStateWithFunction:[l newFunctionWithName:@"ramp"] error:&e]; assert(p);
        id<MTLBuffer> a = [device newBufferWithBytes:in length:sizeof in options:0], b = [device newBufferWithLength:sizeof in options:0];
        id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
        [en setComputePipelineState:p]; [en setBuffer:a offset:0 atIndex:0]; [en setBuffer:b offset:0 atIndex:1];
        [en dispatchThreads:MTLSizeMake(2 * N, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)]; [en endEncoding]; [cb commit]; [cb waitUntilCompleted];
        assert(cb.status == MTLCommandBufferStatusCompleted); memcpy(out[s], b.contents, sizeof in);
    }
    const double scale = 100.0 / 203;
    for (int s = 0; s < 3; s++) {
        double lift = atof(lifts[s]), dark = 0, bright = 0, off = 0, hue = 0; int falls = 0;
        for (int i = 1; i < N; i++) {
            double shown = light(out[s][i][1]) * 1e4, plain = nits(i) * scale, f = shown / plain;
            if (nits(i) > 0.05) { off = fmax(off, fabs(f / (1 + lift * exp(-plain / 2)) - 1)); if (nits(i) < 0.1) dark = f; }
            if (plain > 20) bright = fmax(bright, fabs(f - 1));
            if (out[s][i][1] < out[s][i - 1][1] - 1e-6f) falls++;
            if (nits(i) > 1) hue = fmax(hue, fabs(light(out[s][N + i][2]) / light(out[s][N + i][0]) / 0.2 - 1));
        }
        printf("lift %s: dark light x%.2f, off the formula by %.3f, light over 20 nits changed by %.4f, falls %d, colour off by %.3f, black %.5f\n", lifts[s], dark, off, bright, falls, hue, light(out[s][0][1]) * 1e4);
        assert(off < 0.03 && fabs(dark - 1 - lift) < 0.12 * (1 + lift) && bright < 0.01 && !falls && hue < 0.03 && light(out[s][0][1]) * 1e4 < 0.001);
    }
    puts("hdr shadows: ok");
} }
OBJC
xcrun clang -fobjc-arc -O1 -I "$ROOT/tools/metal/bridge" -framework AppKit -framework Metal -framework QuartzCore -framework CoreGraphics "$TMP/test.m" -o "$TMP/test"
"$TMP/test"
