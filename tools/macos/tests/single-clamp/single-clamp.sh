#!/bin/sh
# Compare both variants of the bridge kernel on a Metal device, without title data.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cd "$(dirname "$0")/../../../.."
tmp=$(mktemp -d)
trap 'rm -f "$tmp/clamp.metal" "$tmp/check.swift"; rmdir "$tmp"' EXIT
sed -n '/^static const char \*CLAMP_SOURCE =/,/^    ".*";$/p' tools/macos/metal-bridge/bridge/indirect-clamp.m |
    sed -n 's/^    "\(.*\)\\n";*$/\1/p' > "$tmp/clamp.metal"
cat "$here/check.swift" > "$tmp/check.swift"
swift "$tmp/check.swift" "$tmp/clamp.metal"
