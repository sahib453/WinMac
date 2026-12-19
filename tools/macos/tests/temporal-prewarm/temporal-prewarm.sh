#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cd "$(dirname "$0")/../../../.."
work=$(mktemp -d)
trap 'rm -f "$work/test" && rmdir "$work"' EXIT
{
    cat tools/macos/metal-bridge/winmac-family.h
    sed -n '/^#import <AppKit\/AppKit.h>/,$p' tools/macos/metal-bridge/bridge.m
    cat "$here/test-main.m"
} | /usr/bin/clang -arch x86_64 -mmacosx-version-min=15.0 -fobjc-arc -x objective-c - \
    -iquote tools/metal/frame-replay -iquote tools/metal/bridge \
    tools/metal/bridge/dualsense.m -framework CoreAudio -framework GameController -framework CoreHaptics \
    -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -o "$work/test"
"$work/test"
