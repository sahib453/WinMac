#!/bin/sh
# Check which Macs the launcher turns two frames at once and the queue for ray builds on for, without starting Wine.
set -eu
cd "$(dirname "$0")/../../.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/tools/macos" "$root/target/metal" "$root/bin"
cp tools/macos/play-main-mac.sh tools/macos/rays*.sh "$root/tools/macos/"
cat > "$root/tools/macos/winmac.sh" <<'STUB'
#!/bin/sh
printf '%s\n' "${WINMAC_METAL_RT_ASIDE-unset} ${WINMAC_METAL_EVENT_RELAY-unset} ${WINMAC_METAL_RT_LANE-unset} ${WINMAC_METAL_FRAME_OVERLAP-unset} ${WINMAC_METAL_ALIAS_SHARE-unset}"
STUB
cat > "$root/bin/sysctl" <<'STUB'
#!/bin/sh
case "$*" in *hw.memsize*) echo "$MEMORY" ;; *) exec /usr/sbin/sysctl "$@" ;; esac
STUB
chmod +x "$root/tools/macos/winmac.sh" "$root/bin/sysctl"
check() {
    expected=$1
    shift
    actual=$(env -i PATH="$root/bin:/usr/bin:/bin:/usr/sbin:/sbin" WINMAC_GPU=metal RAYS=1 "$@" sh "$root/tools/macos/play-main-mac.sh" test.exe 2>"$root/log") || { cat "$root/log"; exit 1; }
    [ "$actual" = "$expected" ] || { echo "Expected $expected for '$*', got $actual" >&2; exit 1; }
}
small=25769803776 big=38654705664 # 24 and 36 GB
for family in 1007 1008 1009 1010; do
    printf '#!/bin/sh\necho %s\n' "$family" > "$root/target/metal/gpu-family"
    chmod +x "$root/target/metal/gpu-family"
    if [ "$family" = 1009 ]; then
        check '1 1 1 1 0' MEMORY=$big
        check '1 1 1 unset 1' MEMORY=$small
        check '1 1 1 0 1' MEMORY=$big WINMAC_METAL_FRAME_OVERLAP=0
        # Off where a part of it is off: then the render targets go on sharing memory, unless asked not to.
        check '1 1 0 1 1' MEMORY=$big WINMAC_METAL_RT_LANE=0
        check '1 0 1 1 1' MEMORY=$big WINMAC_METAL_EVENT_RELAY=0
        check '0 1 1 1 1' MEMORY=$big WINMAC_METAL_RT_ASIDE=0
        check '1 1 1 1 1' MEMORY=$big WINMAC_METAL4_CMD=0
        check '1 1 0 1 0' MEMORY=$big WINMAC_METAL_RT_LANE=0 WINMAC_METAL_ALIAS_SHARE=0
        check 'unset unset unset unset 1' MEMORY=$big RAYS=0
    else
        check 'unset unset unset unset 1' MEMORY=$big
    fi
done
echo 'Frame overlap defaults passed'
