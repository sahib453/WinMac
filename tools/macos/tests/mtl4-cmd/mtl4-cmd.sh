#!/bin/sh
# Verifies the opt-in Metal 4 live command path (WINMAC_METAL4_CMD=1):
# 1. Builds the full dual-arch bridge (x86_64 .so + arm64 .dylib).
# 2. Compiles the bridge with -DWINMAC_HAVE_MTL4=0 at macOS 15.0 on both arches.
# 3. On macOS 26+ Apple Silicon, loads arm64-unix/winmac_metal.dylib with
#    WINMAC_METAL4_CMD=1 and WINMAC_METAL_GPU_TIMES=1 and runs live GPU
#    command streams exercising K_FILL, K_COPY, K_BARRIER, K_CLEAR_UAV,
#    K_UPLOAD, K_COPY_TEXTURE, K_CLEAR_RECT, K_PASS/K_END_PASS, K_RESOLVE,
#    K_DOWNLOAD, K_DRAIN, and wait_serial().
set -eu
here=$(cd "$(dirname "$0")" && pwd)

ROOT=$(cd "$(dirname "$0")/../../../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/mtl4-cmd-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

MINGW_CC=${WINDOWS_CC:-$(command -v x86_64-w64-mingw32-gcc || true)}
if [ -z "$MINGW_CC" ]; then
    echo "mtl4-cmd.sh: x86_64-w64-mingw32-gcc not found" >&2
    exit 1
fi

# 1. Full dual-arch bridge build.
sh "$ROOT/tools/macos/metal-bridge/metal-bridge.sh" "$TMP/out" "$MINGW_CC"
test -f "$TMP/out/x86_64-unix/winmac_metal.so"
test -f "$TMP/out/arm64-unix/winmac_metal.dylib"
nm -gU "$TMP/out/x86_64-unix/winmac_metal.so" | grep -q ___wine_unix_call_funcs
nm -gU "$TMP/out/arm64-unix/winmac_metal.dylib" | grep -q ___wine_unix_call_funcs

# 2. Verify -DWINMAC_HAVE_MTL4=0 compiles cleanly on both x86_64 and arm64 at macOS 15.0.
for arch in x86_64 arm64; do
    /usr/bin/clang -include "$TMP/out/winmac-family.h" -arch "$arch" \
        -mmacosx-version-min=15.0 -DWINMAC_HAVE_MTL4=0 -O2 -fobjc-arc -Wall -Wno-unused-function \
        -Werror=unguarded-availability-new \
        -iquote "$ROOT/tools/metal/frame-replay" -iquote "$ROOT/tools/metal/bridge" \
        -I"$ROOT" -c -x objective-c "$ROOT/tools/macos/metal-bridge/bridge.m" -o "$TMP/bridge-$arch.o"
done

# 3. Live Metal 4 execution smoke test on macOS 26+ Apple Silicon.
{
    cat "$here/smoke-prelude.m"
    for part in prelude init handles submit textures buffers; do
        sed -n '/^#define ABI /p; /^struct init_args /p; /^struct release_args /p; /^struct submit_args /p; /^struct wait_args /p; /^struct texture_args /p; /^struct new_buffer_args /p' "$ROOT/tools/macos/metal-bridge/bridge/$part.m"
    done
    cat "$here/smoke-main.m"
} > "$TMP/smoke.m"

/usr/bin/clang -arch arm64 -O2 -fobjc-arc -framework Foundation -framework Metal \
    -x objective-c "$TMP/smoke.m" -o "$TMP/smoke"

WINMAC_METAL4_CMD=1 WINMAC_METAL_GPU_TIMES=1 WINMAC_METAL_NO_CACHE=1 \
    "$TMP/smoke" "$TMP/out/arm64-unix/winmac_metal.dylib" > "$TMP/smoke.log" 2>&1 || {
    cat "$TMP/smoke.log"
    exit 1
}

grep -q 'Metal 4 command path active' "$TMP/smoke.log"
if grep -qE 'mtl4 .* failed|MTL4CommandQueueError' "$TMP/smoke.log"; then
    cat "$TMP/smoke.log"
    exit 1
fi

# 4. Live Metal 4 queue-replacement test (WINMAC_MTL4_TEST_QUEUE_REPLACE=1).
WINMAC_METAL4_CMD=1 WINMAC_MTL4_TEST_QUEUE_REPLACE=1 WINMAC_METAL_NO_CACHE=1 \
    "$TMP/smoke" "$TMP/out/arm64-unix/winmac_metal.dylib" > "$TMP/recover.log" 2>&1 || {
    cat "$TMP/recover.log"
    exit 1
}

grep -q 'mtl4 replaced command queue #1 (reason=test-replace, at_serial=1, probe=ran)' "$TMP/recover.log"
grep -qE 'gen=2 probe_ms=[0-9]+ ev=[0-9]+->[0-9]+/[0-9]+ xev=[0-9]+->[0-9]+/[0-9]+' "$TMP/recover.log"
if grep -qE 'mtl4 .* failed|MTL4CommandQueueError' "$TMP/recover.log"; then
    cat "$TMP/recover.log"
    exit 1
fi

# 5. Deterministic stale-generation fault filtering test (retired-queue callbacks must not cascade).
{
cat "$here/gen-test-prelude.m"
sed -n '1,/^static int mtl4_wait_sem(/ { /^static int mtl4_wait_sem(/!p; }' "$ROOT/tools/metal/bridge/mtl4-cmd-state.h"
cat "$here/gen-test-main.m"
} > "$TMP/gen_test.m"
/usr/bin/clang -arch arm64 -mmacosx-version-min=15.0 -O2 -fobjc-arc -Werror=unguarded-availability-new \
    -iquote "$ROOT/tools/metal/bridge" -framework Foundation -framework Metal \
    -x objective-c "$TMP/gen_test.m" -o "$TMP/gen_test"
"$TMP/gen_test"

echo "mtl4-cmd.sh: dual-arch build, WINMAC_HAVE_MTL4=0 check, live Metal 4 GPU smoke, and queue-recovery test passed"
