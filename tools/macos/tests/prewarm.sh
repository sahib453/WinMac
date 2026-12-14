#!/bin/bash
# Exercise the progress stream and failure propagation without Wine or game files.
set -eu
cd "$(dirname "$0")/../../.."
mkdir -p target
tmp=$(mktemp -d "$PWD/target/test-prewarm.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/tools/macos" "$tmp/target"
cp tools/macos/prewarm-metal.sh "$tmp/tools/macos/"
cd "$tmp"
export WINMAC_PREWARM_WINDOW=0
cat > fake-wine <<'RUN'
#!/bin/bash
set -eu
[[ $WINMAC_PREWARM == auto && $# == 6 && $* == 'app translate --cache --jobs 4 Test Pack' ]]
case "$RESULT" in
    cold|cached)
        n=0
        if [[ $RESULT == cold ]]; then n=2; fi
        for done in 2 4; do
            echo "test: $done of 10 containers (20%), 2 s; all files so far: 2 cached, $n translated, 0 refused"
        done
        echo 'containers   10 in 2.3 s: 8 already cached, 2 translated, 0 refused' ;;
    fresh) echo 'containers   10 in 1.3 s: 0 already cached, 9 translated, 1 refused' ;;
    ready) echo 'Shader pack scan skipped (previously processed). Metal pipelines are built during play.' ;;
    empty) echo 'containers   10 in 1.3 s: 0 already cached, 0 translated, 10 refused' ;;
esac
exit "$STATUS"
RUN
chmod +x fake-wine
run() { WINMAC_PREWARM=auto bash tools/macos/prewarm-metal.sh ./fake-wine app "Test Pack" 4; }
RESULT=fresh STATUS=0 run
RESULT=ready STATUS=0 run
grep -q '^WINMAC_END 0' target/prewarm.*
if RESULT=empty STATUS=0 run; then exit 1; fi
if RESULT=fresh STATUS=7 run; then exit 1; else [[ $? == 7 ]]; fi
grep -q '^WINMAC_END 7' target/prewarm.*

# A cache hit or a scan with no translations should never trigger a popup.
cat > target/prewarm-window <<'WINDOW'
#!/bin/bash
echo "$RESULT" >> target/shown
WINDOW
chmod +x target/prewarm-window
export WINMAC_PREWARM_WINDOW=1
RESULT=ready STATUS=0 run
RESULT=cached STATUS=0 run
RESULT=cold STATUS=0 run
for i in {1..30}; do
    [[ -s target/shown ]] && break
    sleep 0.1
done
[[ $(cat target/shown) == cold ]]

# The query is always made by the Windows application. Only a cold or
# forced scan may build the native helper. Any failure retries in Wine.
export WINMAC_PREWARM_WINDOW=0 WINMAC_PREWARM_NATIVE=1 WINMAC_GPU=metal
export PATH="$tmp:$PATH"
mkdir -p "with spaces/release"
cat > plan-wine <<'RUN'
#!/bin/bash
set -eu
[[ $WINMAC_PREWARM == auto && $3 == --cache && $5 == 4 && $6 == "Z:/Test Pack" ]] || exit 1
if [[ ${WINMAC_PREWARM_QUERY:-} == 1 ]]; then
    echo query >> target/order
    case "$CASE" in
        ready) echo 'Shader pack scan skipped (previously processed).' ;;
        broken) exit 2 ;;
        *) printf 'WINMAC_WARMUP key C:\\Cache Dir\\warm-test.done\r\n' ;;
    esac
else
    echo wine >> target/order
    echo 'containers   10 in 2.3 s: 8 already cached, 2 translated, 0 refused'
    if [[ $CASE == both ]]; then exit 6; fi
fi
RUN
cat > cargo <<'RUN'
#!/bin/bash
set -eu
echo build >> target/order
[[ $* == 'build --quiet --release -p winmac --target-dir with spaces' ]] || exit 1
[[ $CASE != build-error ]] || exit 1
RUN
cat > "with spaces/release/winmac" <<'RUN'
#!/bin/bash
set -eu
echo native >> target/order
[[ $WINMAC_PREWARM_PLAN == 'key C:\Cache Dir\warm-test.done' && $* == 'translate --cache --jobs 4 Z:/Test Pack' ]] || exit 1
[[ $CASE == fresh ]] || exit 1
echo 'containers   10 in 1.3 s: 0 already cached, 9 translated, 1 refused'
RUN
chmod +x plan-wine cargo "with spaces/release/winmac"
check_plan() {
    export CASE=$1
    : > target/order
    local status=0
    bash tools/macos/prewarm-metal.sh ./plan-wine "with spaces/x86_64-pc-windows-gnullvm/release/winmac.exe" "Z:/Test Pack" 4 || status=$?
    [[ $(paste -sd, target/order) == "$2" && $status == "$3" ]] || exit 1
}
check_plan ready query 0
check_plan fresh query,build,native 0
check_plan broken query,wine 0
check_plan build-error query,build,wine 0
check_plan stale query,build,native,wine 0
check_plan both query,build,native,wine 6
WINMAC_SHADER_REPLACE_DIR=custom check_plan fresh wine 0
WINMAC_GPU=d3d12 check_plan fresh wine 0
