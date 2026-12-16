#!/bin/bash
# Run the actual launcher with a stub device and check the frame generation spacing default per GPU family.
set -eu
cd "$(dirname "$0")/../../.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/tools/macos" "$root/target/metal"
cp tools/macos/repro-native.sh "$root/tools/macos/"
cat > "$root/target/metal/gpu-family" <<'END'
#!/bin/sh
[ -n "$FAMILY" ] || exit 1
echo "$FAMILY"
END
chmod +x "$root/target/metal/gpu-family"
cat > "$root/tools/macos/play-main-mac.sh" <<'END'
echo "${WINMAC_METALFX_FG_SPACING:-_}"
END
launch() {
    env -i PATH="$PATH" "$@" bash "$root/tools/macos/repro-native.sh" test.exe
}
for f in 1007 1008 1009; do
    test "$(launch FAMILY=$f)" = 0
    test "$(launch FAMILY=$f WINMAC_METALFX_FG_SPACING=1)" = 1
    test "$(launch FAMILY=$f WINMAC_APPLE78=1)" = 0
done
for f in 1010 1011; do
    test "$(launch FAMILY=$f)" = _
    test "$(launch FAMILY=$f WINMAC_METALFX_FG_SPACING=0)" = 0
done
test "$(launch FAMILY=)" = _
test "$(launch FAMILY=1009 WINMAC_GPU=other)" = _
echo "fg-spacing: ok"
