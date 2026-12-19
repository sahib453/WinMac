#!/bin/sh
# Exercise sharded Metal 3 binary archive batching/retry, external_cache_path
# guard, and Metal 4 MTL4Compiler + 4-slot MTL4Archive serialization/reload.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cd "$(dirname "$0")/../../../.."
REPO="$PWD"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/winmac-archive-m3.XXXXXXXX")
tmp2=$(mktemp -d "${TMPDIR:-/tmp}/winmac-archive-m4.XXXXXXXX")
trap 'rm -rf "$tmp" "$tmp2"' EXIT

cat "$here/check.m" > "$tmp/check.m"

clang -fobjc-arc -DWINMAC_HAVE_MTL4=1 -iquote tools/metal/bridge \
    -framework Foundation -framework Metal "$tmp/check.m" -o "$tmp/check"

WINMAC_METAL_MTL4_COMPILER=0 "$tmp/check" m3 "$tmp" "$REPO"
WINMAC_METAL_MTL4_COMPILER=0 "$tmp/check" m3_append "$tmp" "$REPO"
WINMAC_PREBUILD=1 WINMAC_PREWARM=auto "$tmp/check" m3_preserve "$tmp" "$REPO"
WINMAC_METAL_MTL4_COMPILER=0 WINMAC_PREBUILD=1 WINMAC_PREWARM=auto "$tmp/check" m3_preserve "$tmp" "$REPO"
WINMAC_PREBUILD=1 WINMAC_PREWARM=pipelines "$tmp/check" m4_write "$tmp" "$REPO"
WINMAC_PREBUILD=1 "$tmp/check" m4_write "$tmp2" "$REPO"
"$tmp/check" m4_read "$tmp2" "$REPO"
