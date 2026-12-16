#!/bin/sh
# Exercise the exact pass recognizer without a device or title files.
set -eu
cd "$(dirname "$0")/../../.."
tmp=$(mktemp -d)
trap 'rm -f "$tmp/test"; rmdir "$tmp"' EXIT
{
    # The bridge compiler pre-includes this generated header.
    sed -n "/^cat > .*winmac-family.h.*'HEADER'$/,/^HEADER$/ {/^cat >/d; /^HEADER$/!p; }" tools/macos/metal-bridge.sh
    sed -n '/^#import <AppKit\/AppKit.h>/,/^OBJC$/ { /^OBJC$/!p; }' tools/macos/metal-bridge.sh
    cat <<'TEST'
#include <assert.h>
#define OP(kind, words) ((u64)(kind) | ((u64)(words) << 16))
int main(void)
{
    assert(!fg_project_requested(NULL, 1008));
    assert(!fg_project_requested("0", 1008));
    assert(!fg_project_requested("1", 1009));
    assert(fg_project_requested("1", 1008));
    assert(fg_project_requested("1", 1010));
    assert(fg_project_grid(1008, 736, 416, 1280, 720));
    assert(fg_project_grid(1008, 853, 480, 1280, 720));
    assert(!fg_project_grid(1008, 854, 480, 1280, 720));
    assert(!fg_project_grid(1008, 736, 416, 1280, 721));
    assert(!fg_project_grid(1008, 1280, 720, 1920, 1080));
    assert(!fg_project_grid(1010, 736, 416, 1280, 720));
    assert(fg_project_grid(1010, 1120, 624, 1920, 1080));
    assert(fg_project_grid(1010, 1280, 720, 1920, 1080));
    assert(fg_project_grid(1010, 1280, 720, 2560, 1440));

    struct graphics_args g = {
        .kind = 1, .samples = 1, .fragment = 1,
        .colors = {MTLPixelFormatRGBA8Unorm}, .blend = {0x78284143}
    };
    assert(fg_composite_blend(&g));
    g.depth = MTLPixelFormatDepth32Float;
    assert(!fg_composite_blend(&g));
    g.depth = 0;
    g.blend[0] ^= 1;
    assert(!fg_composite_blend(&g));

    u64 pass[52] = {1};
    u64 stream[] = {
        OP(K_RENDER_PIPELINE, 3), 9, 0,
        OP(K_DRAW, 6), MTLPrimitiveTypeTriangle, 0, 6, 1, 0,
        OP(K_END_PASS, 1), OP(K_BARRIER, 1)
    };
    assert(fg_composite_pipeline(pass, stream, 0, 11) == 9);
    for (unsigned i = 0; i < 10; ++i) assert(!fg_composite_pipeline(pass, stream, 0, i));
    // Mip, actions, second target, depth, stencil, multisampling, layers.
    unsigned fields[] = {1, 2, 5, 40, 44, 50, 51};
    for (unsigned j = 0; j < sizeof fields / sizeof *fields; ++j) {
        unsigned i = fields[j];
        pass[i] = 2;
        assert(!fg_composite_pipeline(pass, stream, 0, 11));
        pass[i] = 0;
    }
    stream[10] = OP(K_DISPATCH, 12);
    assert(!fg_composite_pipeline(pass, stream, 0, 11));
    u64 later[17] = {OP(K_BARRIER, 1), OP(K_COPY_TEXTURE, 16)};
    assert(!fg_read_only_tail(later, 0, 17));
    stream[6] = 3;
    assert(!fg_composite_pipeline(pass, stream, 0, 10));
    stream[6] = 6;
    stream[3] = OP(K_DRAW_INDEXED, 6);
    assert(!fg_composite_pipeline(pass, stream, 0, 10));
    stream[3] = OP(K_DRAW, 0);
    assert(!fg_composite_pipeline(pass, stream, 0, 10));
    u64 twice[] = {OP(K_RENDER_PIPELINE, 3), 9, 0, OP(K_DRAW, 6), 3, 0, 6, 1, 0,
                   OP(K_DRAW, 6), 3, 0, 6, 1, 0, OP(K_END_PASS, 1)};
    assert(!fg_composite_pipeline(pass, twice, 0, 16));
    return 0;
}
TEST
} | /usr/bin/clang -mmacosx-version-min=15.0 -fobjc-arc -iquote tools/metal/frame-replay -iquote tools/metal/bridge -x objective-c - \
    -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -o "$tmp/test"
"$tmp/test"
echo "Frame projection pass checks passed"
