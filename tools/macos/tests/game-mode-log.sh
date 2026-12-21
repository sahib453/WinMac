#!/bin/sh
# Checks tools/macos/game-mode-log.sh on a stand-in gamepolicyctl: changes only, colour codes, a missing tool, and
# that it ends with the run.
set -eu
root="$(cd "$(dirname "$0")/../../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/winmac-game-mode.XXXXXX")"
run=
trap '[ -z "$run" ] || kill "$run" 2>/dev/null || true; rm -rf "$work"' EXIT
mkdir "$work/bin"

# Each status call prints the next line of $work/answers, then stays at the last one.
cat >"$work/bin/gamepolicyctl" <<STUB
#!/bin/sh
[ "\$*" = "game-mode status" ] || { echo "\$*" >> "$work/unexpected"; exit 1; }
n=\$(cat "$work/count" 2>/dev/null || echo 0); n=\$((n + 1)); echo "\$n" > "$work/count"
total=\$(wc -l < "$work/answers"); [ "\$n" -le "\$total" ] || { n=\$total; touch "$work/done"; }
printf "\$(sed -n "\${n}p" "$work/answers")\n"
STUB
printf '#!/bin/sh\necho /stand-in\n' >"$work/bin/xcode-select"
printf '#!/bin/sh\necho "%s"\n' "$work/bin/gamepolicyctl" >"$work/bin/xcrun"
chmod +x "$work/bin"/*

cat >"$work/answers" <<'ANSWERS'
Game mode is \033[0;31moff\033[0;0m.\nGame mode enablement policy is currently automatic.
Game mode is \033[0;31moff\033[0;0m.\nGame mode enablement policy is currently automatic.
Game mode is \033[0;32mon\033[0;0m.\nGame mode enablement policy is currently automatic.
Game mode is \033[0;32mon\033[0;0m. Game mode will soon turn off.\nGame mode enablement policy is currently automatic.
Game mode is forced always on.
Some other text
ANSWERS

sleep 60 & run=$!
PATH="$work/bin:$PATH" WINMAC_GAME_MODE_LOG_EVERY=0.05 sh "$root/tools/macos/game-mode-log.sh" "$run" >"$work/log" & helper=$!
i=0
while [ ! -e "$work/done" ]; do
    i=$((i + 1)); [ "$i" -lt 200 ] || { echo "The helper stopped reading the status" >&2; cat "$work/log" >&2; exit 1; }
    sleep 0.05
done
kill "$run"; wait "$run" 2>/dev/null || true; run=
wait "$helper"
sed 's/^winmac: [0-9][0-9]:[0-9][0-9]:[0-9][0-9] //' "$work/log" >"$work/got"
cat >"$work/want" <<'WANT'
Game Mode: off (automatic)
Game Mode: on (automatic)
Game Mode: on (forced)
Game Mode: unknown
WANT
diff "$work/want" "$work/got"
test ! -e "$work/unexpected" || { echo "Only the status may be asked for:" >&2; cat "$work/unexpected" >&2; exit 1; }

# The command line tools alone have no gamepolicyctl: one line, and it ends while the run goes on.
printf '#!/bin/sh\nexit 72\n' >"$work/bin/xcrun"
line=$(PATH="$work/bin:$PATH" sh "$root/tools/macos/game-mode-log.sh" "$$")
case "$line" in
    "winmac: "*" Game Mode: unknown (gamepolicyctl not found: it comes with Xcode)") ;;
    *) echo "Unexpected line without the tool: $line" >&2; exit 1 ;;
esac

echo "Game Mode log checks passed"
