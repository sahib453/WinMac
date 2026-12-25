#!/bin/sh
# The FSR 4 installer stops before its download when Xcode has only the stand-in for a missing Metal toolchain.
set -eu
mac=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/tools/macos/fsr4"
cp "$mac/fsr4/install.sh" "$tmp/tools/macos/fsr4/"
# `xcrun -f` finds the stand-in as it finds the compiler; only running it tells them apart.
cat > "$tmp/bin/xcrun" <<'MOCK'
#!/bin/sh
case "$1" in -f | --find) echo /Xcode/usr/bin/metal; exit 0 ;; esac
[ "$toolchain" = missing ] || exit 0
echo "error: cannot execute tool 'metal' due to missing Metal Toolchain" >&2
exit 1
MOCK
printf '#!/bin/sh\nexit 1\n' > "$tmp/bin/pgrep"
printf '#!/bin/sh\necho download >> "$HOME/downloads"\nexit 18\n' > "$tmp/bin/curl"
chmod +x "$tmp/bin/"*
run() {
    mkdir "$tmp/$1"
    status=0
    env -i HOME="$tmp/$1" TMPDIR="$tmp" PATH="$tmp/bin:/usr/bin:/bin" WINDOWS_CC=/usr/bin/true toolchain="$1" \
        sh "$tmp/tools/macos/fsr4/install.sh" > "$tmp/log" 2>&1 || status=$?
    if [ "$status" != "$2" ]; then echo "FAIL $1: exit $status, not $2" >&2; cat "$tmp/log" >&2; exit 1; fi
}
run missing 1
grep -q 'xcodebuild -downloadComponent MetalToolchain' "$tmp/log"
[ ! -e "$tmp/missing/downloads" ]
run installed 18
[ -e "$tmp/installed/downloads" ]
echo "FSR 4 Metal toolchain check passed"
