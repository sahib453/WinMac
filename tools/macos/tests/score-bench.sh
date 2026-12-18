#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export DETAIL=
good="$tmp/good log"
empty="$tmp/empty"
printf '%s\n' 'metal frame summary fps=30 frame_ms=33 gpu_ms=22' \
  'metal frame summary fps=10 frame_ms=100 gpu_ms=50' > "$good"
echo 'other fps=40 frame_ms=25 gpu_ms=10' > "$empty"
score='good log: n=2 min=10.0 p5=10.0 p10=10.0 med=20.0 mean=20.0 >=20:50% >=25:50% >=30:50%'
test "$(sh score-bench.sh "$good" "$empty")" = "$score
empty: no data"
test "$(DETAIL=1 sh score-bench.sh "$good")" = "$score
5 s  30.00 fps  frame 33.0 ms  gpu 22.0 ms
10 s  10.00 fps  frame 100.0 ms  gpu 50.0 ms"

fails() {
  expected=$1
  failed=$2
  shift 2
  if sh score-bench.sh "$@" > "$tmp/out" 2> "$tmp/err"; then
    echo "unexpected success: $*" >&2
    exit 1
  fi
  test "$(cat "$tmp/out")" = "$expected"
  grep -Fq "$failed" "$tmp/err"
}
fails '' missing "$tmp/missing"
fails '' "$tmp" "$tmp"
fails "$score
empty: no data" missing "$good" "$tmp/missing" "$empty"
chmod 000 "$empty"
if [ ! -r "$empty" ]; then fails '' empty "$empty"; fi

for tool in sed awk; do
  printf '%s\n' '#!/bin/sh' 'echo "30 33 22"' 'exit 7' > "$tmp/$tool"
  chmod +x "$tmp/$tool"
  PATH="$tmp:$PATH" fails '' 'good log' "$good"
  rm "$tmp/$tool"
done
