#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$(dirname "$0")/../../.." && pwd)
cache=$1
work=$2
export WINMAC_MSC_LIB="${WINMAC_MSC_LIB:-$root/target/wine-cx/lib/external/D3DMetal.framework/Versions/A/Resources/libmetalirconverter.dylib}"
if [[ ! -f "$WINMAC_MSC_LIB" ]]; then
    echo "Set WINMAC_MSC_LIB to the local x86_64 Metal IR converter" >&2
    exit 1
fi
target=${3:-matmul}
case "$target" in
    nohair) size=195997; hash=c53e59faa0dc6ad82bacf96146176b7f11b5dd6533bac8aaa86b59caefc4342e ;;
    hair) size=281473; hash=e073d4e55f0ea3d7a8878c3fabcad3ca1f5f5a3ab4b5b92d38c2a242213100ce ;;
    matmul) size=66593; hash=47dce8e4779d89e38377d3f235a82e281f6b45cf551a120deb1f29094a8e9a20 ;;
    vertical) size=3884; hash=6878ec2630e6cfe193c0367d06435c02127b67c93576bdcf859bf04e92282374 ;;
    horizontal) size=3884; hash=3e80c6f37cb47cb94f63896a93d024a1387e26907ae63078ccd87b830beb1f35 ;;
    *) exit 1 ;;
esac
if [[ ! -f "$cache" || $(stat -f %z "$cache") != "$size" ||
      $(shasum -a 256 < "$cache" | cut -d' ' -f1) != "$hash" ]]; then
    echo "Expected the verified $target VSH2 file" >&2
    exit 1
fi
{
    cat "$here/convert-prelude.m"
    sed -n '/^typedef struct IRCompiler IRCompiler;/,/^static void configure(IRCompiler \*compiler)/p
            /^static void configure(IRCompiler \*compiler)/,/^}/ { /^static void configure(IRCompiler \*compiler)/!p; }' "$root/tools/macos/metal-bridge/bridge/shader-converter.m"
    cat "$here/convert-main.m"
} | /usr/bin/clang -arch x86_64 -O2 -fobjc-arc -framework Foundation -framework Metal \
    -Wl,-stack_size,0x4000000 -x objective-c - -o "$work/convert"
(cd "$root" && cargo run --quiet --locked --offline -p winmac-shader --example matmul_dxil -- "$target") < "$cache" |
    "$work/convert" "$work/original.metallib"
if [[ "$target" == hair && ( "${4:-}" == exchange || "${4:-}" == ballot ) ]]; then
    variants=(uniform probe uniform-probe)
    if [[ "$4" == ballot ]]; then variants=(uniform ballot votes-before votes-after); fi
    for variant in "${variants[@]}"; do
        (cd "$root" && cargo run --quiet --locked --offline -p winmac-shader --example matmul_dxil -- hair "$variant") < "$cache" |
            "$work/convert" "$work/$variant.metallib"
    done
fi
