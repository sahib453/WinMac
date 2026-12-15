#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
cache=${1:?Expected the verified HairOnly VSH2}
work=$(mktemp -d "${TMPDIR:-/tmp}/exchange-test.XXXXXX")
trap 'rm -f "$work"/{check,original,output,uniform,lighting,damaged}; rmdir "$work"' EXIT
unset WINMAC_LIGHTLIST_30 WINMAC_LIGHTLIST_DXIL
export WINMAC_MSC_LIB="${WINMAC_MSC_LIB:-$root/target/wine-cx/lib/external/D3DMetal.framework/Versions/A/Resources/libmetalirconverter.dylib}"
export WINMAC_EXCHANGE_28=1 WINMAC_METAL_NO_CACHE=1
bridge="$root/target/metal/x86_64-unix/winmac_metal.so"
test "$(shasum -a 256 < "$cache" | cut -d' ' -f1)" = e073d4e55f0ea3d7a8878c3fabcad3ca1f5f5a3ab4b5b92d38c2a242213100ce
(cd "$root" && cargo run --quiet --locked --offline -p winmac-shader --example matmul_dxil -- hair) < "$cache" > "$work/original"
(cd "$root" && cargo run --quiet --locked --offline -p winmac-shader --example matmul_dxil -- hair uniform) < "$cache" > "$work/uniform"
optimized="$work/uniform"
{
    printf '%s\n' '#import <Foundation/Foundation.h>' '#include <dlfcn.h>' 'typedef uint64_t u64;'
    sed -n '/^#define ONLY_CACHED /p; /^#define ABI /p; /^struct init_args /p; /^struct pipeline_args /p; /^struct release_args /p' "$root/tools/macos/metal-bridge.sh"
    cat <<'OBJC'
int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc!=3) return 1;
        void *library=dlopen(argv[1],RTLD_NOW|RTLD_LOCAL);
        if (!library) { fprintf(stderr,"%s\n",dlerror()); return 1; }
        uint32_t (**calls)(void *)=dlsym(library,"__wine_unix_call_funcs");
        struct init_args init={.abi=ABI};
        if (!calls || calls[0](&init) || !init.ok) return 1;
        NSData *program=[NSData dataWithContentsOfFile:@(argv[2])];
        struct pipeline_args pipeline={.dxil=(uintptr_t)program.bytes,.len=program.length};
        if (getenv("TEST_EARLY_MISS")) {
            // Warm the original alone in memory. A cache-only lookup must
            // defer to first use, then the warm variant must work as well.
            const char *option = getenv("TEST_LIGHTLIST") ? "WINMAC_LIGHTLIST_30" : "WINMAC_EXCHANGE_28";
            setenv(option,"0",1);
            struct pipeline_args warm=pipeline;
            if (calls[6](&warm) || warm.ok!=1 || !warm.handle) return 2;
            struct release_args release={.handle=warm.handle};
            calls[5](&release);
            setenv(option,"1",1);
            struct pipeline_args early=pipeline;
            early.kind=ONLY_CACHED;
            if (calls[6](&early) || early.ok!=2 || early.handle) return 3;
            struct pipeline_args retry=pipeline;
            if (calls[6](&retry) || retry.ok!=1 || !retry.handle) return 4;
            release.handle=retry.handle;
            calls[5](&release);
            pipeline.kind=ONLY_CACHED;
        }
        if (calls[6](&pipeline) || pipeline.ok!=1 || !pipeline.handle) {
            fprintf(stderr,"%s\n",pipeline.err);
            return 1;
        }
        struct release_args release={.handle=pipeline.handle};
        calls[5](&release);
        return pipeline.threads_x!=8 || pipeline.threads_y!=8 || pipeline.threads_z!=1;
    }
}
OBJC
} | /usr/bin/clang -arch x86_64 -O2 -fobjc-arc -framework Foundation -x objective-c - -o "$work/check"
WINMAC_EXCHANGE_28=0 WINMAC_EXCHANGE_DXIL="$optimized" "$work/check" "$bridge" "$work/original" > "$work/output" 2>&1 || { cat "$work/output"; exit 1; }
if grep -q 'exchange28:' "$work/output"; then exit 1; fi
for candidate in "$optimized" "$work/original" "$work/absent"; do
    WINMAC_EXCHANGE_DXIL="$candidate" "$work/check" "$bridge" "$work/original" > "$work/output" 2>&1 || { cat "$work/output"; exit 1; }
    if [[ "$candidate" == "$optimized" ]]; then
        grep 'exchange28: uniform HairOnly active=1' "$work/output"
    else
        grep 'exchange28: original pipeline' "$work/output"
    fi
done
TEST_EARLY_MISS=1 WINMAC_EXCHANGE_DXIL="$optimized" "$work/check" "$bridge" "$work/original" > "$work/output" 2>&1 || { cat "$work/output"; exit 1; }
test "$(grep -c 'exchange28: uniform HairOnly active=1' "$work/output")" = 2
(cd "$root" && cargo run --quiet --locked --offline -p winmac-shader --example matmul_dxil -- hair lighting) < "$cache" > "$work/lighting"
test "$(shasum -a 256 < "$work/lighting" | cut -d' ' -f1)" = 02f8e193b4db074863d446cb5e7931022b7d2fe8461e06725a309a85e5f9e34c
python3 - "$work" <<'PY'
from pathlib import Path
import sys
folder = Path(sys.argv[1])
data = bytearray((folder/"lighting").read_bytes())
data[4096] ^= 1
(folder/"damaged").write_bytes(data)
PY
export WINMAC_EXCHANGE_DXIL="$optimized"
TEST_EARLY_MISS=1 TEST_LIGHTLIST=1 WINMAC_LIGHTLIST_DXIL="$work/lighting" \
    "$work/check" "$bridge" "$work/original" > "$work/output" 2>&1 || { cat "$work/output"; exit 1; }
test "$(grep -c 'light30: light-list HairOnly active=1' "$work/output")" = 2
test "$(grep -c 'exchange28: uniform HairOnly active=1' "$work/output")" = 1
for candidate in "$work/lighting" "$work/damaged" "$work/absent"; do
    WINMAC_LIGHTLIST_30=1 WINMAC_LIGHTLIST_DXIL="$candidate" "$work/check" "$bridge" "$work/original" > "$work/output" 2>&1
    if [[ "$candidate" == "$work/lighting" ]]; then
        grep 'light30: light-list HairOnly active=1' "$work/output"
        if grep -q 'exchange28:' "$work/output"; then exit 1; fi
    else
        grep 'light30: fallback' "$work/output"
        grep 'exchange28: uniform HairOnly active=1' "$work/output"
    fi
done
export WINMAC_EXCHANGE_28=0
WINMAC_LIGHTLIST_30=1 WINMAC_LIGHTLIST_DXIL="$work/lighting" "$work/check" "$bridge" "$work/original" > "$work/output" 2>&1
grep 'light30: light-list HairOnly active=1' "$work/output"
WINMAC_LIGHTLIST_30=1 WINMAC_LIGHTLIST_DXIL="$work/damaged" "$work/check" "$bridge" "$work/original" > "$work/output" 2>&1
grep 'light30: fallback' "$work/output"
if grep -q 'exchange28:' "$work/output"; then exit 1; fi
WINMAC_LIGHTLIST_30=0 WINMAC_LIGHTLIST_DXIL="$work/lighting" "$work/check" "$bridge" "$work/original" > "$work/output" 2>&1
if grep -Eq 'light30:|exchange28:' "$work/output"; then exit 1; fi
echo 'Exchange bridge checks passed'
