#!/bin/sh
# WINMAC_SHORT_YIELD (tools/macos/patches/ntdll-short-yield.patch): takes the patch's yield_core out of it and holds it
# against sched_yield, which Wine calls without the patch. Checks that a thread which polls does not burn a core, that a
# short wait ends as soon as it did, and that beside busy threads of a lower rank a poll is not held back. Prints the
# figures of both. Takes about 8 s. Needs no Wine, GPU or title, but a Mac with little else to do. x86_64 under Rosetta,
# as the title runs, or the Mac's own code without it (or with NATIVE=1).
set -eu

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
PATCH="$ROOT/tools/macos/patches/ntdll-short-yield.patch"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/short-yield-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

ARCH=$(uname -m)
if [ "${NATIVE:-0}" != 1 ] && arch -x86_64 /usr/bin/true 2> /dev/null; then ARCH=x86_64; fi

sed -n '/^+static void yield_core(void)$/,/^[+ ]}$/s/^[+ ]//p' "$PATCH" > "$TMP/yield-core.h"
grep -q swtch "$TMP/yield-core.h" || { echo "FAIL: no yield_core in $PATCH" >&2; exit 1; }

cat > "$TMP/test.c" <<'C'
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/param.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>
#define min(a, b) MIN(a, b)
#include "yield-core.h"

enum { MOST = 4096 };
static _Atomic int stop, ended, seen, patched;
static _Atomic uint64_t flag, asked, answered;
static double late[MOST];

static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
// The thread's processor time, in nanoseconds. (CLOCK_THREAD_CPUTIME_ID counts in the wrong unit under Rosetta.)
static uint64_t cpu(void)
{
    thread_basic_info_data_t t;
    mach_msg_type_number_t n = THREAD_BASIC_INFO_COUNT;
    thread_info(pthread_mach_thread_np(pthread_self()), THREAD_BASIC_INFO, (thread_info_t)&t, &n);
    return (t.user_time.seconds + t.system_time.seconds) * 1000000000ull
        + (t.user_time.microseconds + t.system_time.microseconds) * 1000ull;
}
static void give_way(void)
{
    if (patched) yield_core();
    else sched_yield();
}
static void rank(int importance)
{
    thread_precedence_policy_data_t p = { importance };
    thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_PRECEDENCE_POLICY, (thread_policy_t)&p,
                      THREAD_PRECEDENCE_POLICY_COUNT);
}
static int up(const void *a, const void *b)
{
    const double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y;
}
static void work(uint64_t ns)
{
    const uint64_t end = now() + ns;
    while (now() < end) {}
}

// Busy threads, all at the rank a thread has that asks for none.
static void *busy(void *x)
{
    while (!stop) work(100000);
    return x;
}
// Polls for the next value of the flag, which is the time it was set.
static void *poller(void *x)
{
    uint64_t last = flag;
    rank(18); // THREAD_PRIORITY_HIGHEST in a process above normal
    while (!ended) {
        const uint64_t f = flag;
        if (f == last) { give_way(); continue; }
        last = f;
        if (seen < MOST) late[seen++] = (now() - f) / 1e3;
    }
    return x;
}
// How late the poller sees the flag: the mean and the most, in microseconds.
static double poll_beside(int n, double *most)
{
    pthread_t threads[64], p;
    double sum = 0;
    stop = ended = seen = 0;
    for (int i = 0; i < n; i++) pthread_create(&threads[i], NULL, busy, NULL);
    pthread_create(&p, NULL, poller, NULL);
    rank(32);
    for (const uint64_t end = now() + 1200000000ull; now() < end;) {
        usleep(2000 + arc4random_uniform(3000));
        flag = now();
    }
    usleep(20000);
    ended = 1;
    pthread_join(p, NULL);
    stop = 1;
    for (int i = 0; i < n; i++) pthread_join(threads[i], NULL);
    qsort(late, seen, sizeof *late, up);
    for (int i = 0; i < seen; i++) sum += late[i];
    *most = seen ? late[seen - 1] : 0;
    return seen ? sum / seen : 0;
}

// Answers each question after as many nanoseconds as it asks for.
static void *partner(void *x)
{
    for (uint64_t last = 0; !stop;) {
        const uint64_t a = asked;
        if (a == last) continue;
        last = a;
        work(a & 0xfffffff);
        answered = a;
    }
    return x;
}
// The median time a wait of `ns` takes, in microseconds, with 10 us of work between two.
static double wait_of(uint64_t ns)
{
    enum { WAITS = 301 };
    static uint64_t n;
    double took[WAITS];
    pthread_t p;
    stop = 0;
    pthread_create(&p, NULL, partner, NULL);
    for (int i = 0; i < WAITS; i++) {
        const uint64_t a = ++n << 28 | ns, from = now();
        asked = a;
        while (answered != a) give_way();
        took[i] = (now() - from) / 1e3;
        work(10000);
    }
    stop = 1;
    pthread_join(p, NULL);
    qsort(took, WAITS, sizeof *took, up);
    return took[WAITS / 2];
}

// The part of a core that 300 ms of polling takes, in percent.
static double burnt(void)
{
    const uint64_t from = now(), c = cpu();
    while (now() - from < 300000000) give_way();
    return 100.0 * (cpu() - c) / (now() - from);
}

int main(void)
{
    static const char *const names[] = { "sched_yield", "yield_core" };
    double part[2], shorter[2], longer[2], mean[2], most[2];
    int cores = 8, failed = 0;
    size_t size = sizeof cores;
    sysctlbyname("hw.ncpu", &cores, &size, NULL, 0);
    const int n = MIN(cores + cores / 2, 64);
    for (int way = 0; way < 2; way++) {
        patched = way;
        part[way] = burnt();
        shorter[way] = wait_of(50000);
        longer[way] = wait_of(1000000);
        mean[way] = poll_beside(n, &most[way]);
        printf("%s: polling takes %.0f %% of a core; a wait of 50 us ends after %.1f us, one of 1 ms after %.0f; "
               "beside %d busy threads a poll is %.0f us late, %.0f at most\n",
               names[way], part[way], shorter[way], longer[way], n, mean[way], most[way]);
    }
#define CHECK(ok, ...) do { if (!(ok)) { failed = 1; fprintf(stderr, "FAIL: " __VA_ARGS__); fputc('\n', stderr); } } while (0)
    CHECK(part[1] < 30, "polling takes %.0f %% of a core", part[1]);
    CHECK(shorter[1] < shorter[0] + 10, "a wait of 50 us ends %.1f us later", shorter[1] - shorter[0]);
    CHECK(longer[1] < longer[0] + 150, "a wait of 1 ms ends %.0f us later", longer[1] - longer[0]);
    CHECK(mean[1] < 200 || mean[1] < mean[0], "beside busy threads a poll is %.0f us late", mean[1]);
    if (!failed) puts("ok");
    return failed;
}
C
xcrun clang -arch "$ARCH" -O2 -Wall -Wextra -Werror -Wno-unused-parameter "$TMP/test.c" -o "$TMP/test"
"$TMP/test"
