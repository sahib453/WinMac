#!/bin/bash
# Run the actual launcher with a stub device and capture its exported defaults.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cd "$(dirname "$0")/../../../.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/tools/macos/play" "$root/target/metal"
cp tools/macos/play/repro-native.sh "$root/tools/macos/play/"
cat "$here/stubs/gpu-family.sh" > "$root/target/metal/gpu-family"
chmod +x "$root/target/metal/gpu-family"
cat "$here/stubs/play-main-mac.sh" > "$root/tools/macos/play/play-main-mac.sh"
launch() {
    env -i PATH="$PATH" "$@" bash "$root/tools/macos/play/repro-native.sh" test.exe
}
for f in 1007 1008; do
    indirect=_
    if [ "$f" = 1008 ]; then indirect=4; fi
    test "$(launch FAMILY=$f)" = '_ _ _'
    test "$(launch FAMILY=$f EXPECT_INDIRECT=$indirect WINMAC_APPLE78=1)" = '1280x720 _ 0'
    test "$(launch FAMILY=$f EXPECT_INDIRECT=2 WINMAC_METAL_DIRECT_INDIRECT_COMPUTE=2 WINMAC_APPLE78=1)" = '1280x720 _ 0'
    test "$(launch FAMILY=$f EXPECT_INDIRECT=1 WINMAC_METAL_DIRECT_INDIRECT_COMPUTE=1 WINMAC_APPLE78=1 WINMAC_OUTPUT=1664x936 WINMAC_UPSCALER_MODE=quality WINMAC_METAL_RETINA=1)" = '1664x936 quality 1'
done
for f in 0 1006 1009 1010 1011; do
    test "$(launch FAMILY=$f WINMAC_APPLE78=1)" = '_ _ _'
done
test "$(launch FAMILY=1008 WINMAC_APPLE78=1 WINMAC_GPU=other)" = '_ _ _'
