// The ambient estimate (WINMAC_AMBIENT=estimate).
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// Compute kernels for WINMAC_AMBIENT=estimate (MSL port of ambient_estimate_set.rs::SOURCE).
#include "ambient-source.h"

static id<MTLComputePipelineState> ambient_pipeline(u64 pass)
{
    static id<MTLComputePipelineState> made[8];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ambient_cells = [device newBufferWithLength:(2 * 2304 + 2 + 2 * 144) * 16 options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
        ambient_points = [device newBufferWithLength:160 * 90 * 48 options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
        if (ambient_cells) { memset(ambient_cells.contents, 0, ambient_cells.length); make_resident(ambient_cells); }
        if (ambient_points) { memset(ambient_points.contents, 0, ambient_points.length); make_resident(ambient_points); }
        NSError *e = nil;
        // Safe math: the kernels' NaN checks (sane, clamp) must survive, or one NaN
        // from the title's images stays in the running mean and lights nothing.
        MTLCompileOptions *co = [MTLCompileOptions new];
        co.mathMode = MTLMathModeSafe;
        const char *recip = getenv("WINMAC_METAL_AMBIENT_RECIP");
        const char *shade = getenv("WINMAC_METAL_AMBIENT_SHADE");
        BOOL useRecip = recip && !strcmp(recip, "1");
        BOOL useShade = shade && !strcmp(shade, "1");
        const char *unroll = getenv("WINMAC_METAL_AMBIENT_UNROLL");
        BOOL useUnroll = unroll && !strcmp(unroll, "1");
        const char *ao = getenv("WINMAC_METAL_AMBIENT_UNROLL_AO");
        ambient_unroll_ao = ao && !strcmp(ao, "1");
        co.preprocessorMacros = @{@"AMBIENT_RECIP": @(useRecip ? 1 : 0), @"AMBIENT_SHADE": @(useShade ? 1 : 0),
                                  @"AMBIENT_UNROLL_AO": @(ambient_unroll_ao),
                                  @"AMBIENT_UNROLL": @(useUnroll ? 1 : 0)};
        if (useUnroll)
            fprintf(stderr, "winmac_metal: ambient gather unroll count 6 (WINMAC_METAL_AMBIENT_UNROLL=1)\n");
        if (useShade)
            fprintf(stderr, "winmac_metal: ambient shading uses reciprocals (WINMAC_METAL_AMBIENT_SHADE=1)\n");
        if (useRecip) {
            fprintf(stderr, "winmac_metal: ambient gather uses reciprocals (WINMAC_METAL_AMBIENT_RECIP=1)\n");
        }
        id<MTLLibrary> l = [device newLibraryWithSource:[NSString stringWithUTF8String:AMBIENT_SOURCE] options:co error:&e];
        if (!l) fprintf(stderr, "winmac_metal: ambient library failed: %s\n", e.localizedDescription.UTF8String ?: "?");
        static NSString *names[8] = {@"ambient_keep", @"ambient_mean", @"ambient_place", @"ambient_gather", @"ambient_raise", @"ambient_air", @"ambient_hold", @"ambient_hold_f"};
        for (int i = 0; i < 8; i++) {
            id<MTLFunction> f = [l newFunctionWithName:names[i]];
            made[i] = f ? [device newComputePipelineStateWithFunction:f error:&e] : nil;
            if (!made[i]) fprintf(stderr, "winmac_metal: ambient[%d] failed: %s\n", i, e.localizedDescription.UTF8String ?: "?");
        }
        const char *large = getenv("WINMAC_METAL_AMBIENT_LARGE_GROUPS");
        if (large && !strcmp(large, "1") && made[4]) {
            ambient_large_groups = made[4].maxTotalThreadsPerThreadgroup >= 1024;
            fprintf(stderr, "winmac_metal: ambient shading groups %s (pipeline limit %lu)\n",
                    ambient_large_groups ? "32x32" : "8x8", (unsigned long)made[4].maxTotalThreadsPerThreadgroup);
        }
        const char *reuse = getenv("WINMAC_METAL_AMBIENT_DEPTH_CACHE");
        if (reuse && !strcmp(reuse, "1") && made[3] && made[4]) {
            NSMutableDictionary *macros = [co.preprocessorMacros mutableCopy];
            macros[@"AMBIENT_DEPTH_CACHE"] = @1;
            const char *occlusion = getenv("WINMAC_METAL_AMBIENT_OCCLUSION_UNROLL");
            BOOL unrollOcclusion = occlusion ? !strcmp(occlusion, "1") : [device.name isEqualToString:@"Apple M2 Pro"];
            macros[@"AMBIENT_OCCLUSION_UNROLL"] = @(useShade && unrollOcclusion && !ambient_unroll_ao);
            co.preprocessorMacros = macros;
            id<MTLLibrary> cached = [device newLibraryWithSource:[NSString stringWithUTF8String:AMBIENT_SOURCE] options:co error:&e];
            id<MTLFunction> gather = [cached newFunctionWithName:names[3]];
            id<MTLFunction> raise = [cached newFunctionWithName:names[4]];
            if (gather && raise) {
                cached_gather = [device newComputePipelineStateWithFunction:gather error:&e];
                cached_raise = [device newComputePipelineStateWithFunction:raise error:&e];
                const char *wide = getenv("WINMAC_METAL_AMBIENT_CACHED_GROUPS");
                if (cached_raise && wide && !strcmp(wide, "1")) {
                    MTLSize limit = device.maxThreadsPerThreadgroup;
                    BOOL supported = limit.width >= 16 && limit.height >= 48 && cached_raise.maxTotalThreadsPerThreadgroup >= 768;
                    cached_raise_threads = supported ? MTLSizeMake(16, 48, 1) : MTLSizeMake(8, 8, 1);
                }
                if (cached_gather && cached_raise &&
                    (cached_raise_threads.width || !ambient_large_groups || cached_raise.maxTotalThreadsPerThreadgroup >= 1024)) {
                    ambient_depth = [device newBufferWithLength:160 * 90 * sizeof(float) options:MTLResourceStorageModePrivate];
                    if (ambient_depth) make_resident(ambient_depth);
                }
            }
            if (!ambient_depth)
                fprintf(stderr, "winmac_metal: ambient depth cache unavailable, using original pipelines\n");
        }
    });
    return pass < 8 ? made[pass] : nil;
}
