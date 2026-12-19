#!/bin/sh
# Exercise release publication only. Stop at the first model command.
set -eu
mac=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" TMPDIR="$tmp" WINDOWS_CC=/usr/bin/true
unset WINMAC_FSR4_ROOT
export WINMAC_FSR4_PORT=4.7
root="$HOME/Library/Application Support/WinMac/fsr4-native-macos-v4.7"
release=fsr4-mac-v4.7-crossover
mkdir -p "$tmp/bin" "$tmp/tools/macos/fsr4" "$root"
cp "$mac/fsr4/install.sh" "$tmp/tools/macos/fsr4/"
cat > "$tmp/bin/mock" <<'MOCK'
#!/bin/sh
set -eu
case "${0##*/}" in
    xcrun) exit 0 ;;
    pgrep) exit 1 ;;
    curl)
        printf zip > "$5"
        [ "$stage" != download ] || exit 18 ;;
    shasum)
        [ "$stage" != checksum ] || { echo mismatch; exit 0; }
        echo 089e0ca4e0d5045406e2b8fe5a0c47d2b0fdce89beb9abbf58168b2d3b904e7c ;;
    unzip)
        dir="$4/fsr4-mac-v4.7-crossover"
        mkdir -p "$dir/src"
        [ "$stage" != extract ] || exit 9
        echo complete > "$dir/src/sample" ;;
    python3)
        case " $* " in *" -c "*) exec /usr/bin/python3 "$@" ;; esac
        echo model > "$HOME/model"
        exit 42 ;;
esac
MOCK
chmod +x "$tmp/bin/mock"
for name in xcrun pgrep curl shasum unzip python3; do
    ln -s mock "$tmp/bin/$name"
done
export PATH="$tmp/bin:/usr/bin:/bin"
run() {
    status=0
    stage=$1 sh "$tmp/tools/macos/fsr4/install.sh" > "$tmp/log" 2>&1 || status=$?
    if [ -e "$root/$release" ]; then echo "nested release after $1" >&2; exit 1; fi
    if [ "$status" != "$2" ]; then cat "$tmp/log"; exit 1; fi
}
run download 18
run checksum 1
run extract 9
[ ! -e "$root/src" ]
echo keep > "$root/other"
run occupied 1
[ "$(cat "$root/other")" = keep ]
[ ! -e "$HOME/model" ]
rm "$root/other"
run retry 42
[ "$(cat "$root/src/sample")" = complete ]
[ -f "$HOME/model" ]
export WINMAC_FSR4_ROOT="$HOME/new folder/runtime"
root=$WINMAC_FSR4_ROOT
run fresh 42
[ "$(cat "$root/src/sample")" = complete ]
echo "FSR 4 installer recovery passed"
