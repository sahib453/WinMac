#!/bin/bash
# Plays as tools/macos/repro-native.sh does, with the run's log kept as <tag>.log in the checkout's git-ignored
# bench-logs folder, and every frame longer than 100 ms noted in it (WINMAC_METAL_HITCH_MS), so a run that stutters
# can be read afterwards.
#   WINMAC_GAME_EXE='Z:\path\to\title.exe' tools/macos/play-logged.sh <tag> [WINMAC_X=value ...]
# WINMAC_GAME_EXE is the full path of the title's executable (a Z:\ path or a macOS path); it may also be given as
# a WINMAC_GAME_EXE=... argument. Use a fresh tag for each run. Quit the title to end the log.
set -u
tag="${1:?a name for the log, e.g. city1}"; shift
for kv in "$@"; do export "$kv"; done
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
exe="${WINMAC_GAME_EXE:-}"
[ -n "$exe" ] || { echo "usage: WINMAC_GAME_EXE=<full path of the title's executable> $0 <tag> [WINMAC_X=value ...]" >&2; exit 2; }
: "${WINMAC_METAL_HITCH_MS:=100}"; export WINMAC_METAL_HITCH_MS
dir="$REPO/bench-logs"
log="$dir/$tag.log"
mkdir -p "$dir" || { echo "cannot create log directory: $dir" >&2; exit 1; }

# Reject special files too (noclobber alone can open a FIFO). Keep the
# descriptor from the exclusive open so concurrent runs cannot share a log.
set -C
if [ -e "$log" ] || [ -L "$log" ] || ! exec 3>"$log"; then
    if [ -e "$log" ] || [ -L "$log" ]; then
        echo "log already exists: $log (choose another tag)" >&2
    else
        echo "cannot create log file: $log" >&2
    fi
    exit 1
fi
set +C
echo "log: $log"
# RAYS=1 traces by the title's ray programs, translated as Metal ray queries. RAYS=compute uses the title's
# ray traversal as translated compute. RAYS=0 selects stand-in lighting.
launcher="$REPO/tools/macos/repro-native.sh"
[ "${RAYS:-}" = 1 ] && launcher="$REPO/tools/macos/play-rays.sh"
exec "$launcher" "$exe" >&3 2>&1 3>&-
