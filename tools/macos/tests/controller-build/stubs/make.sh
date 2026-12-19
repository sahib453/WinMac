#!/bin/sh
set -eu
for target in "$@"; do
  case "$target" in
    -j*) ;;
    server/wineserver|dlls/ntdll/ntdll.so|dlls/winebus.sys/winebus.so|dlls/winecoreaudio.drv/winecoreaudio.so)
      mkdir -p "$(dirname "$target")"
      printf 'rebuilt %s\n' "$target" > "$target" ;;
    *) echo "unexpected full build/install: $target" >&2; exit 1 ;;
  esac
done
