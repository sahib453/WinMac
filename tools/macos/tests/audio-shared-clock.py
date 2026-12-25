"""Compile the patched timing decisions with a simulated audio device, without Wine sources or hardware."""
from pathlib import Path
import subprocess
import tempfile

patch = Path(__file__).resolve().parents[1] / "patches-wine12/coreaudio-winmac-shared-clock.patch"
lines = patch.read_text().splitlines()
source = "\n".join(line[1:] for line in lines if line.startswith(("+", " ")))
helpers = source[source.index("static BOOL winmac_shared_clock"):source.index("static NTSTATUS unix_create_stream")]
setup = source[source.index("    if (winmac_shared_clock"):source.index("    stream->bufsize_frames =")]
test = r"""
#include <assert.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
enum { FALSE, TRUE };
typedef int BOOL, EDataFlow, AUDCLNT_SHAREMODE;
typedef uint32_t UINT32;
typedef int64_t REFERENCE_TIME;
enum { eRender, eCapture };
enum { AUDCLNT_SHAREMODE_SHARED, AUDCLNT_SHAREMODE_EXCLUSIVE };
#define FAILED(x) ((x) < 0)
#define min(a,b) ((a)<(b)?(a):(b))
#define max(a,b) ((a)>(b)?(a):(b))
static int muldiv(int a, int b, int c) { return ((int64_t)a*b+c/2)/c; }
static unsigned hardware, writes;
#define get_device_period_frame_range(d,f,lo,hi) (*(lo)=32, *(hi)=4096, 0)
#define set_device_period_frame_size(d,f,n) (writes++, hardware=(n), 0)
""" + helpers + r"""
static int reopen(int rate, int flow, int share)
{
    struct fmt { int nSamplesPerSec; } fmt = {48000};
    struct state { int flow, share; unsigned period_frames; int period; struct fmt *fmt; }
        state = {flow, share, 0, 0, &fmt}, *stream = &state;
    struct request { int period, result; } request = {0}, *params = &request;
    unsigned min_period_frames, max_period_frames;
    params->period = max(100000, muldiv(hardware, 10000000, rate));
    stream->period_frames = muldiv(params->period, fmt.nSamplesPerSec, 10000000);
""" + setup + r"""
    return stream->period;
end:
    abort();
}
int main(void)
{
    hardware = 512;
    unsetenv("WINMAC_AUDIO_SHARED_CLOCK");
    for (int i=0; i<8; i++) reopen(44100, eRender, AUDCLNT_SHAREMODE_SHARED);
    assert(writes == 8 && hardware > 900);
    setenv("WINMAC_AUDIO_SHARED_CLOCK", "1", 1);
    for (int rate=44100; rate<=48000; rate+=3900) {
        hardware = 512;
        writes = 0;
        for (int i=0; i<1000; i++)
            assert(reopen(rate, eRender, AUDCLNT_SHAREMODE_SHARED) == muldiv(512,10000000,rate));
        assert(!writes && hardware == 512);
    }
    reopen(48000, eCapture, AUDCLNT_SHAREMODE_SHARED);
    reopen(48000, eRender, AUDCLNT_SHAREMODE_EXCLUSIVE);
    assert(writes == 2);
}
"""
with tempfile.TemporaryDirectory() as tmp:
    exe = Path(tmp) / "audio-clock"
    subprocess.run(["clang", "-Wall", "-Werror", "-x", "c", "-", "-o", exe],
                   input=test, text=True, check=True)
    subprocess.run([exe], check=True)
print("Shared clock tests passed")
