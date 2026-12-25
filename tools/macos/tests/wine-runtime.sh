#!/bin/sh
# Exercise the real launcher with an isolated cache and stub build/launch tools.
set -eu
root=$(cd "$(dirname "$0")/../../.." && pwd)
tmp=$(mktemp -d -t winmac-wine)
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
repo="$tmp/WinMac copy"
cache="$tmp/Library/Caches/winmac-macos/target"
prefix="$repo/target/wine-cx"
unix="$prefix/lib/wine/x86_64-unix"
launcher="$repo/tools/macos/winmac.sh"
mkdir -p "$repo/tools/macos" "$tmp/bin" "$(dirname "$cache")" "$prefix/bin" \
    "$unix" "$prefix/lib/external/D3DMetal.framework"
# As in wine-signing.sh, keep the Cargo stub first.
sed '/^export PATH=.*rustup\/bin:/d' "$root/tools/macos/winmac.sh" > "$launcher"
cat > "$tmp/bin/cargo" <<'STUB'
#!/bin/sh
touch "$HOME/built"
if [ "$1" = metadata ]; then echo '{"target_directory":"target"}'; fi
STUB
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/codesign"
printf '#!/bin/sh\necho "$0"\n' > "$prefix/bin/wine"
chmod +x "$tmp/bin/"* "$prefix/bin/wine"

launch() {
    env -i HOME="$tmp" PATH="$tmp/bin:/usr/bin:/bin" WINMAC_SAVES_FOLDER=0 \
        WINMAC_WINE_ARM64="${2:-0}" WINE="${1:-}" sh "$launcher" --version
}
reject() {
    rm -f "$tmp/built"
    if launch > "$tmp/log" 2>&1; then
        echo "Unexpected launch without $1" >&2
        exit 1
    fi
    test ! -e "$tmp/built"
    grep -Fq "$1" "$tmp/log"
    grep -Fq './setup.sh' "$tmp/log"
}

echo stamp > "$prefix/.winmac-patches"
reject "$unix/ntdll.so"
echo stub > "$tmp/mock-ntdll"
ln -s "$tmp/mock-ntdll" "$unix/ntdll.so"
ln -s "$tmp/old location/target" "$cache"
# A moved checkout with a complete local install still works.
test "$(launch)" = "$prefix/bin/wine"
chmod 000 "$tmp/mock-ntdll"
if [ ! -r "$tmp/mock-ntdll" ]; then
    reject "$unix/ntdll.so"
    grep -Fq 'missing, unreadable or empty' "$tmp/log"
fi
chmod 600 "$tmp/mock-ntdll"
rm "$tmp/mock-ntdll"
reject "$unix/ntdll.so"
grep -Fq '.winmac-patches' "$tmp/log"
test -f "$prefix/.winmac-patches"
test -L "$unix/ntdll.so"
: > "$tmp/mock-ntdll"
reject "$unix/ntdll.so"

mv "$repo/target" "$tmp/External Disk"
reject "$cache"
grep -Fq "old location/target" "$tmp/log"
test -L "$cache"
# A dangling Rosetta cache must not interfere with native Wine selection.
arm="$repo/target/wine-arm64"
app="$arm/lib/wine/aarch64-unix/wine.app/Contents/MacOS"
mkdir -p "$arm/bin" "$app" "$arm/lib/external/D3DMetal.framework"
cp "$tmp/External Disk/wine-cx/bin/wine" "$arm/bin/wine"
ln -s "$arm/bin/wine" "$app/wine"
printf '#!/bin/sh\necho arm64\n' > "$tmp/bin/file"
chmod +x "$tmp/bin/file"
test "$(launch '' 1)" = "$arm/bin/wine"
rm "$tmp/bin/file"
rm "$cache"
ln -s "$tmp/External Disk" "$cache"
reject 'ntdll.so'
echo stub > "$tmp/mock-ntdll"
test "$(launch)" = "$cache/wine-cx/bin/wine"

# An explicit relative Wine path can use a different layout.
cd "$tmp"
mv "$tmp/External Disk/wine-cx/lib/wine/x86_64-unix" "$tmp/External Disk/wine-cx/lib/wine/aarch64-unix"
test "$(launch 'External Disk/wine-cx/bin/wine')" = "$tmp/External Disk/wine-cx/bin/wine"
# Unmarked installations do not promise setup.sh's layout.
rm "$tmp/External Disk/wine-cx/.winmac-patches"
test "$(launch)" = "$cache/wine-cx/bin/wine"
rm "$tmp/External Disk/wine-cx/bin/wine"
reject "$cache/wine-cx/bin/wine"
echo 'Wine runtime checks passed'
