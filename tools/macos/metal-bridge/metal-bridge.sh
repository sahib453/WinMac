#!/bin/sh
# Builds the bridge to Metal for WINMAC_GPU=metal (crates/winmac-gpu/src/metal):
#   tools/macos/metal-bridge/metal-bridge.sh OUTPUT_DIR WINDOWS_CC
# It writes OUTPUT_DIR/x86_64-unix/winmac_metal.so, an x86_64 macOS library
# that calls Metal, and OUTPUT_DIR/x86_64-windows/winmac_metal.dll, a PE stub
# marked as a Wine builtin DLL. Wine loads the stub with the library as its
# unix side when OUTPUT_DIR is on WINEDLLPATH. WinMac loads the stub by its
# full path (WINMAC_METAL_DLL) or from beside winmac.exe; Wine then loads
# the WINEDLLPATH copy and binds the library to it.
#
# WINDOWS_CC is the llvm-mingw clang for x86_64-w64-mingw32. The sources are
# beside this script: bridge.m with its parts in bridge/ (the library), winmac-family.h (the GPU family,
# included before it), gpu-family.m (the launcher's probe) and stub-dll.c (the
# PE stub). The library is x86_64 because winmac.exe runs under Rosetta: one
# process, one architecture. macOS 15 is the floor: the backend keeps all its
# memory resident through one MTLResidencySet.
set -e
here=$(cd "$(dirname "$0")" && pwd)
out="$1"
cc="$2"
[ -n "$out" ] && [ -n "$cc" ] || { echo "usage: $0 OUTPUT_DIR WINDOWS_CC" >&2; exit 2; }
bridge="$here/../../metal/bridge"
controller="$bridge/dualsense.m"
usb_flags="-DWM_USB_AUDIO_TRIAL -framework IOKit"
if [ "${3:-}" = --speaker-trial ]; then
    [ "$out" = target/metal-speaker-trial ] || exit 2
    usb_flags="-DWM_USB_AUDIO_TRIAL -DWM_USB_SPEAKER -framework IOKit"
fi
if [ "${3:-}" = --usb-audio-trial ]; then
    [ "$out" = target/metal-usb-mode-trial ] || exit 2
    usb_flags="-DWM_USB_AUDIO_TRIAL -framework IOKit"
fi
# Never build the scripted pad into a playable bridge.
if [ "${3:-}" = --test-dualsense ]; then
    [ "$out" = target/metal-dualsense-test ] || exit 2
    controller="$bridge/test-dualsense-wine.m"
fi
mkdir -p "$out/x86_64-unix" "$out/x86_64-windows" "$out/arm64-unix"
# The opt-in volume guard is a separate program. Never leave an old guard
# beside a new bridge if this SDK cannot build it.
guard="$out/x86_64-unix/dualsense-volume"
if ! /usr/bin/clang -arch arm64 -mmacosx-version-min=15.0 -O2 -fobjc-arc -Wall -Wno-unused-function \
    "$bridge/dualsense-volume.m" -framework Foundation -framework CoreAudio -framework QuartzCore \
    -framework IOKit -o "$guard"; then
    rm -f "$guard"
    echo "Temporary DualSense volume is unavailable for $out. Continuing without it." >&2
fi
so="$out/x86_64-unix/winmac_metal.so"
dylib="$out/arm64-unix/winmac_metal.dylib"
dll="$out/x86_64-windows/winmac_metal.dll"
bridge_src="$here/bridge.m"

# The optional native FSR 4 adapter (WINMAC_BUILD_FSR4=1, tools/macos/fsr4) targets macOS 26. The standard build
# does not require that SDK, a model or the C++ runtime.
set -- -mmacosx-version-min=15.0
if [ "${WINMAC_BUILD_FSR4:-0}" = 1 ]; then
    # The optional FSR bridge replaces the whole Metal library. Include
    # the same opt-in speaker path so changing upscalers keeps wired audio.
    usb_flags="$usb_flags -DWM_USB_SPEAKER"
    fsr_src="$here/../fsr4/build"
    fsr_dir="$out/fsr4"
    mkdir -p "$fsr_dir"
    sh "$fsr_src/build.sh" "${WINMAC_FSR4_ROOT:-$HOME/Library/Application Support/fsr4-native-macos}" "$fsr_dir/winmac_fsr4.o"
    set -- -mmacosx-version-min=26.0 -DWINMAC_HAVE_FSR4=1 -I"$fsr_dir" -x none "$fsr_dir/winmac_fsr4.o" -lc++
fi

# The launcher needs the same family before the title chooses its output size.
cat "$here/winmac-family.h" > "$out/winmac-family.h"
/usr/bin/clang -O2 -fobjc-arc -include "$out/winmac-family.h" -x objective-c "$here/gpu-family.m" \
    -framework Metal -framework Foundation -o "$out/gpu-family"

/usr/bin/clang -arch x86_64 -mmacosx-version-min=15.0 -O3 -g \
    -Wall -Wno-unused-function -o "$out/x86_64-unix/winmac-msc-worker" \
    "$bridge/msc-worker.c" -lpthread
codesign -s - -f "$out/x86_64-unix/winmac-msc-worker" 2>/dev/null

/usr/bin/clang -include "$out/winmac-family.h" -arch x86_64 "$@" -O2 -g -fobjc-arc -fvisibility=hidden \
    -iquote "$here/../../metal/frame-replay" \
    -iquote "$here/../../metal/bridge" \
    -Wall -Wno-unused-function -dynamiclib -install_name @rpath/winmac_metal.so -o "$so" \
    -I"$bridge" "$controller" $usb_flags -framework CoreAudio -framework GameController -framework CoreHaptics \
    -I"$here/../../.." -x objective-c "$bridge_src" -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit
codesign -s - -f "$so" 2>/dev/null

/usr/bin/clang -include "$out/winmac-family.h" -arch arm64 -mmacosx-version-min=15.0 -O2 -g -fobjc-arc -fvisibility=hidden \
    -iquote "$here/../../metal/frame-replay" \
    -iquote "$here/../../metal/bridge" \
    -Wall -Wno-unused-function -dynamiclib -install_name @rpath/winmac_metal.dylib -o "$dylib" \
    -I"$bridge" "$controller" $usb_flags -framework CoreAudio -framework GameController -framework CoreHaptics \
    -I"$here/../../.." -x objective-c "$bridge_src" -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit
codesign -s - -f "$dylib" 2>/dev/null

"$cc" -O2 -shared -o "$dll" -x c "$here/stub-dll.c"
# Wine treats a PE file as builtin when "Wine builtin DLL" and a NUL are at
# offset 0x40 (server/mapping.c). That is in the DOS stub, before the PE
# header (its offset is the 32-bit word at 0x3c), which must start at 0x60
# or later for the 32 bytes to fit.
pe=$(od -An -t u4 -j 60 -N 4 "$dll" | tr -d ' ')
[ "$pe" -ge 96 ] || { echo "$dll: PE header at $pe, inside the builtin mark" >&2; exit 1; }
{ printf 'Wine builtin DLL'; head -c 16 /dev/zero; } | dd of="$dll" bs=1 seek=64 conv=notrunc 2>/dev/null
nm -gU "$so" | grep -q ___wine_unix_call_funcs || { echo "$so: no __wine_unix_call_funcs" >&2; exit 1; }
nm -gU "$dylib" | grep -q ___wine_unix_call_funcs || { echo "$dylib: no __wine_unix_call_funcs" >&2; exit 1; }
