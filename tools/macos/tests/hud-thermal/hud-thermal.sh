#!/bin/sh
# Verifies HEAT 0-4 glyph encoding, thermal pressure helper, Row 1 width budget,
# and live Metal shader compilation of PRESENT_SOURCE in tools/metal/bridge/layer-hud.h.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
HUD="$ROOT/tools/metal/bridge/layer-hud.h"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hud-thermal-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# Extract PRESENT_SOURCE, hud_char_code, hud_thermal_name, and hud_read_thermal_level
# directly from tools/metal/bridge/layer-hud.h so the test exercises the real source.
python3 "$here/extract-hud.py" "$HUD" "$TMP/hud_extract.h"

cat "$here/test_hud.m" > "$TMP/test_hud.m"

clang -fobjc-arc -Wall -Wextra -Werror -I"$TMP" "$TMP/test_hud.m" -framework Foundation -framework Metal -o "$TMP/test_hud"
"$TMP/test_hud"
