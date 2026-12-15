#!/bin/sh
# Check the frame-rate counter's corner placement using the bridge's own fps_hud_place().
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/../../.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/winmac-hud-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
{
    printf '#include <math.h>\n#include <stdatomic.h>\n#include <stdlib.h>\n'
    sed -n '/^static int fps_hud_corner(void)/,/^\/\/ The counter.s label: /p' "$root/tools/macos/metal-bridge.sh" | sed '$d'
    cat <<'C'
/* argv: expected rect x, rect y, text x, text y for a 960x540 drawable and a
   100x40 label with an 8 px margin (gradient 226.8x115.2). */
int main(int argc, char **argv)
{
    if (argc != 5) return 2;
    float rect[4], text[2];
    fps_hud_place(rect, text, 960, 540, 100, 40, 8);
    if (fabsf(rect[2] - 226.8f) > 0.01f || fabsf(rect[3] - 115.2f) > 0.01f) return 3;
    if (lroundf(rect[0]) != atol(argv[1]) || lroundf(rect[1]) != atol(argv[2])) return 1;
    if (lroundf(text[0]) != atol(argv[3]) || lroundf(text[1]) != atol(argv[4])) return 1;
    /* A drawable smaller than the gradient: the quad fills it from 0. */
    fps_hud_place(rect, text, 120, 60, 100, 40, 8);
    return rect[0] != 0.0f || rect[1] != 0.0f || rect[2] != 120.0f || rect[3] != 60.0f;
}
C
} > "$tmp/hud.c"
"${CC:-cc}" -std=c11 -Wall -Wextra -Werror "$tmp/hud.c" -o "$tmp/hud"
env -u WINMAC_FPS_HUD_CORNER "$tmp/hud" 0 0 8 8
WINMAC_FPS_HUD_CORNER=tl "$tmp/hud" 0 0 8 8
WINMAC_FPS_HUD_CORNER=tr "$tmp/hud" 733 0 119 8
WINMAC_FPS_HUD_CORNER=bl "$tmp/hud" 0 425 8 67
WINMAC_FPS_HUD_CORNER=br "$tmp/hud" 733 425 119 67
echo 'fps-hud-corner: ok'
