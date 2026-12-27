#!/bin/sh
# The sun's shadow for every pixel is the default on Apple family 10 (M5, M6), not on 7 to 9 or an unknown GPU.
# Captures the launcher defaults without running Wine, with stand-ins for the GPU probe and sysctl.
set -eu
cd "$(dirname "$0")/../../.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir -p "$dir/tools/macos" "$dir/target/metal" "$dir/bin"
cp tools/macos/play-main-mac.sh "$dir/tools/macos/"
cat > "$dir/tools/macos/winmac.sh" <<'STUB'
#!/bin/sh
echo "${WINMAC_FULL_SUN_SHADOWS-unset}"
STUB
cat > "$dir/target/metal/gpu-family" <<'STUB'
#!/bin/sh
[ -n "$TEST_FAMILY" ] || exit 1
echo "$TEST_FAMILY"
STUB
cat > "$dir/bin/sysctl" <<'STUB'
#!/bin/sh
case "$*" in *machdep.cpu.brand_string*) echo "$TEST_CHIP" ;; *) exec /usr/sbin/sysctl "$@" ;; esac
STUB
chmod +x "$dir/tools/macos/winmac.sh" "$dir/target/metal/gpu-family" "$dir/bin/sysctl"
launch() {
    family=$1; chip=$2; shift 2
    env -i PATH="$dir/bin:$PATH" TEST_FAMILY="$family" TEST_CHIP="$chip" WINMAC_GPU=metal RAYS=0 "$@" \
        sh "$dir/tools/macos/play-main-mac.sh" test.exe --console series-s
}
for chip in 'Apple M5' 'Apple M5 Pro' 'Apple M5 Max' 'Apple M6'; do test "$(launch 1010 "$chip")" = 1; done
test "$(launch 1007 'Apple M1 Max')" = unset
test "$(launch 1008 'Apple M2')" = unset
test "$(launch 1009 'Apple M4 Pro')" = unset
test "$(launch '' 'Apple M5')" = unset
test "$(launch 1010 'Apple M5' WINMAC_FULL_SUN_SHADOWS=0)" = 0
test "$(launch 1009 'Apple M4' WINMAC_FULL_SUN_SHADOWS=1)" = 1
echo "sun-shadows-default: ok"
