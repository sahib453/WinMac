#!/bin/sh
# Sets up the optional FSR 4 upscaler for WinMac (tools/macos/fsr4/README.md):
#   sh tools/macos/fsr4/install.sh
# It downloads the community Metal port's v3.2 release, which carries the FSR 4 model data, into
# ~/Library/Application Support/WinMac/fsr4-native-macos-v3.2 (WINMAC_FSR4_ROOT names another folder), compiles the
# graphs every WINMAC_FSR4_MODE needs with the port's own tools, checks each on the GPU and builds the bridge in
# target/metal-fsr4, which notes the folder in target/metal-fsr4/fsr4-root for the launchers.
# The port's own app keeps its files in ~/Library/Application Support/fsr4-native-macos, where this script put the
# release before: a v3.2 release there is still used, and any other version there is left alone.
# Safe to run again: a folder that is there already is kept, and only what is missing is made.
# Needs macOS 26 or newer, Python 3, Rosetta, Xcode's Metal toolchain for the full models (xcodebuild -downloadComponent
# MetalToolchain; without it macOS's own Metal compiler makes the Lite ones, metal-shim.swift)
# and the Windows compiler setup.sh installs. Nothing here is from the game. The model data is AMD's, as that
# release distributes it: check its terms for your use.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
legacy="$HOME/Library/Application Support/fsr4-native-macos"
own="$HOME/Library/Application Support/WinMac/fsr4-native-macos-v3.2"
supported() { sh "$here/build.sh" --check "$1" >/dev/null 2>&1; }
if [ -n "${WINMAC_FSR4_ROOT:-}" ]; then
    root=$WINMAC_FSR4_ROOT
elif supported "$legacy"; then
    root=$legacy
else
    root=$own
    [ ! -e "$legacy" ] || echo "fsr4: $legacy holds another version of the port (its own app keeps its files there), so it is left alone and WinMac uses its own folder: $root"
fi
url=https://github.com/UzenUPoZiTiV4ik/fsr4-native-macos/releases/download/crossover-v3.2/fsr4-mac-v3.2-crossover.zip
sha=fe224feb7a7a716ff54ff728292a48991d2c0f9edca345e0f89acd07468d44a3
cc="${WINDOWS_CC:-$(brew --prefix 2>/dev/null)/bin/x86_64-w64-mingw32-gcc}"

models="lite lite-pixfix full full-exact full-lossy"
# xcrun keeps where it last found a tool, the stand-ins below included: forget that before asking and on the way out,
# so neither this check nor anything run later takes a stand-in for Xcode's metal.
xcrun --kill-cache >/dev/null 2>&1 || true
trap 'xcrun --kill-cache >/dev/null 2>&1 || true' EXIT
if ! xcrun -f metal >/dev/null 2>&1; then
    # Without Xcode's Metal toolchain, stand-ins on the Metal compiler macOS carries (metal-shim.swift) make the Lite
    # graphs. The full models need compiler options only Xcode's metal has, so they are left out: MetalFX temporal
    # upscales if one of them is chosen.
    echo "fsr4: no Xcode Metal toolchain: macOS's own Metal compiler makes the Lite models (not the full ones)"
    sh "$here/metal-shim.sh" "$repo/target/metal-shim"
    PATH="$repo/target/metal-shim:$PATH"
    export PATH
    models="lite lite-pixfix"
fi
[ -x "$cc" ] || { echo "fsr4: no Windows compiler at $cc: run ./setup.sh first (or set WINDOWS_CC)" >&2; exit 1; }
if pgrep -f 'winmac[.]exe run' >/dev/null; then echo "fsr4: quit the game first" >&2; exit 1; fi

case "$root" in /*) ;; *) echo "fsr4: WINMAC_FSR4_ROOT must be an absolute path" >&2; exit 1;; esac
if [ -d "$root/src" ]; then
    # Said here, before a minute of compiling inside a folder that is not this script's to change.
    if ! supported "$root"; then
        sh "$here/build.sh" --check "$root" || true
        if [ "$root" = "$own" ]; then
            echo "fsr4: WinMac's copy of the port is damaged: delete $root and run this again" >&2
        else
            echo "fsr4: run this again without WINMAC_FSR4_ROOT to download the v3.2 release into WinMac's own folder" >&2
        fi
        exit 1
    fi
else
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"; xcrun --kill-cache >/dev/null 2>&1 || true' EXIT
    echo "fsr4: downloading the port's v3.2 release (30 MB)"
    curl -fL --retry 3 -o "$tmp/fsr4.zip" "$url"
    [ "$(shasum -a 256 "$tmp/fsr4.zip" | cut -d' ' -f1)" = "$sha" ] || { echo "fsr4: the download does not match its checksum" >&2; exit 1; }
    unzip -q "$tmp/fsr4.zip" -d "$tmp/x"
    mkdir -p "$(dirname "$root")"
    mv "$tmp/x/fsr4-mac-v3.2-crossover" "$root"
fi

# The game's upscale has reversed depth, render-size motion without jitter and asks for auto exposure (ae1); the
# smoke test also runs a manual exposure (ae0).
cd "$root"
echo "fsr4: compiling graphs (about a minute the first time)"
for ae in 0 1; do
    for fix in 0 1; do
        python3 -I -B tools/fsr412/compile_fsr412.py --root "$root" --builddir "$root/build" --res 1080 \
            --depth-inverted 1 --low-res-mv 1 --jittered-mv 0 --colorspace 0 --auto-exposure "$ae" --optimize 1 \
            --ultra-performance 0 --external-post-cnb 1 --lossy 0 --pixelization-fix "$fix" >/dev/null
    done
    case "$models" in *full*) ;; *) continue;; esac
    for profile in exact-fast exact lossy; do
        python3 -B tools/compile_fsr411.py --root "$root" --builddir "$root/build" --res 1080 \
            --depth-inverted 1 --low-res-mv 1 --jittered-mv 0 --colorspace 0 --auto-exposure "$ae" --optimize 1 \
            --ultra-performance 0 --profile "$profile" --external-post-cnb 1 --strict-math 0 --post-cnb-alias 1 \
            --temporal-quality 0 >/dev/null
    done
done
python3 -I -B tools/fsr412/native_model.py --tier 1080 --preset normal --outdir "$root/build/fsr412_native_1080" \
    --profile int8-lite --root "$root" >/dev/null
python3 -I -B tools/gen_fsr411_native.py --tier 1080 --preset normal --profile exact \
    --outdir "$root/build/fsr411_native_1080" >/dev/null
python3 -I -B tools/gen_fsr411_native.py --tier 1080 --preset normal --profile lossy \
    --outdir "$root/build/fsr411_native_1080_lossy" >/dev/null

cd "$repo"
passed=0
for mode in $models; do
    if WINMAC_FSR4_ROOT="$root" WINMAC_FSR4=1 WINMAC_FSR4_MODE="$mode" sh "$here/smoke.sh" >/dev/null 2>"$repo/target/fsr4-smoke.log"; then
        echo "fsr4: $mode runs on this GPU"
        passed=$((passed + 1))
    else
        echo "fsr4: $mode failed its check (target/fsr4-smoke.log); MetalFX temporal upscales if it is chosen" >&2
    fi
done
if [ "$passed" = 0 ]; then
    # Nothing to switch to: say why instead of building a bridge and calling it ready.
    tail -n 5 "$repo/target/fsr4-smoke.log" >&2 || true
    echo "fsr4: no model passed its check on this Mac, so FSR 4 is not set up; MetalFX temporal upscales as before" >&2
    exit 1
fi
WINMAC_FSR4_ROOT="$root" WINMAC_BUILD_FSR4=1 sh "$repo/tools/macos/metal-bridge.sh" "$repo/target/metal-fsr4" "$cc"
# The bridge reads this folder at run time: the launchers and the updater take it from here.
printf '%s\n' "$root" > "$repo/target/metal-fsr4/fsr4-root"
echo "fsr4: ready. WinMac.app uses it by default on M5; on M1 to M4 it is experimental: choose it on Graphics, Upscaler. On the command line put WINMAC_FSR4=1 in front of a launcher."
