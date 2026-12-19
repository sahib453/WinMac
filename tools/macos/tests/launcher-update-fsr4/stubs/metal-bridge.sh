#!/bin/sh
set -eu
printf '%s\n' "$1" >> "$CASE_DIR/builds"
if [ "$1" = target/metal-fsr4 ]; then
    test "$WINMAC_BUILD_FSR4" = 1
    if [ "$UPDATE_CASE" = noted-root ]; then
        test "$WINMAC_FSR4_ROOT" = "$CASE_DIR/noted runtime"
    else
        test "$WINMAC_FSR4_ROOT" = "$HOME/Library/Application Support/fsr4-native-macos"
    fi
    if [ "$UPDATE_CASE" = build-failure ]; then exit 1; fi
fi
mkdir -p "$1/x86_64-unix" "$1/x86_64-windows"
echo new-family > "$1/gpu-family"
case "$UPDATE_CASE/$1" in
    metal-failure/target/metal|speaker-failure/target/metal-speaker-trial|optional-rollback/target/metal-speaker-trial) exit 1 ;;
    guard-failure/*|optional-rollback/*) ;;
    *) echo new-volume > "$1/x86_64-unix/dualsense-volume"
       chmod +x "$1/x86_64-unix/dualsense-volume" ;;
esac
echo new-so > "$1/x86_64-unix/winmac_metal.so"
echo new-dll > "$1/x86_64-windows/winmac_metal.dll"
