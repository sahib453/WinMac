"""Inject timer creation failure into the driver's actual Start function offline."""
from pathlib import Path
import subprocess
import tempfile
import sys

root = Path(__file__).resolve().parents[3]
source = Path(sys.argv[1]) if len(sys.argv) > 1 else root / 'target/wine-arm64-src'
driver = Path('dlls/winecoreaudio.drv/coreaudio.c')
patch = root / 'tools/macos/patches-wine12/coreaudio-winmac-start.patch'
if not (source / driver).is_file():
    sys.exit(f"Missing {source / driver}. Pass the prepared ARM64 Wine source directory as argument 1.")
with tempfile.TemporaryDirectory() as tmp:
    copy = Path(tmp) / driver
    copy.parent.mkdir(parents=True)
    copy.write_bytes((source / driver).read_bytes())
    if 'client_Start serializes starts' not in copy.read_text():
        subprocess.run(['patch', '-f', '-p1', '-i', patch], cwd=tmp, check=True)
    code = copy.read_text()
    start = code[code.index('static NTSTATUS unix_start('):code.index('static NTSTATUS unix_stop(')]
    test = r"""
#include <assert.h>
#include <stddef.h>
typedef int NTSTATUS, WCHAR;
typedef void *HANDLE;
enum { S_OK, AUDCLNT_E_EVENTHANDLE_NOT_SET, AUDCLNT_E_NOT_STOPPED,
       AUDCLNT_E_DEVICE_INVALIDATED, STATUS_SUCCESS = 0, TRUE = 1,
       AUDCLNT_STREAMFLAGS_EVENTCALLBACK = 1 };
struct coreaudio_stream {
    int lock, flags, event, playing, cushion_frames, cushion_hold, cushion_waited_frames;
    HANDLE timer_thread;
};
struct start_params { struct coreaudio_stream *stream; int result; };
#define handle_get_stream(x) (x)
#define WARN(...) ((void)0)
static int calls;
static void os_unfair_lock_lock(int *lock) { assert(!*lock); *lock = 1; }
static void os_unfair_lock_unlock(int *lock) { assert(*lock); *lock = 0; }
static void unix_timer_loop(void *arg) {}
static int create_unix_thread(HANDLE *out, const WCHAR *name, void (*fn)(void *), void *arg)
{
    assert(!((struct coreaudio_stream *)arg)->lock);
    *out = arg;
    return ++calls == 1 ? -1 : 0;
}
""" + start + r"""
int main(void)
{
    struct coreaudio_stream s = {.flags = 1, .cushion_frames = 5};
    struct start_params p = {&s};
    unix_start(&p);
    assert(p.result == AUDCLNT_E_EVENTHANDLE_NOT_SET && !calls && !s.lock);
    s.event = 1;
    unix_start(&p);
    assert(p.result == AUDCLNT_E_DEVICE_INVALIDATED && calls == 1);
    assert(!s.timer_thread && !s.playing && !s.lock && !s.cushion_hold);
    unix_start(&p);
    assert(p.result == S_OK && s.timer_thread == &s && s.playing && s.cushion_hold);
    unix_start(&p);
    assert(p.result == AUDCLNT_E_NOT_STOPPED && calls == 2);
    s.playing = 0;
    unix_start(&p);
    assert(p.result == S_OK && calls == 2 && !s.lock);
    s = (struct coreaudio_stream){0};
    unix_start(&p);
    assert(p.result == S_OK && s.playing && !s.timer_thread && calls == 2);
}
"""
    exe = Path(tmp) / 'start'
    subprocess.run(['clang', '-Wall', '-Werror', '-x', 'c', '-', '-o', exe],
                   input=test, text=True, check=True)
    subprocess.run([exe], check=True, timeout=5)
print('event startup tests passed')
