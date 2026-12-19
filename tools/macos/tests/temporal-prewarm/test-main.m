#include <assert.h>
int main(void)
{
    @autoreleasepool {
        struct mfx_temporal_key key;
        assert(!mfx_hint(NULL, &key));
        assert(!mfx_hint("0", &key));
        assert(!mfx_hint("0x720,1920x1080", &key));
        assert(!mfx_hint("1280x720,1920x1080!", &key));
        assert(!mfx_hint("1280x720,640x480", &key));
        assert(!mfx_hint("1280x720,9999x9999", &key));
        assert(mfx_hint("853x480,1280x720", &key));
        assert(key.in_w == 853 && key.in_h == 480 && key.out_w == 1280 && key.out_h == 720);
        assert(!mfx_take_prewarmed(key));
        id<MTLFXTemporalScaler> standin = (id)[NSObject new];
        prewarm_key = key;
        prewarmed = standin;
        struct mfx_temporal_key changed = key;
        changed.cfg_flags = 1;
        assert(!mfx_take_prewarmed(changed));
        assert(!prewarmed);
        prewarmed = standin;
        changed = key;
        changed.in_w++;
        assert(!mfx_take_prewarmed(changed));
        prewarmed = standin;
        assert(mfx_take_prewarmed(key) == standin);
        assert(!mfx_take_prewarmed(key));
    }
    return 0;
}
