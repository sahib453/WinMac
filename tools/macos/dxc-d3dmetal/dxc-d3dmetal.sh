#!/bin/sh
# Builds dxc-d3dmetal, a minimal DXC front end over the libdxcompiler.dylib
# that D3DMetal ships, for WINMAC_HELPER_DXC (see docs/macos.md):
#   tools/macos/dxc-d3dmetal/dxc-d3dmetal.sh OUTPUT
# The source is dxc-d3dmetal.cpp, beside this script. The library is x86_64
# only, so this builds for x86_64 and the helper runs under Rosetta.
set -e
here=$(cd "$(dirname "$0")" && pwd)
out="$1"
[ -n "$out" ] || { echo "usage: $0 OUTPUT" >&2; exit 2; }
/usr/bin/clang++ -arch x86_64 -std=c++17 -O2 -x c++ -o "$out" "$here/dxc-d3dmetal.cpp"
