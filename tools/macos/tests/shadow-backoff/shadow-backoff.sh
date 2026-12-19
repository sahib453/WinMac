#!/bin/sh
# Exercise the CPU decision used before allocating a GPU route buffer.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cd "$(dirname "$0")/../../../.."
work=$(mktemp -d)
trap 'rm -f "$work/test"; rmdir "$work"' EXIT
clang -fobjc-arc -framework Foundation -framework Metal -Itools/metal/bridge \
    -x objective-c "$here/test.m" -o "$work/test"
"$work/test"
echo 'Shadow fallback checks passed'
