#!/bin/sh
# Exercise profile symbolization without LLVM or a built executable.
set -eu
cd "$(dirname "$0")/../../.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/profile.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/scratch"
export TMPDIR="$tmp/scratch" LLVM_BIN="$tmp" PROFILE_MODULE=winmac.exe
touch "$tmp/game.exe"
cat > "$tmp/llvm-readobj" <<'MOCK'
#!/bin/sh
case $mode in
  missing) exit 0 ;;
  invalid) echo 'ImageBase: 0xZZ' ;;
  *) echo 'ImageBase: 0x1000' ;;
esac
if [ "$mode" = read-error ]; then exit 7; fi
MOCK
cat > "$tmp/llvm-symbolizer" <<'MOCK'
#!/bin/sh
[ "$(cat)" = "$(printf '0x1010\n0x1020')" ] || exit 8
case $mode in
  empty) exit 0 ;;
  unknown) printf '??\n??:0:0\n\n' ;;
  *) printf 'inner::habcd\n/src/crates/a.rs:2:3\nouter\n??:0:0\n\n' ;;
esac
case $mode in
  short) exit 0 ;;
  truncated) echo fn ;;
  unterminated) printf 'fn\na:1:2\n' ;;
  *) printf '??\n??:0:0\n\n' ;;
esac
if [ "$mode" = symbol-error ]; then exit 9; fi
MOCK
chmod +x "$tmp"/llvm-*
line='winmac.exe+0x10 winmac.exe+0x20 winmac.exe+0x10'
printf '%s\n== 4 KiB pages\n%s\n' "$line" "$line" > "$tmp/report"
sed '1s|$|  [0x10 = inner (crates/a.rs:2) in outer]|' "$tmp/report" > "$tmp/named"
failed=0
export mode
for mode in read-error missing invalid symbol-error empty short truncated unterminated unknown normal no-match; do
  if [ "$mode" = no-match ]; then printf 'other.exe+0x10' > "$tmp/report"; fi
  rc=0
  tools/macos/symbolize-profile.sh "$tmp/report" "$tmp/game.exe" > "$tmp/out" 2> "$tmp/err" || rc=$?
  case $mode in
    normal) [ "$rc" = 0 ] && cmp "$tmp/named" "$tmp/out" ;;
    unknown|no-match) [ "$rc" = 0 ] && cmp "$tmp/report" "$tmp/out" ;;
    *) [ "$rc" != 0 ] && [ ! -s "$tmp/out" ] && [ -s "$tmp/err" ] ;;
  esac && [ -z "$(ls -A "$TMPDIR")" ] && { echo "PASS $mode"; continue; }
  echo "FAIL $mode (exit $rc)"
  cat "$tmp/err"
  failed=1
done
exit "$failed"
