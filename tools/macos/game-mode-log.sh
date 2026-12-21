#!/bin/sh
# Logs macOS Game Mode while a run lasts (WINMAC_GAME_MODE_LOG=1): one line at the start and one at each change.
#   tools/macos/game-mode-log.sh <process id of the run>
# Read-only: it asks gamepolicyctl for the status and never sets the policy. The status is the whole Mac's: "on"
# does not say which app has the priority. gamepolicyctl comes with Xcode, not with the command line tools alone.
set -u
pid="${1:?the process id of the run}"
every="${WINMAC_GAME_MODE_LOG_EVERY:-5}"

say() { printf 'winmac: %s Game Mode: %s\n' "$(date +%H:%M:%S)" "$1"; }

# xcode-select first: xcrun on a Mac with no developer tools opens a dialog that offers to install them.
if ! xcode-select -p >/dev/null 2>&1 || ! tool=$(xcrun -f gamepolicyctl 2>/dev/null) || [ ! -x "$tool" ]; then
    say "unknown (gamepolicyctl not found: it comes with Xcode)"
    exit 0
fi

read_status() {
    # The words "on" and "off" come wrapped in colour codes.
    text=$("$tool" game-mode status 2>/dev/null | sed "s/$(printf '\033')\[[0-9;]*m//g") || text=
    case "$text" in
        *"Game mode is on"*|*"Game mode is forced always on"*) state=on ;;
        *"Game mode is off"*|*"Game mode is forced always off"*) state=off ;;
        *) state=unknown ;;
    esac
    case "$text" in
        *"forced always"*) state="$state (forced)" ;;
        *"policy is currently automatic"*) state="$state (automatic)" ;;
        *"policy is currently disabled"*) state="$state (disabled)" ;;
    esac
}

last=
while kill -0 "$pid" 2>/dev/null; do
    read_status
    [ "$state" = "$last" ] || say "$state"
    last="$state"
    # Keeps no hold on the log once the run has ended.
    sleep "$every" >/dev/null 2>&1
done
