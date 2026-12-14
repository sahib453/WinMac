#!/bin/bash
# What the app made by make-app.sh runs when it is opened: the game in <game folder> on the native Metal backend,
# with no Terminal window. The output goes to bench-logs/play.log of this checkout.
#
#   tools/macos/play-app.sh <game folder> [<save backups folder>]
#
# Before each start the save folder is copied to <save backups folder> (default target/save-backups), one folder a
# start. Settings: the full city as on the console (crowds, traffic, draw distance 1), a smaller picture for the GPU
# (render scale 0.5: 960x544 before MetalFX) and nights at 0.5 of the stand-in light. Any WINMAC_* variable set
# before this runs wins. Frame generation is the game's own option (settings menu), kept in its settings file.
set -u
game="${1:?usage: $0 <game folder> [<save backups folder>]}"
cd "$(dirname "$0")/../.." || exit 1
backups="${2:-$PWD/target/save-backups}"
exe="$game/game_scarlett_master.exe"
tell() { /usr/bin/osascript -e "display alert \"GTA VI\" message \"$1\"" >/dev/null 2>&1; }
[ -f "$exe" ] || { tell "The game is not in $game any more. Run tools/macos/make-app.sh again with its folder."; exit 1; }
if pgrep -f 'release/winmac\.exe' >/dev/null; then tell "The game is already running."; exit 0; fi
# Opened from the Finder the app has only the system's PATH: the build tools are Homebrew's.
export PATH="/opt/homebrew/opt/rustup/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
export WINEPREFIX="${WINEPREFIX:-$PWD/target/wineprefix-play}"
data="$WINEPREFIX/drive_c/users/crossover/AppData/Local/winmac/data"
if [ -d "$data" ]; then
  mkdir -p "$backups" && cp -cRp "$data" "$backups/winmac-before-play-$(date +%Y%m%d-%H%M%S)" \
    || { tell "The save could not be backed up to $backups: the game was not started."; exit 1; }
fi
export WINMAC_CROWD_DENSITY="${WINMAC_CROWD_DENSITY:-1}" WINMAC_TRAFFIC_DENSITY="${WINMAC_TRAFFIC_DENSITY:-1}"
export WINMAC_DRAW_SCALE="${WINMAC_DRAW_SCALE:-1}" WINMAC_UPSCALER_MODE="${WINMAC_UPSCALER_MODE:-balanced}"
export WINMAC_AMBIENT_FLOOR="${WINMAC_AMBIENT_FLOOR:-0.5}"
mkdir -p bench-logs
# Texture cache: keep up to 1 GiB of the game's texture levels instead of 128 MiB (the default while the memory
# governor is off). At 128 MiB the store dropped and re-read 1-1.8 GB of textures every ~20 s in play on the CPU,
# worst in shops and after a respawn (2026-12-13). Remove this line to go back.
export WINMAC_KEPT_MIPS_MB="${WINMAC_KEPT_MIPS_MB:-1024}"
# Heat: the Mac's thermal pressure level (0 normal, 1 moderate, 2 heavy, ...) every 10 s while the game runs, UTC times
# like play.log, to bench-logs/thermal.log.
( sleep 15; while pgrep -f winmac.exe >/dev/null; do echo "$(date -u +%H:%M:%S) $(notifyutil -g com.apple.system.thermalpressurelevel | awk '{print $2}')"; sleep 10; done ) > bench-logs/thermal.log 2>&1 &
# The app's identity (2026-12-14): "Grand Theft Auto VI" in the menu bar and the Dock instead of "wine", the app's icon
# in the Dock, "GTA VI" as the window's title instead of the title's own, and macOS full screen once the window shows.
export WINMAC_APP_NAME="${WINMAC_APP_NAME:-Grand Theft Auto VI}" WINMAC_WINDOW_TITLE="${WINMAC_WINDOW_TITLE:-GTA VI}"
export WINMAC_FULLSCREEN="${WINMAC_FULLSCREEN:-1}"
[ -n "${WINMAC_APP_DIR:-}" ] && [ -f "$WINMAC_APP_DIR/Contents/Resources/AppIcon.icns" ] && export WINMAC_APP_ICON="${WINMAC_APP_ICON:-$WINMAC_APP_DIR/Contents/Resources/AppIcon.icns}"
exec bash tools/macos/repro-native.sh "$exe" > bench-logs/play.log 2>&1
