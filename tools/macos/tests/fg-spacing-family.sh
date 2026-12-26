#!/bin/sh
# Runs play-main-mac.sh with a stub GPU family probe and checks the frame generation spacing default.
set -eu
cd "$(dirname "$0")/../../.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/tools/macos" "$root/target/metal" "$root/shaders/replace"
cp tools/macos/play-main-mac.sh "$root/tools/macos/"
cat > "$root/target/metal/gpu-family" <<'END'
#!/bin/sh
[ -n "$FAMILY" ] || exit 1
echo "$FAMILY"
END
chmod +x "$root/target/metal/gpu-family"
cat > "$root/tools/macos/winmac.sh" <<'END'
#!/bin/sh
echo "${WINMAC_METALFX_FG_SPACING:-_}"
END
chmod +x "$root/tools/macos/winmac.sh"
launch() {
    env -i PATH="$PATH" WINMAC_GPU=metal RAYS=0 "$@" sh "$root/tools/macos/play-main-mac.sh" test.exe 2>/dev/null
}
for f in 1001 1007 1008 1009; do
    test "$(launch FAMILY=$f)" = 0
    test "$(launch FAMILY=$f WINMAC_METALFX_FG_SPACING=1)" = 1
done
test "$(launch FAMILY=1010)" = 1
test "$(launch FAMILY=1010 WINMAC_METALFX_FG_SPACING=0)" = 0
test "$(launch FAMILY=)" = 0
test "$(launch)" = 0
echo "fg-spacing-family.sh: ok"
