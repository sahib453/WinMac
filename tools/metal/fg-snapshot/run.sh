#!/bin/sh
# Compile the production shader directly from the Metal bridge, without Wine.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cd "$(dirname "$0")/../../.."
bridge=tools/macos/metal-bridge/bridge/frame-generation.m
bin=$(mktemp -t winmac-fg-snapshot)
trap 'unlink "$bin"' EXIT
{
    cat "$here/snapshot-prelude.m"
    sed -n '
        /^struct fg_snap_args /p
        /^static id<MTLComputePipelineState> fg_snap_pso/p
        /^static int fg_snap_pso_failed;/p
        /^static id<MTLComputePipelineState> mfx_fg_snap_pipeline(/,/^}/p
    ' "$bridge"
    cat "$here/snapshot-test.m"
} | /usr/bin/clang -O2 -fobjc-arc -Wall -fblocks -x objective-c - -framework Metal -framework Foundation -o "$bin"
"$bin"
