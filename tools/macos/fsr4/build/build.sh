#!/bin/sh
# Compile the local, pinned FSR4 runtime. No installation, fetching or model generation.
#   sh build.sh --check <folder>   only says (by its exit code) whether the folder holds a supported source
set -eu
here=$(cd "$(dirname "$0")" && pwd)
check=0
if [ "$#" -eq 2 ] && [ "$1" = --check ]; then
    check=1
    shift
    set -- "$1" ""
    [ -d "$1/src" ] || exit 1
elif [ "$#" -ne 2 ] || [ ! -d "$1/src" ] || [ ! -d "$1/build" ]; then
    echo 'Usage: sh build.sh /absolute/path/to/fsr4-native-macos /path/to/adapter.o' >&2
    echo '       sh build.sh --check /absolute/path/to/fsr4-native-macos' >&2
    exit 2
fi
root=$(cd "$1" && pwd -P)
out=$2
tmp=--check
if [ "$check" = 0 ]; then
    dest=$(dirname "$out")
    tmp=$(mktemp -d "$dest/.winmac-fsr4.XXXXXXXX")
    trap 'rm -rf "$tmp"' EXIT
fi

# Supported sources are fsr4-native-macos at v3.2 (e9d12070) or v4.7, or the
# pikandchute crossover-v4.8 tag. All run the 4.1.2 INT8 Lite model. v4.7 and
# the tag also carry the reduced-grid path (WINMAC_FSR4_MODE=lite-rg, full-rg).
# Copy only verified sources. Insert the upstream encoder into WinMac's
# existing fence chain and disallow running graph preparation subprocesses.
python3 "$here/prepare-sources.py" "$root" "$tmp"
[ "$check" = 0 ] || exit 0

cat "$here/winmac_fsr4.h" > "$tmp/winmac_fsr4.h"

/usr/bin/clang++ -arch x86_64 -std=c++17 -fobjc-arc -mmacosx-version-min=26.0 \
    -O2 -fvisibility=hidden -I"$tmp" -c -x objective-c++ "$here/adapter.mm" -o "$tmp/adapter.o"

mv -f "$tmp/winmac_fsr4.h" "$dest/winmac_fsr4.h"
mv -f "$tmp/adapter.o" "$out"
