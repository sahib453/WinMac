#!/bin/sh
# Verifies inline Metal 4 FX (MTL4FXTemporalScaler, MTL4FXSpatialScaler,
# MTL4FXFrameInterpolator, present_mtl4_body):
# 1. Builds the full dual-arch bridge (x86_64 .so + arm64 .dylib).
# 2. Verifies -DWINMAC_HAVE_MTL4=0 compiles cleanly at macOS 15.0 on both arches.
# 3. On macOS 26+ Apple Silicon, runs live GPU tests for:
#    - K_TEMPORAL_UPSCALE mode 0 -> inline MTL4FXTemporalScaler + FG snapshot
#    - K_TEMPORAL_UPSCALE mode 1 -> inline MTL4FXSpatialScaler
#    - Standalone MTL4FXFrameInterpolator creation & inline MTL4CommandBuffer encode.
set -eu
here=$(cd "$(dirname "$0")" && pwd)

ROOT=$(cd "$(dirname "$0")/../../../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/mtl4-fx-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

MINGW_CC=${WINDOWS_CC:-$(command -v x86_64-w64-mingw32-gcc || true)}
if [ -z "$MINGW_CC" ]; then
    echo "mtl4-fx.sh: x86_64-w64-mingw32-gcc not found" >&2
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

# Fit a saved counter again when the interpolated drawable changes size.
# Exercise the two call sites without opening a display or sampling FPS.
{
    printf '%s\n' '#import <Metal/Metal.h>' '#include <assert.h>' '#include <math.h>'
    sed -n '/^static CGSize hud_window_points;/p; /^struct fps_hud_uniform {/,/^};/p; /^static void fit_fps_hud(/,/^}/p' "$ROOT/tools/macos/metal-bridge/bridge/window.m" "$ROOT/tools/metal/bridge/layer-hud.h"
    cat "$here/hud-main-begin.m"
    sed -n '/^[[:space:]]*fit_fps_hud(&hud,/p' "$ROOT/tools/metal/bridge/mtl4-fx.h"
    cat "$here/hud-main-middle.m"
    sed -n '/^[[:space:]]*fit_fps_hud(&fg_hud_last,/p' "$ROOT/tools/metal/bridge/mtl4-fx.h"
    cat "$here/hud-main-end.m"
} > "$TMP/hud.m"
/usr/bin/clang -Wall -Wextra -Werror "$TMP/hud.m" -o "$TMP/hud"
"$TMP/hud"

# 3. Live MetalFX 4 GPU test.
{
    cat "$here/fx-smoke-prelude.m"
    for part in prelude init handles submit textures buffers; do
        sed -n '/^#define ABI /p; /^struct init_args /p; /^struct release_args /p; /^struct submit_args /p; /^struct wait_args /p; /^struct texture_args /p; /^struct new_buffer_args /p' "$ROOT/tools/macos/metal-bridge/bridge/$part.m"
    done
    cat "$here/fx-smoke-main.m"
} > "$TMP/fx_smoke.m"

/usr/bin/clang -arch arm64 -O2 -fobjc-arc -I"$ROOT" -framework Foundation -framework Metal -framework MetalFX \
    -x objective-c "$TMP/fx_smoke.m" -o "$TMP/fx_smoke"

WINMAC_METAL4_CMD=1 WINMAC_METAL_GPU_TIMES=1 WINMAC_METALFX_FG=1 WINMAC_METAL_NO_CACHE=1 \
    "$TMP/fx_smoke" "$TMP/out/arm64-unix/winmac_metal.dylib" > "$TMP/fx.log" 2>&1 || {
    cat "$TMP/fx.log"
    exit 1
}

grep -q 'Metal 4 command path active' "$TMP/fx.log"
grep -q 'MetalFX 4 temporal scaler created' "$TMP/fx.log"
grep -q 'MetalFX 4 spatial scaler created' "$TMP/fx.log"
if grep -qE 'mtl4 .* failed|MTL4CommandQueueError' "$TMP/fx.log"; then
    cat "$TMP/fx.log"
    exit 1
fi

echo "mtl4-fx.sh: dual-arch build, WINMAC_HAVE_MTL4=0 check, and live MetalFX 4 GPU test passed"
