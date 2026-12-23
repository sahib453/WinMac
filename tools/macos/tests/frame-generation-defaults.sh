#!/bin/sh
# Capture the launcher defaults without running Wine or changing settings.ini.
set -eu
cd "$(dirname "$0")/../../.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cp tools/macos/play-main-mac.sh "$dir/"
cat > "$dir/winmac.sh" <<'STUB'
#!/bin/sh
set -u
echo "$WINMAC_METALFX_FG/$WINMAC_METALFX_FG_EXPLICIT/$WINMAC_METALFX_FG_CLEAN/$WINMAC_METALFX_FG_CLEAN_EXPLICIT"
STUB
chmod +x "$dir/winmac.sh"
launch() {
    env -i PATH="$PATH" WINMAC_GPU=metal RAYS=0 "$@" sh "$dir/play-main-mac.sh" test.exe
}
test "$(launch)" = '1//1/'
test "$(launch WINMAC_METALFX_FG=0)" = '0/1/1/'
test "$(launch WINMAC_METALFX_FG_CLEAN=0)" = '1//0/1'
test "$(launch WINMAC_METALFX_FG=1 WINMAC_METALFX_FG_CLEAN=1)" = '1/1/1/1'

# With only the ARM64 FSR bridge installed, all three defaults must use
# its family probe. Drive automatic bridge selection through both scripts.
scripts="$dir/tools/macos"
fsr="$dir/target/metal-arm64-fsr4"
mkdir -p "$scripts" "$fsr/aarch64-windows" "$fsr/aarch64-unix"
cp tools/macos/repro-native.sh tools/macos/play-main-mac.sh "$scripts/"
echo stub >"$fsr/aarch64-windows/winmac_metal.dll"
echo stub >"$fsr/aarch64-unix/winmac_metal.so"
printf '%s\n' '#!/bin/sh' 'echo "$FAMILY"' >"$fsr/gpu-family"
cat > "$scripts/winmac.sh" <<'STUB'
#!/bin/sh
echo "$WINMAC_METALFX_FG_SPACING/${WINMAC_NATIVE_ATOMICS-unset}/$WINMAC_METAL_PRESENT_FILTER"
STUB
chmod +x "$fsr/gpu-family" "$scripts/winmac.sh"
defaults_for() {
    family=$1
    shift
    env -i PATH="$PATH" FAMILY="$family" WINMAC_WINE_ARM64=1 WINMAC_FSR4=412 RAYS=0 "$@" \
        bash "$scripts/repro-native.sh" test.exe
}
test "$(defaults_for 1010)" = 1/1/metalfx
test "$(defaults_for 1009)" = 0/1/linear
test "$(defaults_for 1008)" = 0/unset/linear
test "$(defaults_for 1010 WINMAC_METALFX_FG_SPACING=0 WINMAC_NATIVE_ATOMICS=0 WINMAC_METAL_PRESENT_FILTER=nearest)" = 0/0/nearest
test "$(defaults_for 1009 WINMAC_METALFX_FG_SPACING=1)" = 1/1/linear

# A legacy bridge may lack the helper. Preserve the original fallback.
mv "$fsr/gpu-family" "$fsr/probe"
test "$(defaults_for 1010)" = 0/unset/linear
mkdir -p "$dir/target/metal"
printf '%s\n' '#!/bin/sh' 'echo 1009' >"$dir/target/metal/gpu-family"
chmod +x "$dir/target/metal/gpu-family"
test "$(defaults_for 1010)" = 0/1/linear
mv "$fsr/probe" "$fsr/gpu-family"
test "$(defaults_for 1010)" = 1/1/metalfx
