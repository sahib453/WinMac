#!/bin/sh
# WINMAC_METAL_RT_ASIDE in the bridge (Metal 4, macOS 26+, Apple Silicon): ray structures built in place again every
# submission by marked commands, with other work after them, traced by K_RT_VIEW. Each trace has to see its own
# submission's structures: how many rays hit is known. Prints the GPU time with and without the marks.
# BRIDGE=<winmac_metal.dylib> tests one that is built; else the bridge is built here.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/rt-aside.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
if [ -z "${BRIDGE:-}" ]; then
    WINMAC_BRIDGE_ARCH=arm64 sh "$ROOT/tools/macos/metal-bridge.sh" "$TMP/out" none
    BRIDGE="$TMP/out/arm64-unix/winmac_metal.dylib"
fi
{
    cat <<'HDR'
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
typedef uint64_t u64;
HDR
    sed -n '/^#define ABI /p; /^#define OP_/p; /^struct init_args /p; /^struct submit_args /p; /^struct wait_args /p; /^struct new_buffer_args /p; /^struct rt_desc /p; /^struct structure_args /p' "$ROOT/tools/macos/metal-bridge.sh"
    cat <<'OBJC'
enum { ROUNDS = 48, SIDE = 512, TOPS = 3, INSTANCES = 700 };
struct record { float m[12]; uint32_t options, mask, table, user; u64 bottom; };
static uint32_t (**calls)(void *);
static struct new_buffer_args buffer(u64 len)
{
    struct new_buffer_args b = { .len = len };
    if (calls[16](&b) || !b.ok) { fprintf(stderr, "no buffer\n"); exit(6); }
    memset((void *)(uintptr_t)b.cpu, 0, len);
    return b;
}
static u64 fl(float a, float b) { uint32_t u[2]; memcpy(u, &a, 4); memcpy(u + 1, &b, 4); return u[0] | (u64)u[1] << 32; }
int main(int argc, char **argv)
{
    @autoreleasepool {
        void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
        calls = lib ? dlsym(lib, "__wine_unix_call_funcs") : NULL;
        if (!calls) { fprintf(stderr, "no bridge: %s\n", dlerror()); return 3; }
        static _Atomic u64 comp, errs, gpu_ns;
        struct init_args ia = { .abi = ABI, .completion = (u64)&comp, .errors = (u64)&errs, .gpu_ns = (u64)&gpu_ns };
        if (calls[0](&ia) || !ia.ok) { fprintf(stderr, "init failed: %s\n", ia.err); return 5; }
        // A sheet of triangles; in round r its first r + 1 of ROUNDS bands are at z 0 and the rest is far to the side.
        const u64 tris = SIDE * SIDE * 2, vbytes = tris * 36;
        struct new_buffer_args vb[2] = { buffer(vbytes * 8), buffer(16) };
        struct new_buffer_args counts = buffer(65536), big = buffer(64 << 20), inst = buffer((sizeof(struct record) * INSTANCES + 256) * ROUNDS * TOPS);
        // Eight different sheets are enough: round r uses sheet r % 8.
        for (int s = 0; s < 8; s++) {
            float *v = (float *)(uintptr_t)(vb[0].cpu + vbytes * s);
            for (int y = 0; y < SIDE; y++) for (int x = 0; x < SIDE; x++) {
                float off = y < (s + 1) * (SIDE / 8) ? 0 : 1000, x0 = x + off, y0 = y;
                float q[18] = { x0, y0, 0, x0 + 1, y0, 0, x0, y0 + 1, 0, x0 + 1, y0, 0, x0 + 1, y0 + 1, 0, x0, y0 + 1, 0 };
                memcpy(v, q, sizeof(q)); v += 18;
            }
        }
        u64 g[13] = { vb[0].handle, 0, 12, 30, 0, 0, 0, tris, 1, 0, 0, vbytes, 0 };
        struct rt_desc d[2] = { { .count = 1, .geometries = (u64)g, .usage = 1 }, { .top = 1, .count = INSTANCES } };
        struct structure_args sz = { .op = 0, .count = 2, .descs = (u64)d };
        if (calls[22](&sz) || !sz.ok) { printf("no ray tracing here: skipped\n"); return 0; }
        struct structure_args blas = { .op = 1, .size = d[0].size }, tlas[TOPS];
        if (calls[22](&blas) || !blas.ok) return 7;
        for (int t = 0; t < TOPS; t++) { tlas[t] = (struct structure_args){ .op = 1, .size = d[1].size }; if (calls[22](&tlas[t]) || !tlas[t].ok) return 7; }
        const u64 istep = sizeof(struct record) * INSTANCES + 256;
        for (int i = 0; i < ROUNDS * TOPS; i++) {
            uint8_t *at = (uint8_t *)(uintptr_t)(inst.cpu + istep * i);
            *(uint32_t *)at = INSTANCES;
            struct record *r = (struct record *)(at + 64);
            // One instance under the rays, the others beside it.
            for (int k = 0; k < INSTANCES; k++)
                r[k] = (struct record){ .m = { 1, 0, 0, k ? 3000.0f * k : 0, 0, 1, 0, 0, 0, 0, 1, 0 }, .mask = 255, .user = (uint32_t)(k + 1), .bottom = blas.resource_id };
        }
        double ms[2] = { 0, 0 };
        int bad = 0;
        for (int marks = 1; marks >= 0; marks--) for (int pass = 0; pass < 3; pass++) {
            const u64 A = marks ? OP_ASIDE : 0;
            uint32_t *c = (uint32_t *)(uintptr_t)counts.cpu;
            memset(c, 0, 65536);
            u64 last = 0;
            CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
            for (int r = 0; r < ROUNDS; r++) {
                u64 s[512], n = 0;
                s[n++] = 29 | 19ull << 16 | A;
                s[n++] = blas.handle; s[n++] = 1; s[n++] = d[0].scratch; s[n++] = 1; s[n++] = 0;
                memcpy(s + n, g, sizeof(g)); s[n + 1] = vbytes * (r % 8); n += 13;
                for (int t = 0; t < TOPS; t++) {
                    s[n++] = 30 | 9ull << 16 | A;
                    s[n++] = tlas[t].handle; s[n++] = 0; s[n++] = d[1].scratch;
                    s[n++] = inst.handle; s[n++] = istep * (r * TOPS + t) + 64; s[n++] = inst.handle; s[n++] = istep * (r * TOPS + t); s[n++] = INSTANCES;
                }
                s[n++] = 2 | 1ull << 16;
                // Work of the frame that no structure is part of.
                for (int k = 0; k < 6; k++) {
                    s[n++] = 4 | 5ull << 16; s[n++] = big.handle; s[n++] = 0; s[n++] = 64 << 20; s[n++] = (u64)k;
                    s[n++] = 2 | 1ull << 16;
                }
                // Every other round in a submission of its own, so the wait has to reach across submissions.
                if (r & 1) {
                    struct submit_args sa = { .stream = (u64)s, .words = n };
                    if (calls[7](&sa) || !sa.ok) { fprintf(stderr, "submit failed at %llu\n", sa.bad); return 8; }
                    n = 0;
                }
                for (int t = 0; t < TOPS; t++) {
                    s[n++] = 31 | 8ull << 16;
                    s[n++] = tlas[t].handle; s[n++] = counts.handle; s[n++] = 16 * (r * TOPS + t); s[n++] = 256ull | 256ull << 32;
                    s[n++] = fl(SIDE / 2, SIDE / 2); s[n++] = fl(SIDE / 2, 10); s[n++] = fl(-1, 1);
                }
                struct submit_args sa = { .stream = (u64)s, .words = n };
                if (calls[7](&sa) || !sa.ok) { fprintf(stderr, "submit failed at %llu\n", sa.bad); return 8; }
                last = sa.serial;
                if (r % 4 == 3) { struct wait_args w = { .serial = last, .timeout_ms = 10000 }; if (calls[8](&w) || w.done < last) { fprintf(stderr, "a wait timed out\n"); return 9; } }
            }
            // (WINMAC_METAL_COMPLETION_EARLY=0: `comp` moves in the callbacks alone, after `errs`.)
            for (int i = 0; i < 10000 && atomic_load(&comp) < last; i++) usleep(1000);
            if (atomic_load(&comp) < last) { fprintf(stderr, "the callbacks did not come\n"); return 10; }
            double wall = (CFAbsoluteTimeGetCurrent() - t0) * 1000 / ROUNDS;
            if (!pass || wall < ms[marks]) ms[marks] = wall;
            for (int r = 0; r < ROUNDS; r++) for (int t = 0; t < TOPS; t++) {
                uint32_t want = 256 * 32 * (r % 8 + 1), got = c[4 * (r * TOPS + t)], ids = c[4 * (r * TOPS + t) + 1];
                if (got != want || ids != want) { if (bad++ < 8) fprintf(stderr, "marks %d round %d top %d: %u rays hit (ids %u), %u should\n", marks, r, t, got, ids, want); }
            }
        }
        if (atomic_load(&errs)) { fprintf(stderr, "%llu GPU errors\n", atomic_load(&errs)); return 11; }
        printf("%.2f ms a round with the marks, %.2f without; %d wrong traces\n", ms[1], ms[0], bad);
        return bad ? 1 : 0;
    }
}
OBJC
} > "$TMP/t.m"
/usr/bin/clang -arch arm64 -O2 -fobjc-arc -framework Foundation -x objective-c "$TMP/t.m" -o "$TMP/t"
WINMAC_METAL4_CMD=1 WINMAC_METAL_NO_CACHE=1 WINMAC_METAL_COMPLETION_EARLY=0 "$TMP/t" "$BRIDGE" > "$TMP/log" 2>&1 || { cat "$TMP/log"; exit 1; }
grep 'queue replaced' "$TMP/log" || true
grep -v 'GPU family' "$TMP/log" | tail -4
echo "rt-aside.sh passed"
