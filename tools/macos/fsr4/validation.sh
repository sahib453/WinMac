# Sourced by install.sh and repro-native.sh. Keep the file stamps in sync with Settings.fsrModes.
# stat follows linked installations. A rebuild can replace a file without advancing its timestamp.
fsr_header() {
    local bridge=$1 arch=$2 root=$3 prefix=x86_64
    [ "$arch" != arm64 ] || prefix=aarch64
    local dll="$bridge/$prefix-windows/winmac_metal.dll" so="$bridge/$prefix-unix/winmac_metal.so"
    [ -f "$dll" ] && [ -s "$dll" ] && [ -f "$so" ] && [ -s "$so" ] && [ -d "$root/src" ] && [ -d "$root/build" ] || return 1
    printf 'v2 %s\n%s\n' "$arch" "$root"
    local runtime="$root/src/fsr41x/fsr411_runtime.h"
    [ -f "$runtime" ] || runtime="$root/src/fsr411_runtime.h"
    [ -f "$runtime" ] && [ -s "$runtime" ] || return 1
    stat -Lf '%i:%z:%Fm' "$dll" "$so" "$runtime" || return 1
    stat -Lf '%i' "$root/build"
}

fsr_model() {
    local root=$1 mode=$2 native file
    case "$mode" in
        lite|lite-pixfix|lite-rg) native=fsr412_native_1080 ;;
        full|full-exact|full-rg) native=fsr411_native_1080 ;;
        full-lossy) native=fsr411_native_1080_lossy ;;
        *) return 1 ;;
    esac
    [ -d "$root/build/$native" ] || return 1
    # Check the native weights in place too. Rewriting one need not change its directory.
    local LC_ALL=C
    set -- "$root/build/$native"/*
    for file do [ -f "$file" ] && [ -s "$file" ] || return 1; done
    set -- "$root/build/$native" "$@"
    # The graph bindings name the initializer used by the smoke check.
    for file in "$root/build/${native%%_*}_1080_"*/bindings.json; do
        if [ -f "$file" ]; then set -- "$@" "$file"; fi
    done
    case "$mode" in
        *-rg)
            [ -f "$root/src/fsr41x/fsr41x_reduced_grid.h" ] && [ -s "$root/build/rg_heads_${mode%-rg}_normal.bin" ] || return 1
            set -- "$@" "$root/build/rg_heads_${mode%-rg}_normal.bin" ;;
    esac
    local stamps
    stamps=$(stat -Lf '%i:%z:%Fm' "$@") || return 1
    printf '%s %s\n' "$mode" "${stamps//$'\n'/ }"
}
