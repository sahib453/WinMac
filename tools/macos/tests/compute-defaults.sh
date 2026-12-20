#!/bin/sh
# Inspect the settings passed to the runner without starting Wine or using a GPU.
set -eu
cd "$(dirname "$0")/../../.."
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
dir="$fixture/tools/macos"
mkdir -p "$dir" "$fixture/target/metal"
cp tools/macos/play-main-mac.sh tools/macos/rays.sh "$dir/"
cat >"$fixture/target/metal/gpu-family" <<'PROBE'
#!/bin/sh
echo "$TEST_FAMILY"
PROBE
cat >"$dir/winmac.sh" <<'STUB'
#!/bin/sh
set -u
echo "$WINMAC_METAL_SERIAL_COMPUTE/$WINMAC_METAL_DIRECT_INDIRECT_COMPUTE/$WINMAC_METAL_BARRIER_AFTER_PIPES"
STUB
chmod +x "$fixture/target/metal/gpu-family" "$dir/winmac.sh"

check() {
    family=$1 expected=$2
    shift 2
    got=$(env -i PATH="$PATH" WINMAC_GPU=metal TEST_FAMILY="$family" "$@" sh "$dir/play-main-mac.sh" test.exe)
    if [ "$got" != "$expected" ]; then
        echo "family $family $* expected $expected, got $got" >&2
        exit 1
    fi
    echo "family $family $* -> $got"
}
clear=d511f57ab09c0a90
fast=WINMAC_METAL_DIRECT_INDIRECT_COMPUTE=1
for family in 1009 1010; do
    check "$family" "direct/0/$clear" RAYS=1
    check "$family" "direct/2/$clear" RAYS=1 WINMAC_METAL_DIRECT_INDIRECT_COMPUTE=2
    check "$family" "0/1/$clear" RAYS=1 "$fast"
    check "$family" "direct/1/$clear" RAYS=0 "$fast"
    check "$family" "direct/1/" RAYS=1 "$fast" WINMAC_METAL_BARRIER_AFTER_PIPES=
    check "$family" "direct/1/other" RAYS=1 "$fast" WINMAC_METAL_BARRIER_AFTER_PIPES=other
    check "$family" "direct/1/$clear" RAYS=1 "$fast" WINMAC_METAL_SERIAL_COMPUTE=direct
    check "$family" "1/1/$clear" RAYS=1 "$fast" WINMAC_METAL_SERIAL_COMPUTE=1
done
for family in 1007 1008 1011; do
    check "$family" "direct/1/$clear" RAYS=1 "$fast"
    check "$family" "0/0/$clear" RAYS=0 WINMAC_METAL_SERIAL_COMPUTE=0
done
rm "$fixture/target/metal/gpu-family"
check missing "direct/1/$clear" RAYS=1 "$fast"
