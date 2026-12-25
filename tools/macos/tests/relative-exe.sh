#!/bin/sh
# A relative game path reaches Wine as the file the caller meant, though winmac.sh changes to the checkout. Wine and
# cargo are stubs.
set -eu
repo=$(cd "$(dirname "$0")/../../.." && pwd)
work=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/relative exe.XXXXXX")" && pwd -P)
trap 'rm -rf "$work"' EXIT
root="$work/check out"
mkdir -p "$root/tools/macos" "$work/bin" "$work/wine/bin" "$work/wine/lib/external/D3DMetal.framework" "$work/games/sub"
cp "$repo/tools/macos/repro-native.sh" "$repo/tools/macos/play-main-mac.sh" "$root/tools/macos/"
# Without the rustup line, so that the stub cargo is found.
sed '/^export PATH=.*rustup/d' "$repo/tools/macos/winmac.sh" > "$root/tools/macos/winmac.sh"
chmod +x "$root/tools/macos/winmac.sh"
cat > "$work/bin/cargo" <<END
#!/bin/sh
[ "\$1" != metadata ] || echo '{"target_directory":"$work/target"}'
END
cat > "$work/wine/bin/wine" <<'END'
#!/bin/sh
printf '%s\n' "$@"
END
chmod +x "$work/bin/cargo" "$work/wine/bin/wine"
: > "$work/games/sub/title.exe"
want="Z:$(printf '%s' "$work/games/sub/title.exe" | tr '/' '\\')"
cd "$work/games"
for launcher in winmac play-main-mac repro-native; do
    for given in sub/title.exe "$work/games/sub/title.exe" 'Z:\games\title.exe'; do
        expect=$want
        case "$given" in Z:*) expect=$given ;; esac
        set -- "$given"
        [ "$launcher" != winmac ] || set -- run --execute "$given"
        env -i PATH="$work/bin:/usr/bin:/bin" HOME="$work" WINE="$work/wine/bin/wine" WINMAC_HELPER_DXC=/usr/bin/true \
            WINMAC_SAVES_FOLDER=0 WINEPREFIX="$work/prefix" WINMAC_GPU="${WINMAC_GPU:-}" \
            bash "$root/tools/macos/$launcher.sh" "$@" > "$work/out" 2> "$work/err" || { cat "$work/err" >&2; exit 1; }
        grep -qxF -- "$expect" "$work/out" || { echo "FAIL: $launcher $given:" >&2; cat "$work/out" "$work/err" >&2; exit 1; }
    done
done
echo "relative-exe: ok"
