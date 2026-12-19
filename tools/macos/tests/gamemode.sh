#!/bin/sh
# Exercise the Game Mode stub app without Wine: the environment, the working folder and the arguments reach the
# command, and the command's process belongs to the games-category bundle.
set -eu
root="$(cd "$(dirname "$0")/../../.." && pwd)"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/winmac-gamemode-test.XXXXXX")"
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture/tools/macos" "$fixture/work dir"
cp "$root/tools/macos/gamemode.sh" "$fixture/tools/macos/"
cd "$fixture/work dir"
out="$fixture/out.txt"
GM_TEST_VALUE="a b=c" sh "$fixture/tools/macos/gamemode.sh" /bin/sh -c '
    echo "value=$GM_TEST_VALUE"
    echo "dir=$(pwd -P)"
    echo "arg=$1"
    echo "pid=$$"
    /usr/bin/lsappinfo info -only bundleid "$(/usr/bin/lsappinfo find pid=$$)"
' sh "two words" > "$out" 2> "$fixture/err.txt"
grep -qx 'value=a b=c' "$out"
grep -qx "dir=$(pwd -P)" "$out"
grep -qx 'arg=two words' "$out"
grep -q 'bundleID="com.sahib453.winmac.game"' "$out"
plist="$fixture/target/WinMac Game.app/Contents/Info.plist"
plutil -extract LSApplicationCategoryType raw "$plist" | grep -qx public.app-category.games
# A command that cannot start is reported on stderr, not hidden.
sh "$fixture/tools/macos/gamemode.sh" /nonexistent/command > /dev/null 2> "$fixture/err2.txt" || true
grep -q 'cannot run /nonexistent/command' "$fixture/err2.txt"
echo "gamemode tests passed"
