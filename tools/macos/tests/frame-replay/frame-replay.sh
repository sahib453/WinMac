#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$(dirname "$0")/../../../.." && pwd)
tool="$root/tools/macos/replay/frame-replay.sh"
work=$(mktemp -d "${TMPDIR:-/tmp}/winmac-frame.XXXXXX")
trap 'rm -rf "$work"' EXIT
cd "$work"
"$tool" single single.wmf1
"$tool" replay single.wmf1 2
"$tool" fixture pair.wmf1
"$tool" inspect pair.wmf1
"$tool" replay pair.wmf1 3 images
test -s images/real.png
test -s images/guard.png
if cmp -s images/real.png images/guard.png; then exit 1; fi
python3 "$here/corrupt-frames.py"
status=0
"$tool" replay changed.wmf1 1 > result || status=$?
test "$status" = 2
grep 'real .*changed_pixels=1 max_delta=1' result
if "$tool" inspect bad.wmf1; then exit 1; fi
if "$tool" fixture single.wmf1; then exit 1; fi
if "$tool" replay pair.wmf1 0; then exit 1; fi
if "$tool" replay single.wmf1 1 images; then exit 1; fi
"$tool" replay single.wmf1 1
for mode in lighting reflection motion depth-motion; do
    "$tool" "$mode" "$mode.wmf2"
    "$tool" inspect "$mode.wmf2"
    "$tool" replay "$mode.wmf2" 3 "$mode"
done
"$tool" compare lighting.wmf2 4 comparison
"$tool" profile lighting.wmf2 3 profile
WINMAC_REPLAY_WIDE_RAISE=1 "$tool" lighting wide.wmf2
"$tool" compare-raise lighting.wmf2 4 raise
"$tool" profile-raise wide.wmf2 4 raiseProfile
"$tool" replay wide.wmf2 2 wide
python3 "$here/check-replays.py"
for invalid in constants dispatch length; do
    if "$tool" inspect "$invalid.wmf2"; then exit 1; fi
done
if "$tool" compare motion.wmf2 1; then exit 1; fi
if "$tool" lighting lighting.wmf2; then exit 1; fi
status=0
"$tool" replay reference.wmf2 2 > result || status=$?
test "$status" = 2
grep 'light changed=1/386048' result
"$tool" matmul matrix.wmf2
"$tool" inspect matrix.wmf2
"$tool" compare-matmul matrix.wmf2 5 matrices
python3 "$here/check-matmul.py"
if "$tool" inspect unsafe-layout.wmf2; then exit 1; fi
if "$tool" compare-matmul lighting.wmf2 1; then exit 1; fi
status=0
"$tool" replay wrong.wmf2 1 > result || status=$?
test "$status" = 2
grep 'changed=1/221184' result
"$tool" matmul-layout aligned.wmf2 72 264 120
if "$tool" matmul-layout bad.wmf2 64 258 64; then exit 1; fi
if "$tool" matmul-layout aligned.wmf2; then exit 1; fi
"$tool" replay aligned.wmf2 3
python3 "$here/matmul-fixtures.py"
if "$tool" inspect bad-segment.wmf2; then exit 1; fi
if "$tool" inspect short.wmf2; then exit 1; fi
"$tool" compare-matmul exact.wmf2 3 exact
status=0
"$tool" compare-matmul aligned.wmf2 3 aligned || status=$?
python3 "$here/check-aligned.py" "$status"
if "$tool" compare-dxil aligned.wmf2 exact.wmf2 1; then exit 1; fi
if [ -n "${WINMAC_TEST_MATMUL_CACHE:-}" ]; then
    "$tool" compare-dxil "$WINMAC_TEST_MATMUL_CACHE" exact.wmf2 3 converted
    "$tool" matmul-wide matrix-wide.wmf2 128 768 128
    status=0
    "$tool" compare-dxil "$WINMAC_TEST_MATMUL_CACHE" matrix-wide.wmf2 3 matrix-wide || status=$?
    python3 "$here/check-dxil.py" "$status"
    "$tool" matmul-wide native.wmf2 64 1536 128
    "$tool" compare-mixed "$WINMAC_TEST_MATMUL_CACHE" native.wmf2 3 native
    WINMAC_REPLAY_TEST_STRIDE=1 "$tool" compare-mixed "$WINMAC_TEST_MATMUL_CACHE" native.wmf2 3 stride
    "$tool" compare-mixed "$WINMAC_TEST_MATMUL_CACHE" exact.wmf2 3 grid
    python3 "$here/check-mixed.py"
fi
"$tool" shadow blur.wmf2 4
"$tool" inspect blur.wmf2
if "$tool" shadow blur.wmf2 3; then exit 1; fi
if "$tool" shadow invalid-radius.wmf2 nan; then exit 1; fi
if "$tool" shadow invalid-size.wmf2 4 300; then exit 1; fi
if "$tool" replay blur.wmf2 1; then exit 1; fi
if [ -n "${WINMAC_TEST_SHADOW_CACHE:-}" ]; then
    horizontal=$(find "$WINMAC_TEST_SHADOW_CACHE/f0" -name '79bd82084a62*' -type f -print -quit)
    vertical=$(find "$WINMAC_TEST_SHADOW_CACHE/d3" -name '60034eea1ab4*' -type f -print -quit)
    if "$tool" compare-shadow "$vertical" horizontal blur.wmf2 1; then exit 1; fi
    "$tool" shadow fractional.wmf2 2.5
    "$tool" shadow fallback.wmf2 3.25
    "$tool" compare-shadow "$horizontal" horizontal blur.wmf2 3 along
    "$tool" compare-shadow "$vertical" vertical blur.wmf2 3 across
    "$tool" compare-shadow "$horizontal" horizontal fractional.wmf2 3 fractional
    "$tool" compare-shadow "$vertical" vertical fallback.wmf2 3 restored
    "$tool" shadow source512.wmf2 4 512
    "$tool" inspect source512.wmf2 | grep -q '512x512'
    "$tool" compare-shadow "$vertical" vertical source512.wmf2 3 source512 | grep -q 'native=3 fallback=0 changed=0/'
    python3 "$here/check-shadow.py"
fi
"$tool" masks center.wmf2 center
"$tool" masks edge.wmf2 edge
"$tool" masks empty-mask.wmf2 empty
"$tool" masks all-mask.wmf2 full
"$tool" inspect center.wmf2
if "$tool" masks center.wmf2 corner; then exit 1; fi
if "$tool" masks invalid.wmf2 invalid; then exit 1; fi
if "$tool" replay center.wmf2 1; then exit 1; fi
python3 "$here/short-mask.py"
if "$tool" inspect short-mask.wmf2; then exit 1; fi
if [ -n "${WINMAC_TEST_MASK_CACHE:-}" ]; then
    hair=$(find "$WINMAC_TEST_MASK_CACHE/97" -name 'cc8861c77b19*' -type f -print -quit)
    nohair=$(find "$WINMAC_TEST_MASK_CACHE/26" -name 'e7d5e671c11e*' -type f -print -quit)
    if "$tool" compare-masks "$hair" nohair center.wmf2 1; then exit 1; fi
    "$tool" compare-masks "$hair" hair center.wmf2 70 mask-center
    "$tool" compare-masks "$hair" hair edge.wmf2 70 mask-edge
    "$tool" compare-masks "$hair" hair empty-mask.wmf2 4 mask-empty
    "$tool" compare-masks "$nohair" nohair all-mask.wmf2 4 mask-full
    "$tool" compare-masks "$nohair" nohair center.wmf2 70 mask-inverse
    if "$tool" compare-exchange "$nohair" center.wmf2 1; then exit 1; fi
    "$tool" compare-exchange "$hair" center.wmf2 4 exchange-center
    "$tool" compare-exchange "$hair" all-mask.wmf2 4 exchange-full
    if "$tool" compare-ballot "$nohair" center.wmf2 1; then exit 1; fi
    "$tool" compare-ballot "$hair" all-mask.wmf2 4 ballot-full
    python3 "$here/check-masks.py"
fi
echo 'Frame replay checks passed'
