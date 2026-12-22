#!/bin/bash
# Run the actual launcher with a stub device: the defaults measured on Apple family 10 only stay off elsewhere.
set -eu
cd "$(dirname "$0")/../../.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/tools/macos" "$root/target/metal"
cp tools/macos/play-main-mac.sh tools/macos/rays.sh "$root/tools/macos/"
cat > "$root/target/metal/gpu-family" <<'END'
#!/bin/sh
echo "$FAMILY"
END
cat > "$root/tools/macos/winmac.sh" <<'END'
#!/bin/sh
echo "${WINMAC_METAL_TARGET_EVICT_ANY-unset}/${WINMAC_WIRE_OVERLAY-unset}/${WINMAC_RAY_EMPTY_PROGRAMS-unset}/${WINMAC_METALFX_FG_SPACING-unset}"
END
chmod +x "$root/target/metal/gpu-family" "$root/tools/macos/winmac.sh"
check() {
    expected=$1
    shift
    actual=$(env -i PATH="$PATH" WINMAC_GPU=metal "$@" sh "$root/tools/macos/play-main-mac.sh" test.exe 2>/dev/null)
    [ "$actual" = "$expected" ] || { echo "Expected $expected for $*, got $actual" >&2; exit 1; }
}
program=b58eb3ca6ee46427
for f in 0 1007 1008 1009; do
    check 0/0/unset/0 FAMILY=$f RAYS=0
    check 0/0/unset/0 FAMILY=$f RAYS=1
    check 1/1/$program/1 FAMILY=$f RAYS=1 WINMAC_METAL_TARGET_EVICT_ANY=1 WINMAC_WIRE_OVERLAY=1 \
        WINMAC_RAY_EMPTY_PROGRAMS=$program WINMAC_METALFX_FG_SPACING=1
done
check 1/1/unset/1 FAMILY=1010 RAYS=0
check 1/1/$program/1 FAMILY=1010 RAYS=1
check 0/0/0123456789abcdef/0 FAMILY=1010 RAYS=1 WINMAC_METAL_TARGET_EVICT_ANY=0 WINMAC_WIRE_OVERLAY=0 \
    WINMAC_RAY_EMPTY_PROGRAMS=0123456789abcdef WINMAC_METALFX_FG_SPACING=0
# A switch set to nothing is set too.
for f in 1009 1010; do
    check /// FAMILY=$f RAYS=1 WINMAC_METAL_TARGET_EVICT_ANY= WINMAC_WIRE_OVERLAY= WINMAC_RAY_EMPTY_PROGRAMS= \
        WINMAC_METALFX_FG_SPACING=
done
# setup-arm64.sh alone builds target/metal-arm64 only. Frame spacing does not look there.
mv "$root/target/metal" "$root/target/metal-arm64"
check 1/1/$program/0 FAMILY=1010 RAYS=1
check 0/0/unset/0 FAMILY=1009 RAYS=1
# No probe at all.
rm -r "$root/target/metal-arm64"
check 0/0/unset/0 FAMILY=1010 RAYS=1
echo "apple10-defaults.sh: passed"
