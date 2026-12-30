#!/bin/bash
set -euo pipefail

repo="$(cd "$(dirname "$0")/../../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
root="$tmp/checkout"
game="$tmp/game"
cache="$tmp/cache-on-volume"
data="$tmp/data"
mkdir -p "$root/target/wine-cx/bin" "$game" "$cache/shaders" "$data" "$tmp/bin"
touch "$game/title.exe"
printf '#!/bin/sh\nexit 0\n' > "$root/target/wine-cx/bin/wine"
chmod +x "$root/target/wine-cx/bin/wine"
cat > "$root/winmac.toml" <<EOF
[paths]
cache_dir = '$cache'
data_dir = '$data'
EOF

export WINMAC_PREFLIGHT_ROOT="$root"
export WINMAC_PREFLIGHT_GAME_DIR="$game"
export WINMAC_PREFLIGHT_EXE="$game/title.exe"
export WINMAC_CONFIG="$root/winmac.toml"
export WINMAC_PREFLIGHT_LSOF="$tmp/bin/lsof"
export WINMAC_CACHE_WARN_FREE_GB=0
printf '#!/bin/sh\nexit 0\n' > "$WINMAC_PREFLIGHT_LSOF"
chmod +x "$WINMAC_PREFLIGHT_LSOF"

actual="$(bash "$repo/tools/macos/launcher/preflight.sh" path cache)"
[[ "$actual" == "$cache" ]]
actual="$(bash "$repo/tools/macos/launcher/preflight.sh" path data)"
[[ "$actual" == "$data" ]]
actual="$(WINMAC_CACHE_DIR="$tmp/environment-cache" bash "$repo/tools/macos/launcher/preflight.sh" path cache)"
[[ "$actual" == "$tmp/environment-cache" ]]
actual="$(WINMAC_CACHE_DIR="Z:$tmp/z-cache" bash "$repo/tools/macos/launcher/preflight.sh" path cache)"
[[ "$actual" == "$tmp/z-cache" ]]
bash "$repo/tools/macos/launcher/preflight.sh" check >/dev/null

probe="$repo/tools/macos/launcher/preflight.sh"
(
  export WINMAC_CONFIG="Z:$tmp/settings.toml" WINMAC_SUPPORT_DIR="$tmp/support"
  mkdir -p "$WINMAC_SUPPORT_DIR"
  printf '%s\n' "$tmp/shared saves" > "$WINMAC_SUPPORT_DIR/saves-folder"
  if bash "$probe" path cache >"$tmp/out" 2>&1; then exit 1; fi
  grep -q 'Cannot read WINMAC_CONFIG' "$tmp/out"
  cat > "$tmp/settings.toml" <<EOF
[paths] # locations
cache_dir = "$tmp/cache #1" # keep the hash
EOF
  [[ "$(bash "$probe" path cache)" == "$tmp/cache #1" ]]
  [[ "$(bash "$probe" path data)" == "$tmp/shared saves" ]]
  touch "$tmp/shared saves"
  if bash "$probe" check >"$tmp/out" 2>&1; then exit 1; fi
  grep -Fq "$tmp/shared saves" "$tmp/out"
  export WINMAC_SAVES_FOLDER=0 WINMAC_WINE_ARM64=1
  unset WINEPREFIX WINMAC_ARM64_TRANSLATOR
  arm="$root/target/wine-arm64"
  prefix="$root/target/wineprefix-arm64-play"
  mkdir -p "$arm/bin" "$arm/lib/wine/aarch64-windows" "$prefix" "$prefix-crossarch"
  cp "$root/target/wine-cx/bin/wine" "$arm/bin/wine"
  touch "$arm/lib/wine/aarch64-windows/libcrossarchitecture.dll"
  printf "[paths]\ncache_dir = 'C:/cache#2' # comment\n" > "$tmp/settings.toml"
  [[ "$(bash "$probe" path cache)" == "$prefix-crossarch/drive_c/cache#2" ]]
  [[ "$(WINMAC_ARM64_TRANSLATOR=fex bash "$probe" path cache)" == "$prefix/drive_c/cache#2" ]]
)

if WINMAC_PREFLIGHT_EXE="$game/missing.exe" bash "$repo/tools/macos/launcher/preflight.sh" check >"$tmp/out" 2>&1; then
  echo "missing executable unexpectedly passed" >&2; exit 1
fi
grep -q 'Cannot read the executable' "$tmp/out"

printf '#!/bin/sh\necho 4242\n' > "$WINMAC_PREFLIGHT_LSOF"
chmod +x "$WINMAC_PREFLIGHT_LSOF"
touch "$cache/shaders/.winmac-pipeline-cache.lock"
WINMAC_CACHE_LOCK=0 bash "$repo/tools/macos/launcher/preflight.sh" check >/dev/null
if WINMAC_CACHE_LOCK=1 bash "$repo/tools/macos/launcher/preflight.sh" check >"$tmp/out" 2>&1; then
  echo "active shader cache unexpectedly passed" >&2; exit 1
fi
grep -q 'Close the other WinMac session' "$tmp/out"
rm "$cache/shaders/.winmac-pipeline-cache.lock"

cat > "$tmp/bin/df" <<'EOF'
#!/bin/sh
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/test 1000000 999000 1000 99%% /\n'
EOF
chmod +x "$tmp/bin/df"
if PATH="$tmp/bin:/usr/bin:/bin" WINMAC_CACHE_WARN_FREE_GB=16 bash "$repo/tools/macos/launcher/preflight.sh" check >"$tmp/out" 2>&1; then
  echo "low cache space unexpectedly passed without a warning" >&2; exit 1
else
  status=$?
  [[ $status == 3 ]]
fi
grep -q 'WARN: 0 GB free' "$tmp/out"

unset WINMAC_UPSCALER_MODE WINMAC_FULL_SUN_SHADOWS
for override in WINMAC_UPSCALER_MODE=quality WINMAC_FULL_SUN_SHADOWS=1 WINMAC_UPSCALER_MODE=; do
  if env "$override" bash "$repo/tools/macos/bench-air-m5.sh" "$game/title.exe" 1 >"$tmp/out" 2>&1; then
    echo "benchmark accepted $override" >&2; exit 1
  else
    [[ $? == 2 ]]
  fi
  grep -q "Unset ${override%%=*}" "$tmp/out"
done

# Stop a simulated trial without starting another one or scoring the comparison.
mkdir -p "$root/tools/macos"
cp "$repo/tools/macos/bench-air-m5.sh" "$root/tools/macos/"
cat > "$root/tools/macos/bench-native.sh" <<'EOF'
#!/bin/bash
echo $$ >> "$WINMAC_PREFLIGHT_ROOT/trials"
exec sleep 5
EOF
chmod +x "$root/tools/macos/bench-native.sh"
bash "$root/tools/macos/bench-air-m5.sh" "$game/title.exe" 5 &
comparison=$!
for ((i=0; i<100; i++)); do
  [ -s "$root/trials" ] && break
  sleep 0.02
done
kill -TERM "$comparison"
if wait "$comparison"; then exit 1; else [[ $? == 143 ]]; fi
[[ "$(wc -l < "$root/trials")" -eq 1 ]]
if kill -0 "$(cat "$root/trials")" 2>/dev/null; then exit 1; fi

echo "launcher preflight shell checks passed"
