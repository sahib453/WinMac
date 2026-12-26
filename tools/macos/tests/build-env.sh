#!/bin/sh
# The launcher's cargo builds see neither SDKROOT nor CPATH, whatever started the launcher. Runs no Wine or Cargo.
set -eu
root="$(cd "$(dirname "$0")/../../.." && pwd)"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/winmac-build-env.XXXXXX")"
trap 'rm -rf "$fixture"' EXIT
prefix="$fixture/target/wine-cx"
loader="$prefix/lib/wine/x86_64-unix"
mkdir -p "$fixture/tools/macos" "$fixture/bin" "$prefix/bin" "$loader" \
    "$prefix/lib/external/D3DMetal.framework"

# Keep the fixture's Cargo shim ahead of the system tools.
sed '/^export PATH=.*rustup\/bin:/d' "$root/tools/macos/winmac.sh" > "$fixture/tools/macos/winmac.sh"
printf '#!/bin/sh\nexit 0\n' > "$prefix/bin/wine"
touch "$loader/wine" "$loader/wine-preloader"
cat > "$fixture/bin/cargo" <<'CARGO'
#!/bin/sh
case "$1" in
    metadata) printf '%s\n' '{"target_directory":"target"}' ;;
    build) printf '%s\n' "${SDKROOT-unset}/${CPATH-unset}/${CARGO_BUILD_JOBS-unset}" >> "$BUILD_LOG" ;;
esac
CARGO
cat > "$fixture/bin/codesign" <<'CODESIGN'
#!/bin/sh
case "$1" in
    --verify) exit 0 ;;
    -dv) printf '%s\n' 'CodeDirectory v=20500 size=100 flags=0x10000(runtime) hashes=1+7' ;;
    -d)
        cat <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>com.apple.developer.cross-architecture-support</key><true/>
<key>com.apple.security.cs.disable-library-validation</key><true/>
<key>com.apple.security.cs.allow-jit</key><true/>
<key>com.apple.security.cs.allow-unsigned-executable-memory</key><true/>
</dict></plist>
PLIST
        ;;
    *) exit 0 ;;
esac
CODESIGN
chmod +x "$prefix/bin/wine" "$fixture/bin/cargo" "$fixture/bin/codesign"

launch() {
    rm -f "$fixture/build.log"
    env "$@" WINE="$prefix/bin/wine" PATH="$fixture/bin:/usr/bin:/bin" \
        WINMAC_GPU= WINMAC_SET= BUILD_LOG="$fixture/build.log" \
        sh "$fixture/tools/macos/winmac.sh" --version > "$fixture/out.log" 2>&1 || { cat "$fixture/out.log" >&2; exit 1; }
}

# As the launcher app starts it: neither variable set.
launch -u SDKROOT -u CPATH CARGO_BUILD_JOBS=3
test "$(sort -u "$fixture/build.log")" = 'unset/unset/3'

# As /usr/bin/python3, make or git start it: both set. The builds see the same as above, and the job count
# still reaches them.
launch SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk CPATH=/usr/local/include CARGO_BUILD_JOBS=3
test "$(sort -u "$fixture/build.log")" = 'unset/unset/3'

# The same for the host build of the Metal layer.
launch SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk CPATH=/usr/local/include CARGO_BUILD_JOBS=3 WINMAC_METAL=1
test "$(sort -u "$fixture/build.log")" = 'unset/unset/3'
test "$(wc -l < "$fixture/build.log")" -ge 2
