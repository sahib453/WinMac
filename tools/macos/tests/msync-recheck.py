"""Exercise Wine's patched single wait without running Wine or a title."""
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[3]
source = Path(sys.argv[1]) if len(sys.argv) > 1 else root / 'target/wine-arm64-src'
path = Path('dlls/ntdll/unix/msync.c')
patch = root / 'tools/macos/patches-wine12/wine-msync2-recheck.patch'
if not (source / path).is_file():
    sys.exit(f"Missing {source / path}. Pass the prepared ARM64 Wine source directory as argument 1.")
with tempfile.TemporaryDirectory() as tmp:
    copy = Path(tmp) / path
    copy.parent.mkdir(parents=True)
    copy.write_bytes((source / path).read_bytes())
    if 'static int winmac_recheck;' not in copy.read_text():
        subprocess.run(['patch', '-f', '-p1', '-i', patch], cwd=tmp, check=True)
    code = copy.read_text()
    wait = code[code.index('static int winmac_recheck;'):code.index('static inline int check_shm_contention')]
    test = r"""
#include <assert.h>
#include <errno.h>
#include <stdint.h>
typedef int NTSTATUS;
typedef uint64_t ULONGLONG;
enum { STATUS_SUCCESS, STATUS_TIMEOUT, STATUS_PENDING, MSYNC_MUTEX };
enum { UL_COMPARE_AND_WAIT_SHARED = 3, ULF_NO_ERRNO = 0x1000000 };
struct mutex { int word, msync_type; };
static int calls;
static ULONGLONG update_timeout(ULONGLONG end) { return end; }
static int ulock_wait(int flags, void *addr, int expected, ULONGLONG ns)
{
    assert(++calls <= 4);
    if (!ns) return 0;
    if (ns == 1000) return -ETIMEDOUT;
    assert(ns == 250000000 && *(int *)addr == expected);
    if (calls == 1) return -EINTR;
    /* One whole interval without progress, then a state change without a wake. */
    if (calls == 3) __atomic_store_n((int *)addr, 1, __ATOMIC_RELEASE);
    return -ETIMEDOUT;
}
""" + wait + r"""
int main(void)
{
    struct mutex event = {0};
    ULONGLONG end = 10;
    assert(msync_wait_single(0, &event, NULL, 7) == STATUS_SUCCESS && calls == 1);
    winmac_recheck = 1;
    calls = 0;
    assert(msync_wait_single(0, &event, &end, 7) == STATUS_TIMEOUT && calls == 1);
    calls = 0;
    assert(msync_wait_single(0, &event, NULL, 7) == STATUS_PENDING && calls == 3);
    assert(event.word == 1);
    calls = 0;
    assert(msync_wait_single(0, &event, NULL, 7) == STATUS_PENDING && !calls);
}
"""
    exe = Path(tmp) / 'test'
    subprocess.run(['clang', '-include', 'stddef.h', '-Wall', '-Werror', '-x', 'c', '-', '-o', exe],
                   input=test, text=True, check=True)
    subprocess.run([exe], check=True, timeout=5)
print('msync single wait tests passed')
