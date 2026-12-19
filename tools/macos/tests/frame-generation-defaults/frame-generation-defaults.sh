#!/bin/sh
# Capture the launcher defaults without running Wine or changing settings.ini.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cd "$(dirname "$0")/../../../.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cp tools/macos/play-main-mac.sh "$dir/"
cat "$here/stubs/winmac.sh" > "$dir/winmac.sh"
chmod +x "$dir/winmac.sh"
launch() {
    env -i PATH="$PATH" WINMAC_GPU=metal RAYS=0 "$@" sh "$dir/play-main-mac.sh" test.exe
}
test "$(launch)" = '1//1/'
test "$(launch WINMAC_METALFX_FG=0)" = '0/1/1/'
test "$(launch WINMAC_METALFX_FG_CLEAN=0)" = '1//0/1'
test "$(launch WINMAC_METALFX_FG=1 WINMAC_METALFX_FG_CLEAN=1)" = '1/1/1/1'
