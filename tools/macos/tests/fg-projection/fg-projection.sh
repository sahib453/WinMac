#!/bin/sh
# Exercise the exact pass recognizer and, on supported Macs, the live FG switch without title files.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cd "$(dirname "$0")/../../../.."
tmp=$(mktemp -d)
trap 'rm -f "$tmp/test"; rmdir "$tmp"' EXIT
{
    # The bridge compiler pre-includes this header.
    cat tools/macos/metal-bridge/winmac-family.h
    sed -n '/^#import <AppKit\/AppKit.h>/,$p' tools/macos/metal-bridge/bridge.m
    cat "$here/test-main.m"
} | /usr/bin/clang -mmacosx-version-min=15.0 -fobjc-arc -iquote tools/metal/frame-replay -iquote tools/metal/bridge -x objective-c - \
    tools/metal/bridge/dualsense.m -framework CoreAudio -framework GameController -framework CoreHaptics \
    -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -o "$tmp/test"
"$tmp/test"
echo "Frame projection pass checks passed"
