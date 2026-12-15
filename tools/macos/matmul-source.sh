#!/bin/sh
set -eu
metal="$(dirname "$0")/../metal/frame-replay"
printf 'static NSString *const mm25Source = @""\n'
{
    sed '/^kernel void layout_reference/,$d' "$metal/matmul-layout.metal"
    cat "$metal/matmul-guard.metal"
} | sed 's/\\/\\\\/g; s/"/\\"/g; s/^/"/; s/$/\\n"/'
printf ';\n'
