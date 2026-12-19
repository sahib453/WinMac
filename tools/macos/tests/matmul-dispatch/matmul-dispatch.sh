#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$(dirname "$0")/../../../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/winmac-matrix.XXXXXX")
trap 'rm -f "$work/check"; rmdir "$work"' EXIT
clang -O2 -fobjc-arc -framework Metal -framework Foundation -I"$root/tools/metal/frame-replay" -x objective-c "$here/check.m" -o "$work/check"
"$work/check"
