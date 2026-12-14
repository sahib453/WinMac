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
[[ $WINMAC_OFFLINE_PIPELINES == 1 && $* == 'app translate --cache --pipelines --jobs 4 Test Pack' ]]
echo 'containers   10 in 1.3 s: 9 already cached, 0 translated, 1 refused'
echo "Metal pipelines: 10 of 10 resolved, 0 skipped, 10 archive hits, 0 added, 0 write failures, saved=$SAVED"
exit "$STATUS"
RUN
chmod +x fake-wine
run() { bash tools/macos/prewarm-metal.sh ./fake-wine app "Test Pack" 4; }
SAVED=1 STATUS=0 run
grep -q '^WINMAC_END 0' target/prewarm.*
if SAVED=0 STATUS=0 run; then exit 1; fi
if SAVED=1 STATUS=7 run; then exit 1; else [[ $? == 7 ]]; fi
grep -q '^WINMAC_END 7' target/prewarm.*
