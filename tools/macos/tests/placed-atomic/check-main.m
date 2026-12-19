int main(void)
{
    @autoreleasepool {
        device = (id)[Probe new];
        const MTLTextureUsage base = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        const MTLTextureUsage atomic = 0x20;
        const MTLPixelFormat formats[] = { MTLPixelFormatR32Uint, MTLPixelFormatR32Sint,
            MTLPixelFormatRG32Uint, MTLPixelFormatRG32Sint, MTLPixelFormatRGBA8Unorm };
        for (family = 1007; family <= 1009; family++)
        for (int i = 0; i < 5; i++)
        for (int samples = 1; samples <= 2; samples++)
        for (int requested = 0; requested <= 1; requested++) {
            struct placed_args a = {
                .type = samples == 1 ? MTLTextureType2D : MTLTextureType2DMultisample,
                .format = formats[i], .width = 16, .height = 16, .samples = samples,
                .usage = base | (requested ? atomic : 0),
            };
            seen = 0;
            placed(&a);
            assert(a.ok);
            int allow = 0;
            if (@available(macOS 14.0, *))
                allow = requested && samples == 1 && (i < 2 || (i < 4 && family >= 1009));
            assert(seen == (base | (allow ? atomic : 0)));
        }
    }
}
