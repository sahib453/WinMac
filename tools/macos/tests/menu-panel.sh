#!/bin/sh
# Check the settings menu's panel as the bridge sets it (menu_draw, entry 18 op 3): a described menu is drawn inside the
# drawable with its backdrop in the middle and clear corners, and a description it cannot read draws nothing.
# WINMAC_MENU_PNG=<file> also writes the 1920x1080 picture there.
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/../../.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/winmac-menu-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
{
    printf '#import <AppKit/AppKit.h>\n#import <CoreText/CoreText.h>\n#import <ImageIO/ImageIO.h>\n'
    sed -n '/^\/\/ The settings menu.s panel (entry 18, op 3)/,/^\/\/ When frame generation presented/p' \
        "$root/tools/macos/metal-bridge.sh" | sed '$d'
    cat <<'C'
static uint8_t buf[8192];
static size_t at;
static void u8(unsigned v) { buf[at++] = (uint8_t)v; }
static void u16(unsigned v) { u8(v & 255); u8(v >> 8); }
static void row(unsigned band, unsigned spans) { u8(band); u8(spans); }
static void span(unsigned column, unsigned r, unsigned g, unsigned b, unsigned flags, const char *text)
{
    u16(column); u8(r); u8(g); u8(b); u8(flags); u16((unsigned)strlen(text));
    memcpy(buf + at, text, strlen(text));
    at += strlen(text);
}

static int alpha(const uint8_t *px, uint32_t w, uint32_t x, uint32_t y) { return px[((size_t)y * w + x) * 4 + 3]; }

int main(void)
{
    u8('P'); u8(1); u16(76); u16(9);
    row(1, 4);
    span(1, 238, 241, 246, 1, "Settings");
    span(48, 146, 210, 255, 2, "Picture");
    span(58, 128, 138, 152, 0, "Controls");
    span(68, 128, 138, 152, 0, "Keys (defaults)");
    row(0, 2);
    span(1, 128, 138, 152, 0, "The native Metal backend's picture; changes take effect at once.");
    span(66, 128, 138, 152, 0, "2/9");
    row(3, 0);
    row(0, 3);
    span(2, 214, 220, 230, 0, "Frame-rate counter");
    span(34, 146, 210, 255, 0, "on");
    span(60, 132, 204, 148, 0, "now");
    row(2, 3);
    span(2, 238, 241, 246, 1, "Present filter");
    span(34, 146, 210, 255, 0, "< linear >");
    span(60, 132, 204, 148, 0, "now");
    row(0, 0);
    row(3, 0);
    row(0, 1);
    span(1, 214, 220, 230, 0, "How the picture is scaled to the window: nearest, linear or MetalFX spatial.");
    row(0, 1);
    span(1, 128, 138, 152, 0, "Up/Down move   Left/Right page   A/Enter change   B/Esc close   F10 hide");
    size_t len = at;
    uint32_t w = 0, h = 0;
    uint8_t *px = menu_draw(buf, len, 1920, 1080, &w, &h);
    if (!px) return 1;
    if (w > 1920 || h > 1080 || w < 600 || h < 200) return 2;
    if (alpha(px, w, w / 2, h / 2) < 180 || alpha(px, w, 0, 0) != 0 || alpha(px, w, w - 1, h - 1) != 0) return 3;
    const char *png = getenv("WINMAC_MENU_PNG");
    if (png && *png) {
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(px, w, h, 8, (size_t)w * 4, cs,
                                                 kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
        CGImageRef image = CGBitmapContextCreateImage(ctx);
        CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)png, (CFIndex)strlen(png), false);
        CGImageDestinationRef out = CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, NULL);
        CGImageDestinationAddImage(out, image, NULL);
        if (!CGImageDestinationFinalize(out)) return 4;
        CFRelease(out); CFRelease(url); CGImageRelease(image); CGContextRelease(ctx); CGColorSpaceRelease(cs);
    }
    free(px);
    /* A small drawable: the panel shrinks to fit inside it. */
    px = menu_draw(buf, len, 800, 450, &w, &h);
    if (!px || w > 800 || h > 450) return 5;
    free(px);
    /* What cannot be read draws nothing: cut short, a byte too many, another version, a band past the last. */
    if (menu_draw(buf, len - 1, 1920, 1080, &w, &h)) return 6;
    if (menu_draw(buf, len + 1, 1920, 1080, &w, &h)) return 7;
    buf[1] = 2;
    if (menu_draw(buf, len, 1920, 1080, &w, &h)) return 8;
    buf[1] = 1;
    buf[6] = 4;
    if (menu_draw(buf, len, 1920, 1080, &w, &h)) return 9;
    return 0;
}
C
} > "$tmp/menu.m"
"${CC:-cc}" -fobjc-arc -Wall -Wextra -Werror "$tmp/menu.m" -o "$tmp/menu" \
    -framework AppKit -framework CoreText -framework CoreGraphics -framework ImageIO
"$tmp/menu"
echo 'menu-panel: ok'
