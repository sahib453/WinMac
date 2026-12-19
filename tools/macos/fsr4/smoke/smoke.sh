#!/bin/sh
# Synthetic, windowless GPU functional check with independent input and output.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# The folder install.sh built the bridge against, where it noted one.
noted=$(cat "$here/../../../../target/metal-fsr4/fsr4-root" 2>/dev/null || true)
export WINMAC_FSR4_ROOT="${WINMAC_FSR4_ROOT:-${noted:-$HOME/Library/Application Support/fsr4-native-macos}}"
export WINMAC_FSR4="${WINMAC_FSR4:-1}"
sh "$here/../build/build.sh" "$WINMAC_FSR4_ROOT" "$tmp/adapter.o"
/usr/bin/clang++ -arch x86_64 -std=c++17 -fobjc-arc -mmacosx-version-min=26.0 -O2 \
    -I"$tmp" -framework Foundation -framework Metal -framework MetalFX \
    "$tmp/adapter.o" -x objective-c++ "$here/probe.mm" -o "$tmp/probe"
/usr/bin/codesign --force --sign - "$tmp/probe"
/usr/bin/codesign --verify "$tmp/probe"
"$tmp/probe"
