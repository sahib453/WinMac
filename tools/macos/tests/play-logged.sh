#!/bin/bash
# Run only a copy of the wrapper with stub launchers.
set -eu
tmp=$(mktemp -d)
repo="$tmp/mock checkout"
bin="$repo/tools/macos"
logs="$repo/bench-logs"
trap 'chmod u+w "$logs" 2>/dev/null || true; rm -rf "$tmp"' EXIT
mkdir -p "$bin"
cp "$(dirname "$0")/../play-logged.sh" "$bin/"
cat > "$bin/repro-native.sh" <<'STUB'
#!/bin/bash
echo called >> "$calls"
echo "${0##*/}|$1|$WINMAC_METAL_HITCH_MS"
echo stderr >&2
exit "$status"
STUB
chmod +x "$bin/repro-native.sh"
cp "$bin/repro-native.sh" "$bin/play-rays.sh"
export calls="$tmp/calls" status=0 WINMAC_GAME_EXE='/mock game/title.exe' RAYS=compute
unset WINMAC_METAL_HITCH_MS
play="$bin/play-logged.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }

"$play" 'a run' > "$tmp/out"
grep -Fx "log: $logs/a run.log" "$tmp/out"
printf 'repro-native.sh|%s|100\nstderr\n' "$WINMAC_GAME_EXE" | diff - "$logs/a run.log"
rc=0
status=37 "$play" rays RAYS=1 WINMAC_METAL_HITCH_MS=55 'WINMAC_GAME_EXE=other game.exe' || rc=$?
[ "$rc" = 37 ] || fail "launcher returned $rc"
grep -Fx 'play-rays.sh|other game.exe|55' "$logs/rays.log"

reject() {
    : > "$calls"
    if "$play" "$1" > "$tmp/out" 2> "$tmp/err"; then fail "accepted $1"; fi
    [ ! -s "$calls" ] && [ ! -s "$tmp/out" ] || fail "started $1"
    grep -F "$2" "$tmp/err" || fail "missing diagnostic for $1"
}
echo original > "$logs/a run.log"
reject 'a run' 'already exists'
grep -Fx original "$logs/a run.log"

: > "$calls"
"$play" race > "$tmp/one" 2>&1 & first=$!
"$play" race > "$tmp/two" 2>&1 & second=$!
a=0; b=0
wait "$first" || a=$?
wait "$second" || b=$?
case "$a,$b" in 0,1|1,0) ;; *) fail "race returned $a,$b" ;; esac
[ "$(cat "$calls")" = called ] || fail "launcher count"
cmp "$logs/race.log" <(printf 'repro-native.sh|%s|100\nstderr\n' "$WINMAC_GAME_EXE")

# A privileged account may still be able to write a read-only directory.
chmod a-w "$logs"
if [ ! -w "$logs" ]; then
    reject denied 'cannot create log file'
    [ ! -e "$logs/denied.log" ] || fail "created denied.log"
fi
chmod u+w "$logs"

# Missing parent forces open failure even when running as root.
reject missing/run 'cannot create log file'
mv "$logs" "$tmp/saved"
touch "$logs"
reject blocked 'cannot create log directory'
