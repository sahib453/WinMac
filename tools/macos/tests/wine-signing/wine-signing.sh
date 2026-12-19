#!/bin/sh
# Exercise the launcher's signature checks without running Wine or Cargo.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root="$(cd "$(dirname "$0")/../../../.." && pwd)"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/winmac-signing.XXXXXX")"
trap 'rm -rf "$fixture"' EXIT
prefix="$fixture/target/wine-cx"
loader="$prefix/lib/wine/x86_64-unix"
mkdir -p "$fixture/tools/macos/build" "$fixture/bin" "$prefix/bin" "$loader" \
    "$prefix/lib/external/D3DMetal.framework"

# Keep the fixture's Cargo shim ahead of the system tools.
sed '/^export PATH=.*rustup\/bin:/d' "$root/tools/macos/build/winmac.sh" > "$fixture/tools/macos/build/winmac.sh"
printf '#!/bin/sh\nexit 0\n' > "$prefix/bin/wine"
touch "$loader/wine" "$loader/wine-preloader"
cat "$here/stubs/cargo.sh" > "$fixture/bin/cargo"
cat "$here/stubs/codesign.sh" > "$fixture/bin/codesign"
chmod +x "$prefix/bin/wine" "$fixture/bin/cargo" "$fixture/bin/codesign"

launch() {
    WINE="$prefix/bin/wine" PATH="$fixture/bin:/usr/bin:/bin" \
        WINMAC_GPU= WINMAC_SET= SIGNING_LOG="$fixture/signing.log" \
        sh "$fixture/tools/macos/build/winmac.sh" --version
}

launch
test -f "$loader/wine-preloader.signed"
cp "$fixture/signing.log" "$fixture/first-launch.log"
launch
cmp "$fixture/first-launch.log" "$fixture/signing.log"
printf '%s\n' 'Wine signing: preloader signed once'
