set -eu
echo "$1" >> builds
mkdir -p "$1/x86_64-windows" "$1/x86_64-unix"
echo partial > "$1/x86_64-windows/winmac_metal.dll"
if [ "${3:-}" = --speaker-trial ] && [ "$FAIL" = speaker ]; then exit 1; fi
if [ "$1" = target/metal ] && [ "$FAIL" = metal ]; then exit 1; fi
echo complete > "$1/x86_64-unix/winmac_metal.so"
echo complete > "$1/x86_64-windows/winmac_metal.dll"
