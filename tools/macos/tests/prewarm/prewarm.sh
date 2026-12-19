#!/bin/bash
# Exercise the progress stream and failure propagation without Wine or game files.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cd "$(dirname "$0")/../../../.."
mkdir -p target
tmp=$(mktemp -d "$PWD/target/test-prewarm.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/tools/macos/play" "$tmp/target"
cp tools/macos/play/prewarm-metal.sh "$tmp/tools/macos/play/"
cd "$tmp"
export WINMAC_PREWARM_WINDOW=0
cat "$here/stubs/fake-wine.sh" > fake-wine
chmod +x fake-wine
run() { WINMAC_PREWARM=auto bash tools/macos/play/prewarm-metal.sh ./fake-wine app "Test Pack" 4; }
RESULT=fresh STATUS=0 run
RESULT=ready STATUS=0 run
grep -q '^WINMAC_END 0' target/prewarm.*
if RESULT=empty STATUS=0 run; then exit 1; fi
if RESULT=fresh STATUS=7 run; then exit 1; else [[ $? == 7 ]]; fi
grep -q '^WINMAC_END 7' target/prewarm.*

# A cache hit or a scan with no translations should never trigger a popup.
cat "$here/stubs/prewarm-window.sh" > target/prewarm-window
chmod +x target/prewarm-window
export WINMAC_PREWARM_WINDOW=1
RESULT=ready STATUS=0 run
RESULT=cached STATUS=0 run
RESULT=cold STATUS=0 run
for i in {1..30}; do
    [[ -s target/shown ]] && break
    sleep 0.1
done
[[ $(cat target/shown) == cold ]]

# Native ARM64 mode (empty wine arg) and Metal compute-PSO progress trigger.
cat "$here/stubs/fake-native.sh" > fake-native
chmod +x fake-native
rm -f target/shown
RESULT=metal_warm WINMAC_PREWARM=auto bash tools/macos/play/prewarm-metal.sh "" ./fake-native "Test Pack" 4
[[ ! -s target/shown ]]
RESULT=metal_cold WINMAC_PREWARM=auto bash tools/macos/play/prewarm-metal.sh "" ./fake-native "Test Pack" 4
for i in {1..30}; do
    [[ -s target/shown ]] && break
    sleep 0.1
done
[[ $(cat target/shown) == metal_cold ]]
