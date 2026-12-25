#!/bin/sh
# Builds metal-shim.swift into OUTPUT_DIR as `metal` and `metallib`, the stand-ins install.sh puts in PATH when Xcode's
# Metal toolchain is missing (tools/macos/fsr4/README.md, "Without Xcode"). Needs only the Command Line Tools.
#   sh tools/macos/fsr4/metal-shim.sh OUTPUT_DIR
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=$1
mkdir -p "$out"
if [ ! -x "$out/metal" ] || [ "$here/metal-shim.swift" -nt "$out/metal" ]; then
    sdk=$(xcrun --sdk macosx --show-sdk-path)
    CLANG_MODULE_CACHE_PATH="$out/module-cache" xcrun swiftc -O -sdk "$sdk" "$here/metal-shim.swift" -o "$out/metal.new"
    mv "$out/metal.new" "$out/metal"
fi
ln -sf metal "$out/metallib"
