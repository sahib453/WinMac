#!/bin/bash
# Small, noninteractive path/runtime/space check used by WinMac.app.
set -u

ROOT="${WINMAC_PREFLIGHT_ROOT:-$(cd "$(dirname "$0")/../../.." && pwd)}"
CONFIG="${WINMAC_CONFIG:-$ROOT/winmac.toml}"
wine="${WINE:-}"
if [ -z "$wine" ]; then
  if [ "${WINMAC_WINE_ARM64:-0}" = 1 ]; then
    for candidate in "$ROOT/target/wine-arm64/bin/wine" "$HOME/Library/Caches/winmac-macos-arm64/target/wine-arm64/bin/wine"; do
      [ -x "$candidate" ] && { wine="$candidate"; break; }
    done
  else
    for candidate in "$ROOT/target/wine-cx/bin/wine" "$HOME/Library/Caches/winmac-macos/target/wine-cx/bin/wine"; do
      [ -x "$candidate" ] && { wine="$candidate"; break; }
    done
  fi
fi
PREFIX="${WINEPREFIX:-}"
if [ -z "$PREFIX" ]; then
  PREFIX="$ROOT/target/wineprefix-play"
  if [ "${WINMAC_WINE_ARM64:-0}" = 1 ] || file -bL "$wine" 2>/dev/null | head -n 1 | grep -q arm64; then
    arm64_cache="$HOME/Library/Caches/winmac-macos-arm64/target"
    translator="${WINMAC_ARM64_TRANSLATOR:-auto}"
    candidates=()
    if [ "$translator" != fex ] && { [ "$translator" = crossarch ] ||
        [ -f "$(dirname "$wine")/../lib/wine/aarch64-windows/libcrossarchitecture.dll" ]; }; then
      candidates+=("$ROOT/target/wineprefix-arm64-play-crossarch" "$arm64_cache/wineprefix-arm64-play-crossarch")
    fi
    candidates+=("$ROOT/target/wineprefix-arm64-play" "$arm64_cache/wineprefix-arm64-play")
    PREFIX="$ROOT/target/wineprefix-arm64-play"
    [ "$translator" = crossarch ] && PREFIX="$PREFIX-crossarch"
    for candidate in "${candidates[@]}"; do
      [ -d "$candidate" ] && { PREFIX="$candidate"; break; }
    done
  fi
fi

toml_path() {
  local wanted="$1" in_paths=0 line key value
  [ -r "$CONFIG" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    # Skip complete quoted strings before stripping an inline comment.
    line="$(printf '%s' "$line" | sed -E -e "s/^(([^#'\"]|'[^']*'|\"([^\"\\\\]|\\\\.)*\")*)#.*/\\1/" \
      -e 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    case "$line" in
      '[paths]') in_paths=1; continue ;;
      '['*) in_paths=0; continue ;;
    esac
    [ "$in_paths" = 1 ] || continue
    case "$line" in *=*)
      key="${line%%=*}"
      key="$(printf '%s' "$key" | sed 's/[[:space:]]*$//')"
      [ "$key" = "$wanted" ] || continue
      value="${line#*=}"
      value="$(printf '%s' "$value" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
      case "$value" in
        "'"*"'") value="${value#\'}"; value="${value%\'}" ;;
        '"'*'"') value="${value#\"}"; value="${value%\"}" ;;
      esac
      printf '%s\n' "$value"
      return 0
      ;;
    esac
  done < "$CONFIG"
}

host_path() {
  local value="$1"
  case "$value" in
    '~') value="$HOME" ;;
    '~/'*) value="$HOME/${value#\~/}" ;;
    [Zz]:\\*|[Zz]:/*) value="${value#?:}"; value="${value//\\/\/}"; value="/${value#/}" ;;
    [Cc]:\\*|[Cc]:/*) value="${value#?:}"; value="${value//\\/\/}"; value="$PREFIX/drive_c/${value#/}" ;;
    [A-Za-z]:\\*|[A-Za-z]:/*) return 2 ;;
  esac
  case "$value" in /*) ;; *) value="$ROOT/$value" ;; esac
  printf '%s\n' "$value"
}

if ! CONFIG="$(host_path "$CONFIG")" ||
   { [ -n "${WINMAC_CONFIG:-}" ] && { [ ! -f "$CONFIG" ] || [ ! -r "$CONFIG" ]; }; }; then
  echo "Cannot read WINMAC_CONFIG: $WINMAC_CONFIG. Choose a readable configuration file or unset WINMAC_CONFIG." >&2
  exit 1
fi

default_dir() {
  local name="$1" base user_dir
  if [ -n "${LOCALAPPDATA:-}" ]; then
    base="$(host_path "$LOCALAPPDATA")" || return 2
    printf '%s/winmac/%s\n' "${base%/}" "$name"
    return
  fi
  user_dir="$PREFIX/drive_c/users/crossover"
  if [ ! -d "$user_dir" ] && [ -n "${USER:-}" ] && [ -d "$PREFIX/drive_c/users/$USER" ]; then
    user_dir="$PREFIX/drive_c/users/$USER"
  fi
  if [ -d "$PREFIX/drive_c/users" ]; then
    printf '%s/AppData/Local/winmac/%s\n' "$user_dir" "$name"
  else
    base="${XDG_CACHE_HOME:-$HOME/.cache}"
    printf '%s/winmac/%s\n' "${base%/}" "$name"
  fi
}

resolve_dir() {
  local env_name="$1" config_name="$2" leaf="$3" value
  value="${!env_name:-}"
  [ -n "$value" ] || value="$(toml_path "$config_name")"
  if [ "$leaf" = data ] && [ -z "$value" ] && [ "${WINMAC_SAVES_FOLDER:-1}" != 0 ]; then
    "$(dirname "$0")/../saves-folder.sh" path
    return
  fi
  [ -n "$value" ] || { default_dir "$leaf"; return; }
  host_path "$value"
}

cache_dir="$(resolve_dir WINMAC_CACHE_DIR cache_dir cache)" || {
  echo "Cannot resolve cache_dir. Use a macOS path in WINMAC_CACHE_DIR or winmac.toml." >&2
  exit 1
}
data_dir="$(resolve_dir WINMAC_DATA_DIR data_dir data)" || {
  echo "Cannot resolve the saves folder. Check WINMAC_DATA_DIR and data_dir in winmac.toml." >&2
  exit 1
}

case "${1:-check}" in
  path)
    case "${2:-}" in cache) printf '%s\n' "$cache_dir" ;; data) printf '%s\n' "$data_dir" ;; *) exit 2 ;; esac
    exit 0
    ;;
  check) ;;
  *) echo "usage: $0 [check|path cache|path data]" >&2; exit 2 ;;
esac

game_dir="${WINMAC_PREFLIGHT_GAME_DIR:-}"
game_exe="${WINMAC_PREFLIGHT_EXE:-}"
if [ -z "$game_dir" ] || [ ! -d "$game_dir" ]; then
  echo "Game folder not found: $game_dir. Choose the folder containing the game executable in WinMac.app." >&2
  exit 1
fi
if [ -z "$game_exe" ] || [ ! -f "$game_exe" ] || [ ! -r "$game_exe" ]; then
  echo "Cannot read the executable: $game_exe. Choose the .exe from your Xbox Series copy." >&2
  exit 1
fi

if [ -z "$wine" ] || [ ! -x "$wine" ]; then
  echo "Wine not found. Complete Setup in WinMac.app or set WINE to a valid Wine executable." >&2
  exit 1
fi

for item in "$cache_dir" "$data_dir"; do
  parent="$item"
  while [ ! -e "$parent" ] && [ "$parent" != / ]; do parent="$(dirname "$parent")"; done
  if [ ! -d "$parent" ] || [ ! -r "$parent" ] || [ ! -w "$parent" ]; then
    echo "Cannot access $item. Check the cache and saves folders and their parent permissions." >&2
    exit 1
  fi
done

lock="$cache_dir/shaders/.winmac-pipeline-cache.lock"
lsof_bin="${WINMAC_PREFLIGHT_LSOF:-/usr/sbin/lsof}"
if [ "${WINMAC_CACHE_LOCK:-}" = 1 ] && [ -e "$lock" ]; then
  if [ ! -x "$lsof_bin" ]; then
    echo "Cannot check the shader cache. Restore macOS lsof and try again." >&2
    exit 1
  fi
  holder="$("$lsof_bin" -t "$lock" 2>/dev/null || true)"
  if [ -n "$holder" ]; then
    echo "Shader cache in use ($cache_dir). Close the other WinMac session and try again." >&2
    exit 1
  fi
fi

volume="$cache_dir"
while [ ! -e "$volume" ] && [ "$volume" != / ]; do volume="$(dirname "$volume")"; done
free_kb="$(df -Pk "$volume" 2>/dev/null | awk 'NR == 2 {print $4}')"
if [ -n "$free_kb" ]; then
  threshold="${WINMAC_CACHE_WARN_FREE_GB:-16}"
  case "$threshold" in *[!0-9]*|'') threshold=16 ;; esac
  free_gb=$((free_kb / 1048576))
  if [ "$free_gb" -lt "$threshold" ]; then
    echo "WARN: ${free_gb} GB free on the cache volume (threshold ${threshold} GB). Free up space, adjust WINMAC_CACHE_WARN_FREE_GB or continue." >&2
    exit 3
  fi
fi
echo "Preflight OK. Game folder, Wine and saves accessible. Cache: ${cache_dir}"
