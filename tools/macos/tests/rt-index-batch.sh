#!/bin/sh
# Test the planner anywhere. Pass --metal to exercise the built arm64 bridge.
set -eu
root="$(cd "$(dirname "$0")/../../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/winmac-index.XXXXXX")"
trap 'rm -f "$tmp/check" "$tmp/run" "$tmp/log"; rmdir "$tmp"' EXIT
cc -std=c11 -O2 -Wall -Wextra -Werror -iquote "$root/tools/metal/bridge" -x c -o "$tmp/check" - <<'C'
#include <assert.h>
#include <stdint.h>
#include "rt-index-batch.h"

int main(void)
{
    uint64_t stream[(RT_INDEX_CAP + 1) * 10];
    RtIndexJob jobs[RT_INDEX_CAP];
    for (unsigned pass = 2; pass <= 3; ++pass) {
        unsigned src = pass == 2 ? 2 : 4;
        unsigned read = pass == 2 ? 20 : 40, written = pass == 2 ? 24 : 36;
        for (unsigned i = 0; i <= RT_INDEX_CAP; ++i) {
            uint64_t op[] = {32 | 10 << 16, pass, 1, src, 2, written * i, 3, 0, i, 7};
            for (unsigned k = 0; k < 10; ++k) stream[i * 10 + k] = op[k];
        }
        RtIndexPlan p = rt_index_plan(stream, (RT_INDEX_CAP + 1) * 10, read, 4096, sizeof jobs, jobs);
        assert(p.jobs == RT_INDEX_CAP && p.end == written * RT_INDEX_CAP);
        for (unsigned i = 0; i < p.jobs; ++i) {
            assert(jobs[i].src == src && jobs[i].dst == written * i);
            assert(jobs[i].count == 3 && jobs[i].most == i);
        }
        assert(!rt_index_plan(stream, 80, read - 1, 4096, sizeof jobs, jobs).jobs);
        assert(!rt_index_plan(stream, 80, read, 4096, 31, jobs).jobs);
        assert(rt_index_plan(stream, 89, read, 4096, sizeof jobs, jobs).jobs == 8);
        assert(rt_index_plan(stream, 90, read, written * 9 - 1, sizeof jobs, jobs).jobs == 8);

        // Stop at the first invalid command, even with valid commands after it.
        const uint64_t bad[][2] = {
            {0, 32 | 9 << 16}, {1, 5-pass}, {2, 3}, {2, 7}, {3, src + 1}, {3, UINT64_MAX - 3},
            {4, 1}, {4, 3}, {5, written * 8 - 4}, {5, UINT64_MAX - 3}, {6, 0},
            {6, UINT64_MAX}, {8, UINT64_C(1) << 32}, {9, 1}
        };
        for (unsigned i = 0; i < sizeof bad / sizeof *bad; ++i) {
            uint64_t *word = &stream[80 + bad[i][0]], saved = *word;
            *word = bad[i][1];
            assert(rt_index_plan(stream, 100, UINT64_MAX, UINT64_MAX, sizeof jobs, jobs).jobs == 8);
            *word = saved;
        }

        // Keep a run together across the 4096-triangle boundary.
        const unsigned uneven[] = {97, 4097, 4100, 790, 316};
        for (unsigned i = 0; i < 5; ++i) {
            stream[10 * i + 5] = i * (1u << 20);
            stream[10 * i + 6] = uneven[i];
        }
        p = rt_index_plan(stream, 50, 1 << 20, 5 << 20, sizeof jobs, jobs);
        assert(p.jobs == 5 && p.width == 256 && p.groups == (pass == 2 ? 9 : 17));
        // Do not extend a single long row with an unbounded tail of short ones.
        stream[6] = 65536;
        for (unsigned i = 1; i < 5; ++i) stream[10 * i + 6] = 1;
        assert(rt_index_plan(stream, 50, 1 << 20, 5 << 20, sizeof jobs, jobs).jobs == 4);
        // Two equal rows can fill the grid. One extra triangle needs another group.
        stream[15] = 1 << 25;
        stream[6] = stream[16] = pass == 2 ? 4194304 : 2097152;
        p = rt_index_plan(stream, 20, 1 << 26, 1 << 26, sizeof jobs, jobs);
        assert(p.jobs == 2 && p.width == 256 && p.groups == 8192);
        stream[6]++;
        assert(!rt_index_plan(stream, 20, 1 << 26, 1 << 26, sizeof jobs, jobs).jobs);
    }
}
C
"$tmp/check"
echo "Metal 4 index planner passed"

[ "${1:-}" = --metal ] || exit 0
lib=${2:-"$root/target/metal/arm64-unix/winmac_metal.dylib"}
[ -f "$lib" ] || { echo "Build the bridge first with tools/macos/metal-bridge.sh" >&2; exit 1; }
{
    cat <<'C'
#include <assert.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
typedef uint64_t u64;
C
    grep -E '^#define ABI |^struct (init_args|submit_args|new_buffer_args|wait_args) ' "$root/tools/macos/metal-bridge.sh"
    cat <<'C'
static _Atomic u64 serial, errors, gpu;
static uint32_t (**call)(void *);
static struct new_buffer_args in[2], out;
enum { UNIFORM, MIXED, UNEVEN, COPIES = 8 };
enum { LONG_STRIDE = (4100 * 12 + 4 + 255) & ~255 };

static int compare(const void *a, const void *b)
{
    u64 x = *(const u64 *)a, y = *(const u64 *)b;
    return (x > y) - (x < y);
}

static double median_us(u64 *ns)
{
    qsort(ns, 64, sizeof *ns, compare);
    return (ns[31] + ns[32]) / 2000.;
}

static void check(unsigned pass, unsigned shape)
{
    // Change input buffers between runs to keep each group independent.
    static const unsigned counts[] = {97, 4097, 4100, 790, 316};
    static const char *names[] = {"uniform", "mixed", "uneven"};
    static uint8_t expected[COPIES * 5 * LONG_STRIDE];
    static u64 words[COPIES * 64 * 10];
    unsigned mixed = shape == MIXED, jobs = shape == UNEVEN ? 5 : 64;
    unsigned stride = shape == UNEVEN ? LONG_STRIDE : 512, span = COPIES * jobs * stride;
    unsigned size = pass == 2 ? 2 : 4;
    memset(expected, 0x5a, span);
    for (unsigned i = 0; i < COPIES * jobs; i++) {
        struct new_buffer_args src = in[(i / jobs) % 2];
        unsigned n = shape == UNEVEN ? counts[i % jobs] : mixed ? 31 + i % 3 : 32;
        unsigned at = i * stride, offset = (i % jobs) * stride + size;
        unsigned most = shape == UNEVEN ? (pass == 2 ? 65536 : 4096) : mixed && i % 3 ? 7 : 0;
        // Overwrite the first result after a scalar fallback and a disjoint write.
        if (mixed && i % jobs == 6) { at -= 6 * stride; most = 1; }
        u64 gone = mixed && i % jobs == 4 ? src.handle : 0;
        u64 op[] = {32 | 10 << 16, pass, src.handle, offset, out.handle, at, n, 0, most, gone};
        memcpy(words + 10 * i, op, sizeof op);
        for (unsigned t = 0; t < n; t++) {
            unsigned high = (t + i % (2 * jobs)) % 9;
            uint32_t v[] = {1, high, 2};
            int invalid = most && (v[0] >= most || v[1] >= most || v[2] >= most);
            for (unsigned k = 0; k < 3; k++) {
                memcpy((void *)(uintptr_t)(src.cpu + offset + size * (3 * t + k)), &v[k], size);
                uint32_t want = gone || invalid ? 0 : v[k];
                memcpy(expected + at + size * (3 * t + k), &want, size);
            }
        }
        if (pass == 2 && n % 2) memset(expected + at + n * 6, 0, 6);
    }
    u64 cpu_ns[64], gpu_ns[64];
    for (int i = -8; i < 64; ++i) {
        struct submit_args a = {.stream = (uintptr_t)words, .words = 10 * COPIES * jobs};
        memset((void *)(uintptr_t)out.cpu, 0x5a, span);
        u64 before = gpu, start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
        assert(!call[7](&a) && a.ok);
        u64 elapsed = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start;
        struct wait_args w = {.serial = a.serial, .timeout_ms = 5000};
        assert(!call[8](&w) && w.done >= a.serial);
        for (int j = 0; j < 100 && gpu == before; ++j) usleep(1000);
        assert(!errors && gpu > before);
        assert(!memcmp(expected, (void *)(uintptr_t)out.cpu, span));
        if (i >= 0) { cpu_ns[i] = elapsed; gpu_ns[i] = gpu - before; }
    }
    printf("%u-bit %s, %u jobs per submit, median CPU submit %.2f us, GPU %.2f us\n",
           size * 8, names[shape], COPIES * jobs, median_us(cpu_ns), median_us(gpu_ns));
}

int main(int argc, char **argv)
{
    assert(argc == 2);
    void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    assert(lib && (call = dlsym(lib, "__wine_unix_call_funcs")));
    struct init_args a = {.abi = ABI, .completion = (uintptr_t)&serial, .errors = (uintptr_t)&errors,
                          .gpu_ns = (uintptr_t)&gpu};
    assert(!call[0](&a) && a.ok);
    for (unsigned i = 0; i < 2; ++i) {
        in[i].len = 5 * LONG_STRIDE;
        assert(!call[16](&in[i]) && in[i].ok);
    }
    out.len = COPIES * in[0].len;
    assert(!call[16](&out) && out.ok);
    for (unsigned pass = 2; pass <= 3; pass++) {
        check(pass, UNEVEN);
        check(pass, UNIFORM);
        check(pass, MIXED);
    }
}
C
} | /usr/bin/clang -O2 -Wall -Wextra -Werror -x c - -o "$tmp/run"
for mode in 0 1 1 0 0 1; do
    echo "WINMAC_METAL_RT_INDEX_BATCH=$mode"
    WINMAC_METAL4_CMD=1 WINMAC_METAL_RT_OVERLAP=1 WINMAC_METAL_RT_CLAMP_PLAIN=1 \
        WINMAC_METAL_RT_INDEX_BATCH=$mode "$tmp/run" "$lib" 2>"$tmp/log" || { cat "$tmp/log" >&2; exit 1; }
    grep -q 'Metal 4 command path active' "$tmp/log" || { cat "$tmp/log" >&2; exit 1; }
    for bits in 16 32; do
        hits=$(grep -c "grouped 5 plain $bits-bit index decodes" "$tmp/log" || true)
        [ "$hits" -eq "$mode" ] || { cat "$tmp/log" >&2; exit 1; }
    done
done
