#!/bin/sh
# Sets up the optional FSR 4 upscaler for WinMac (tools/macos/fsr4/README.md):
#   sh tools/macos/fsr4/install.sh
# It downloads the community Metal port's v4.7 release, which carries the FSR 4 model data, into
# ~/Library/Application Support/WinMac/fsr4-native-macos-v4.7 (WINMAC_FSR4_ROOT names another folder), compiles the
# graphs every WINMAC_FSR4_MODE needs with the port's own tools, checks each on the GPU and builds the bridge in
# target/metal-fsr4, which notes the folder in target/metal-fsr4/fsr4-root for the launchers.
# An install of the v3.2 release from before (in ~/Library/Application Support/fsr4-native-macos, where the port's
# own app keeps its files too, or in WinMac/fsr4-native-macos-v3.2) can be validated in place.
# Run this script to validate an older installation. It installs v4.7 by default.
# WINMAC_FSR4_PORT=3.2 keeps (or installs) the v3.2 release instead.
# Safe to run again: a folder that is there already is kept, and only what is missing is made.
# Needs macOS 26 or newer, Xcode's Metal toolchain (xcodebuild -downloadComponent MetalToolchain), Python 3, Rosetta
# and the Windows compiler setup.sh installs. Nothing here is from the game. The model data is AMD's, as that
# release distributes it: check its terms for your use.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
[ -f "$repo/tools/macos/host-banner.sh" ] && sh "$repo/tools/macos/host-banner.sh" "$repo" >&2 || true
legacy="$HOME/Library/Application Support/fsr4-native-macos"
port="${WINMAC_FSR4_PORT:-4.7}"
case "$port" in
    4.7) sha=089e0ca4e0d5045406e2b8fe5a0c47d2b0fdce89beb9abbf58168b2d3b904e7c; size=31 ;;
    3.2) sha=fe224feb7a7a716ff54ff728292a48991d2c0f9edca345e0f89acd07468d44a3; size=30 ;;
    *) echo "fsr4: WINMAC_FSR4_PORT is 4.7 or 3.2" >&2; exit 1 ;;
esac
own="$HOME/Library/Application Support/WinMac/fsr4-native-macos-v$port"
url=https://github.com/UzenUPoZiTiV4ik/fsr4-native-macos/releases/download/crossover-v$port/fsr4-mac-v$port-crossover.zip
supported() { sh "$here/build.sh" --check "$1" >/dev/null 2>&1; }
if [ -n "${WINMAC_FSR4_ROOT:-}" ]; then
    root=$WINMAC_FSR4_ROOT
elif [ "$port" = 3.2 ] && supported "$legacy" && [ -f "$legacy/src/fsr411_runtime.h" ]; then
    root=$legacy
else
    root=$own
fi
cc="${WINDOWS_CC:-$(brew --prefix 2>/dev/null)/bin/x86_64-w64-mingw32-gcc}"
arm64_cc="${WINMAC_METAL_CC:-}"
if [ -z "$arm64_cc" ]; then
    for cand in \
        "${WINMAC_LLVM_MINGW:-}/bin/arm64ec-w64-mingw32-clang" \
        "$repo/target/llvm-mingw/bin/arm64ec-w64-mingw32-clang" \
        "$HOME/Library/Caches/winmac-macos-arm64/target/llvm-mingw/bin/arm64ec-w64-mingw32-clang"; do
        [ -x "$cand" ] && { arm64_cc="$cand"; break; }
    done
fi

xcrun -f metal >/dev/null 2>&1 || { echo "fsr4: Xcode's Metal toolchain is missing: xcodebuild -downloadComponent MetalToolchain" >&2; exit 1; }
if [ ! -x "$cc" ] && [ ! -x "$arm64_cc" ]; then
    echo "fsr4: no Windows compiler at $cc: run ./setup.sh or tools/macos/setup-arm64.sh first (or set WINDOWS_CC)" >&2
    exit 1
fi
if pgrep -f 'winmac[.]exe run' >/dev/null; then echo "fsr4: quit the game first" >&2; exit 1; fi

case "$root" in /*) ;; *) echo "fsr4: WINMAC_FSR4_ROOT must be an absolute path" >&2; exit 1;; esac
architectures=
if [ -x "$cc" ]; then architectures=x86_64; fi
if [ -x "$arm64_cc" ] && { [ -d "$repo/target/metal-arm64" ] || [ -x "$repo/target/wine-arm64/bin/wine" ] ||
    [ -x "$HOME/Library/Caches/winmac-macos-arm64/target/wine-arm64/bin/wine" ]; }; then
    architectures="$architectures arm64"
fi
[ -n "$architectures" ] || { echo "fsr4: run tools/macos/setup-arm64.sh first" >&2; exit 1; }
lock="$repo/target/.fsr4-install-lock"
mkdir -p "$repo/target"
if ! mkdir "$lock"; then
    echo "fsr4: cannot acquire the install lock ($lock)" >&2
    exit 1
fi
tmp=
trap 'if [ -n "$tmp" ]; then rm -rf "$tmp"; fi; rm -f "$lock/validated-modes" "$lock/fsr4-root"; rmdir "$lock"' EXIT
trap 'exit 1' HUP INT TERM
# A failed or interrupted revalidation must not leave the previous results active.
for arch in $architectures; do
    case "$arch" in
        x86_64) rm -f "$repo/target/metal-fsr4/validated-modes" ;;
        arm64) rm -f "$repo/target/metal-arm64-fsr4/validated-modes" ;;
    esac
done

if [ -d "$root/src" ]; then
    # Said here, before a minute of compiling inside a folder that is not this script's to change.
    if ! supported "$root"; then
        sh "$here/build.sh" --check "$root" || true
        if [ "$root" = "$own" ]; then
            echo "fsr4: WinMac's copy of the port is damaged: delete $root and run this again" >&2
        else
            echo "fsr4: run this again without WINMAC_FSR4_ROOT to download the v$port release into WinMac's own folder" >&2
        fi
        exit 1
    fi
else
    tmp=$(mktemp -d)
    echo "fsr4: downloading the port's v$port release ($size MB) into $root"
    curl -fL --retry 3 -o "$tmp/fsr4.zip" "$url"
    [ "$(shasum -a 256 "$tmp/fsr4.zip" | cut -d' ' -f1)" = "$sha" ] || { echo "fsr4: the download does not match its checksum" >&2; exit 1; }
    unzip -q "$tmp/fsr4.zip" -d "$tmp/x"
    mkdir -p "$(dirname "$root")"
    mv "$tmp/x/fsr4-mac-v$port-crossover" "$root"
fi

# The game's upscale has reversed depth, render-size motion without jitter and asks for auto exposure (ae1); the
# smoke test also runs a manual exposure (ae0).
cd "$root"
echo "fsr4: compiling graphs (about a minute the first time)"
# The port moved its 4.1.1 tools into a folder of their own after v3.2.
tools411=tools
[ ! -f tools/fsr411/compile_fsr411.py ] || tools411=tools/fsr411
for ae in 0 1; do
    for fix in 0 1; do
        python3 -I -B tools/fsr412/compile_fsr412.py --root "$root" --builddir "$root/build" --res 1080 \
            --depth-inverted 1 --low-res-mv 1 --jittered-mv 0 --colorspace 0 --auto-exposure "$ae" --optimize 1 \
            --ultra-performance 0 --external-post-cnb 1 --lossy 0 --pixelization-fix "$fix" >/dev/null
    done
    for profile in exact-fast exact lossy; do
        python3 -B "$tools411/compile_fsr411.py" --root "$root" --builddir "$root/build" --res 1080 \
            --depth-inverted 1 --low-res-mv 1 --jittered-mv 0 --colorspace 0 --auto-exposure "$ae" --optimize 1 \
            --ultra-performance 0 --profile "$profile" --external-post-cnb 1 --strict-math 0 --post-cnb-alias 1 \
            --temporal-quality 0 >/dev/null
    done
done
python3 -I -B tools/fsr412/native_model.py --tier 1080 --preset normal --outdir "$root/build/fsr412_native_1080" \
    --profile int8-lite --root "$root" >/dev/null
# The Lite model's 2160 tier, for an output above 1920x1080 (the Series X profile at 2560x1440 or 3840x2160): without
# it FSR 4 fell back to MetalFX temporal there ("invalid FSR 4.1.1 manifest ... fsr412_2160_..."). A few seconds. The
# full models stay at 1080. A failure here leaves the 1080 tier as it is. Seen running on Apple family 10 (M5 Pro) only.
tier2160=1
for ae in 0 1; do
    for fix in 0 1; do
        python3 -I -B tools/fsr412/compile_fsr412.py --root "$root" --builddir "$root/build" --res 2160 \
            --depth-inverted 1 --low-res-mv 1 --jittered-mv 0 --colorspace 0 --auto-exposure "$ae" --optimize 1 \
            --ultra-performance 0 --external-post-cnb 1 --lossy 0 --pixelization-fix "$fix" >/dev/null || tier2160=0
    done
done
python3 -I -B tools/fsr412/native_model.py --tier 2160 --preset normal --outdir "$root/build/fsr412_native_2160" \
    --profile int8-lite --root "$root" >/dev/null || tier2160=0
[ "$tier2160" = 1 ] || echo "fsr4: the Lite model's 2160 tier did not build; outputs above 1920x1080 use MetalFX temporal" >&2
python3 -I -B "$tools411/gen_fsr411_native.py" --tier 1080 --preset normal --profile exact \
    --outdir "$root/build/fsr411_native_1080" >/dev/null
python3 -I -B "$tools411/gen_fsr411_native.py" --tier 1080 --preset normal --profile lossy \
    --outdir "$root/build/fsr411_native_1080_lossy" >/dev/null
# The reduced-grid modes (v4.7): the same models and weights, and one small table each for their final pass.
modes="lite lite-pixfix full full-exact full-lossy"
if [ -f tools/fsr412/rg_heads_weights.py ] && [ -f src/fsr41x/fsr41x_reduced_grid.h ]; then
    for model in lite full; do
        python3 -I -B tools/fsr412/rg_heads_weights.py --model "$model" --preset normal \
            --output "$root/build/rg_heads_${model}_normal.bin" --root "$root" >/dev/null
    done
    modes="$modes lite-rg full-rg"
fi

cd "$repo"
complete=1
failed=0
for arch in $architectures; do
    case "$arch" in
        x86_64) bridge="$repo/target/metal-fsr4"; prefix=x86_64; compiler=$cc ;;
        arm64) bridge="$repo/target/metal-arm64-fsr4"; prefix=aarch64; compiler=$arm64_cc ;;
    esac
    set --
    total=0
    for mode in $modes; do
        total=$((total + 1))
        log="target/fsr4-smoke-$arch-$mode.log"
        if WINMAC_BRIDGE_ARCH="$arch" WINMAC_FSR4_ROOT="$root" WINMAC_FSR4=1 WINMAC_FSR4_MODE="$mode" sh "$here/smoke.sh" >"$log" 2>&1; then
            echo "fsr4: $arch $mode runs on this GPU"
            set -- "$@" "$mode"
        else
            echo "fsr4: $arch $mode failed its check ($log); MetalFX temporal upscales if it is chosen" >&2
        fi
    done
    if [ "$#" -eq 0 ]; then
        echo "fsr4: no model passed its check for $arch; MetalFX temporal upscales instead" >&2
        failed=1
        continue
    fi
    WINMAC_BRIDGE_ARCH="$arch" WINMAC_FSR4_ROOT="$root" WINMAC_BUILD_FSR4=1 sh "$repo/tools/macos/metal-bridge.sh" "$bridge" "$compiler"
    if [ ! -s "$bridge/$prefix-unix/winmac_metal.so" ] || [ ! -s "$bridge/$prefix-windows/winmac_metal.dll" ]; then
        echo "fsr4: the bridge build did not produce both bridge files" >&2
        exit 1
    fi
    # Keep the runtime note for launchers and the updater. Publish the validation record last.
    printf '%s\n' "$root" > "$lock/fsr4-root"
    mv "$lock/fsr4-root" "$bridge/fsr4-root"
    printf '%s\n' "$root" "$@" > "$lock/validated-modes"
    mv "$lock/validated-modes" "$bridge/validated-modes"
    if [ "$#" -ne "$total" ]; then
        complete=0
        echo "fsr4: $arch: $# of $total modes passed validation. Only those modes are available."
    fi
done
[ "$failed" = 0 ] || exit 1
case " $modes " in *" lite-rg "*) ;; *) echo "fsr4: this is the port's v3.2 release, without the reduced-grid modes (lite-rg, full-rg) of v4.7" ;; esac
# A copy from before stays where it is: the other folder may be the port's own app's.
old="$HOME/Library/Application Support/WinMac/fsr4-native-macos-v3.2"
if [ "$root" != "$old" ] && [ -d "$old" ]; then echo "fsr4: the v3.2 copy in $old is not used any more and can be deleted (about 120 MB)"; fi
if [ "$complete" = 1 ]; then
    echo "fsr4: ready. WinMac.app uses it by default (on M1 to M4 it costs more GPU time than on M5; Graphics, Upscaler has MetalFX temporal). On the command line put WINMAC_FSR4=1 in front of a launcher."
fi
