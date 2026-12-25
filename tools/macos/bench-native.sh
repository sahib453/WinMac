#!/bin/bash
# One timed run of tools/macos/repro-native.sh for comparing settings: it starts the game, lets it run DURATION seconds
# (the first screens are passed by the key presses play-main-mac.sh sends), stops only the processes it started, and
# prints the score of the run's 5 s windows.
#   tools/macos/bench-native.sh <game executable> <tag> [seconds=300] [WINMAC_X=value ...]
# The log goes to <tag>.log in the checkout's git-ignored bench-logs folder. Build winmac.exe first (cargo build --release -p winmac --target
# x86_64-pc-windows-gnullvm) or the build time eats the run. Noise between two identical runs is about +-1.5 fps:
# compare variants only in interleaved pairs (A, B, A, B, ...) with 25 s between runs.
set -u
exe="${1:?game executable}"; tag="${2:?tag}"; dur="${3:-300}"; shift 3 2>/dev/null || shift $#
for kv in "$@"; do export "$kv"; done
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
mem=$(ioreg -r -d 1 -c AGXAccelerator -w0 | grep -o '"In use system memory"=[0-9]*' | cut -d= -f2)
[ "${mem:-0}" -lt 3000000000 ] || { echo "the GPU still holds $((mem / 1048576)) MiB from an earlier run; wait or reboot" >&2; exit 1; }
mkdir -p "$REPO/bench-logs" || exit $?
log="$REPO/bench-logs/$tag.log"

cancel() {
    kill -TERM %launch %countdown 2>/dev/null
    exit "$1"
}
launch() { exec "$REPO/tools/macos/repro-native.sh" "$exe"; }
countdown() { exec sleep "$dur"; }
active_jobs() { jobs -pr; jobs -ps; }
trap 'cancel 129' HUP
trap 'cancel 130' INT
trap 'cancel 143' TERM
# Give the launcher and timer separate process groups. Bash job specs let us
# signal the owned groups without collecting descendant PIDs that can go stale.
set -m
launch </dev/null > "$log" 2>&1 &
top=$!
countdown &
timer=$!
set +m

timed_stop=0
while :; do
    active=$(active_jobs)
    active=" ${active//$'\n'/ } "
    [[ "$active" == *" $top "* ]] || break
    if [[ "$active" != *" $timer "* ]]; then
        wait "$timer" || {
            status=$?
            printf 'bench-native: timer failed (exit %s), log: %s\n' "$status" "$log" >&2
            cancel "$status"
        }
        if kill -TERM %launch 2>/dev/null; then
            timed_stop=1
            sleep 5
            if [[ "$(active_jobs)" == "$top" ]]; then
                printf 'bench-native: launcher did not stop after TERM, log: %s\n' "$log" >&2
                exit 1
            fi
        fi
        break
    fi
    sleep 0.1
done
if [ "$timed_stop" -eq 0 ]; then
    kill -TERM %countdown 2>/dev/null
    wait "$timer" 2>/dev/null
fi

status=0
wait "$top" 2>/dev/null || status=$?
if [ "$status" -ne 0 ] && ! { [ "$timed_stop" -eq 1 ] && [ "$status" -eq 143 ]; }; then
    printf 'bench-native: launcher failed (exit %s), log: %s\n' "$status" "$log" >&2
    exit "$status"
fi
"$REPO/tools/macos/score-bench.sh" --require-frames "$log"
