#!/bin/bash
# Run with /bin/bash to exercise the macOS system shell. Only fixture scripts are launched.
set -eu
root="$(cd "$(dirname "$0")/../../.." && pwd)"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/winmac-benchmark.XXXXXX")"
cleanup() {
    if kill -TERM %unrelated 2>/dev/null; then wait %unrelated 2>/dev/null || :; fi
    rm -rf "$fixture"
}
trap cleanup EXIT
dir="$fixture/tools/macos"
mkdir -p "$dir" "$fixture/bin" "$fixture/log directory"
cp "$root/tools/macos/bench-native.sh" "$root/tools/macos/score-bench.sh" "$dir/"

cat >"$fixture/bin/ioreg" <<'STUB'
#!/bin/sh
echo '"In use system memory"=0'
STUB
cat >"$dir/repro-native.sh" <<'STUB'
#!/bin/sh
test "$1" = mock.exe || exit 99
case "$MOCK_RUN" in
    error) echo 'mock launch failed' >&2; exit 7 ;;
    partial) cat "$MOCK_LOG"; exit 7 ;;
    early-term) cat "$MOCK_LOG"; kill -TERM "$$"; exit 99 ;;
    timed|timed-empty|timed-error)
        [ "$MOCK_RUN" = timed-empty ] || cat "$MOCK_LOG"
        if [ "$MOCK_RUN" = timed-error ]; then trap 'exit 7' TERM; fi
        sh -c 'trap "echo descendant-stopped; exit 0" TERM
               echo descendant-ready
               i=0
               while [ "$i" -lt 40 ]; do /bin/sleep 0.2; i=$((i + 1)); done
               exit 99' &
        wait "$!"
        ;;
    *) exit 99 ;;
esac
STUB
chmod +x "$fixture/bin/ioreg" "$dir/repro-native.sh"
export PATH="$fixture/bin:/usr/bin:/bin:/usr/sbin:/sbin"

logs="$fixture/log directory"
valid="$logs/valid.log"
printf '\033[32mINFO\033[0m metal frame summary frame=1 fps=18.00 frame_ms=55.6 gpu_ms=11.2\n' >"$valid"
printf 'INFO metal frame summary frame=2 fps=32.00 frame_ms=31.3 gpu_ms=15.0\n' >>"$valid"
: >"$logs/empty.log"
printf ' \t\n\n' >"$logs/blank.log"
echo 'could not start launcher' >"$logs/startup.log"
echo 'metal frame summary fps=.. frame_ms=10 gpu_ms=10' >"$logs/malformed.log"
mkdir "$logs/unreadable.log"
export MOCK_LOG="$valid"

expected='valid.log: n=2 min=18.0 p5=18.0 p10=18.0 med=25.0 mean=25.0 >=20:50% >=25:50% >=30:50%'
failures=0
check() {
    local label="$1" status="$2" actual=0
    shift 2
    "$@" >"$fixture/out" 2>"$fixture/err" || actual=$?
    if [ "$actual" = "$status" ] || { [ "$status" = nonzero ] && [ "$actual" -ne 0 ]; }; then
        printf 'ok - %s (exit %s)\n' "$label" "$actual"
    else
        printf 'FAIL - %s (expected %s, got %s)\n' "$label" "$status" "$actual" >&2
        failures=$((failures + 1))
    fi
}
require() {
    local label="$1"
    shift
    if ! "$@"; then
        printf 'FAIL - %s\n' "$label" >&2
        failures=$((failures + 1))
    fi
}

score="$dir/score-bench.sh"
for log in missing empty blank startup malformed unreadable; do
    check "$log log" nonzero "$score" "$logs/$log.log"
done
check 'valid log with DETAIL' 0 env DETAIL=1 "$score" "$valid"
require 'score and DETAIL output' diff -u "$fixture/out" - <<EOF
$expected
5 s  18.00 fps  frame 55.6 ms  gpu 11.2 ms
10 s  32.00 fps  frame 31.3 ms  gpu 15.0 ms
EOF
check 'mixed logs keep scoring after errors' nonzero "$score" "$valid" "$logs/missing.log" "$logs/empty.log" "$valid"
require 'both valid logs were scored' diff -u <(printf '%s\n' "$expected" "$expected") <(grep -F 'valid.log: n=' "$fixture/out")

for kind in error partial early-term; do
    status=7
    [ "$kind" != early-term ] || status=143
    start=$SECONDS
    check "launcher $kind" "$status" env MOCK_RUN="$kind" "$dir/bench-native.sh" mock.exe "$kind" 4
    require "$kind returns before the deadline" test "$((SECONDS - start))" -lt 4
    require "$kind reports status" grep -q "exit $status" "$fixture/err"
    require "$kind retains log" test -s "$fixture/bench-logs/$kind.log"
    require "$kind skips scoring" test ! -s "$fixture/out"
done

unrelated() { exec /bin/sleep 30; }
unrelated &
check 'timed TERM' 0 env MOCK_RUN=timed "$dir/bench-native.sh" mock.exe timed 1
require 'timed run scores frames' grep -q '^timed.log: n=2 ' "$fixture/out"
require 'timed run stops descendant' grep -q '^descendant-stopped$' "$fixture/bench-logs/timed.log"
require 'unrelated job is still running' kill -0 %unrelated
check 'timed TERM without frames' nonzero env MOCK_RUN=timed-empty "$dir/bench-native.sh" mock.exe timed-empty 1
require 'timed score failure retains log' grep -q '^descendant-stopped$' "$fixture/bench-logs/timed-empty.log"
check 'launcher exits 7 during timed shutdown' 7 env MOCK_RUN=timed-error "$dir/bench-native.sh" mock.exe timed-error 1
require 'timed shutdown error skips scoring' test ! -s "$fixture/out"

printf '%s failing assertions\n' "$failures"
test "$failures" -eq 0
