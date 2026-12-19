// The upscales the FidelityFX stand-in records: bilinear, and MetalFX's temporal and spatial scalers with their prewarming.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// The upscales the FidelityFX stand-in records
// (`WINMAC_FIDELITYFX_METALFX`): a bilinear compute upscale, and Apple's MetalFX temporal and spatial scalers with a
// pass that copies, sharpens and packs their output into the title's target.
static id<MTLComputePipelineState> spatial_upscale_pipeline(int dst_rgb9e5)
{
    static id<MTLComputePipelineState> pipelines[2];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *source = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "static inline uint pack_rgb9e5(float3 v) {"
            "float3 c = clamp(select(float3(0.0f), v, isfinite(v)), float3(0.0f), float3(65408.0f));"
            "float max_c = max(c.r, max(c.g, c.b));"
            "int exp_shared = max(-16, (max_c > 0.0f) ? int(floor(log2(max_c))) : -16) + 16;"
            "float denom = exp2(float(exp_shared - 24));"
            "int max_m = int(floor(max_c / denom + 0.5f));"
            "if (max_m == 512) { denom *= 2.0f; exp_shared += 1; }"
            "uint r = min(511u, uint(floor(c.r / denom + 0.5f)));"
            "uint g = min(511u, uint(floor(c.g / denom + 0.5f)));"
            "uint b = min(511u, uint(floor(c.b / denom + 0.5f)));"
            "return r | (g << 9u) | (b << 18u) | (uint(clamp(exp_shared, 0, 31)) << 27u); }\n"
            "kernel void upscale(texture2d<float,access::sample> src [[texture(0)]],"
            "texture2d<float,access::write> dst [[texture(1)]],constant uint4 &size [[buffer(0)]],"
            "uint2 p [[thread_position_in_grid]]) {"
            "if (any(p >= size.zw)) return;"
            "constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);"
            "float2 uv = clamp((float2(p)+0.5f)*float2(size.xy)/float2(size.zw), float2(0.5f), float2(size.xy)-0.5f);"
            "dst.write(src.sample(s, uv), p); }\n"
            "kernel void upscale_rgb9e5(texture2d<float,access::sample> src [[texture(0)]],"
            "texture2d<uint,access::write> dst [[texture(1)]],constant uint4 &size [[buffer(0)]],"
            "uint2 p [[thread_position_in_grid]]) {"
            "if (any(p >= size.zw)) return;"
            "constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);"
            "float2 uv = clamp((float2(p)+0.5f)*float2(size.xy)/float2(size.zw), float2(0.5f), float2(size.xy)-0.5f);"
            "dst.write(uint4(pack_rgb9e5(src.sample(s, uv).rgb), 0u, 0u, 0u), p); }";
        NSError *error = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:source options:nil error:&error];
        NSString *names[2] = { @"upscale", @"upscale_rgb9e5" };
        for (int i = 0; i < 2; i++) {
            id<MTLFunction> f = [lib newFunctionWithName:names[i]];
            if (f) pipelines[i] = [device newComputePipelineStateWithFunction:f error:&error];
            if (!pipelines[i]) fprintf(stderr, "winmac_metal: spatial upscaler (%s): %s\n",
                names[i].UTF8String, error.localizedDescription.UTF8String ?: "?");
        }
    });
    return pipelines[dst_rgb9e5 ? 1 : 0];
}

struct mfx_finish_args { uint32_t w, h; float sharpness, pad; };

static id<MTLComputePipelineState> mfx_finish_pipeline(int idx)
{
    static id<MTLComputePipelineState> pipelines[3];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *source = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "struct Args { uint w; uint h; float sharpness; float pad; };\n"
            "static inline uint pack_rgb9e5(float3 v) {\n"
            "    float3 c = clamp(select(float3(0.0f), v, isfinite(v)), float3(0.0f), float3(65408.0f));\n"
            "    float max_c = max(c.r, max(c.g, c.b));\n"
            "    int exp_shared = max(-16, (max_c > 0.0f) ? int(floor(log2(max_c))) : -16) + 16;\n"
            "    float denom = exp2(float(exp_shared - 24));\n"
            "    int max_m = int(floor(max_c / denom + 0.5f));\n"
            "    if (max_m == 512) { denom *= 2.0f; exp_shared += 1; }\n"
            "    uint r = min(511u, uint(floor(c.r / denom + 0.5f)));\n"
            "    uint g = min(511u, uint(floor(c.g / denom + 0.5f)));\n"
            "    uint b = min(511u, uint(floor(c.b / denom + 0.5f)));\n"
            "    return r | (g << 9u) | (b << 18u) | (uint(clamp(exp_shared, 0, 31)) << 27u);\n"
            "}\n"
            "static inline float luma(float3 v) { return dot(max(v, 0.0f), float3(0.2126f, 0.7152f, 0.0722f)); }\n"
            "static inline float3 to_perceptual(float3 v) { float3 c = max(select(float3(0.0f), v, isfinite(v)), 0.0f); return c / (1.0f + luma(c)); }\n"
            "static inline float3 from_perceptual(float3 v) { return v / max(1.0f - luma(v), 1e-4f); }\n"
            "static inline float3 cas_sample(texture2d<float, access::read> src, uint2 p, Args a) {\n"
            "    float3 c = src.read(p).rgb;\n"
            "    if (a.sharpness <= 0.001f) return c;\n"
            "    uint2 hi = uint2(a.w - 1u, a.h - 1u);\n"
            "    float3 tc = to_perceptual(c);\n"
            "    float3 tn = to_perceptual(src.read(uint2(p.x, p.y > 0u ? p.y - 1u : 0u)).rgb);\n"
            "    float3 ts = to_perceptual(src.read(uint2(p.x, min(p.y + 1u, hi.y))).rgb);\n"
            "    float3 tw = to_perceptual(src.read(uint2(p.x > 0u ? p.x - 1u : 0u, p.y)).rgb);\n"
            "    float3 te = to_perceptual(src.read(uint2(min(p.x + 1u, hi.x), p.y)).rgb);\n"
            "    float3 mn = min(tc, min(min(tn, ts), min(tw, te)));\n"
            "    float3 mx = max(tc, max(max(tn, ts), max(tw, te)));\n"
            "    float3 amp = sqrt(clamp(min(mn, 1.0f - mx) / max(mx, 1e-5f), 0.0f, 1.0f));\n"
            "    float3 wt = amp * (-0.125f * clamp(a.sharpness, 0.0f, 1.0f));\n"
            "    float3 out_t = clamp((tc + (tn + ts + tw + te) * wt) / (1.0f + 4.0f * wt), mn, mx);\n"
            "    return max(from_perceptual(out_t), 0.0f);\n"
            "}\n"
            "kernel void mfx_finish(texture2d<float, access::read> src [[texture(0)]],\n"
            "                       texture2d<float, access::write> dst [[texture(1)]],\n"
            "                       constant Args &a [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
            "    if (p.x >= a.w || p.y >= a.h) return;\n"
            "    float4 c = src.read(p);\n"
            "    dst.write(float4(cas_sample(src, p, a), c.a), p);\n"
            "}\n"
            "kernel void mfx_finish_rgb9e5(texture2d<float, access::read> src [[texture(0)]],\n"
            "                              texture2d<uint, access::write> dst [[texture(1)]],\n"
            "                              constant Args &a [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
            "    if (p.x >= a.w || p.y >= a.h) return;\n"
            "    dst.write(uint4(pack_rgb9e5(cas_sample(src, p, a)), 0u, 0u, 0u), p);\n"
            "}\n"
            "kernel void mfx_copy_exposure(texture2d<float, access::read> src [[texture(0)]],\n"
            "                              texture2d<half, access::write> dst [[texture(1)]],\n"
            "                              uint2 p [[thread_position_in_grid]]) {\n"
            "    if (p.x != 0u || p.y != 0u) return;\n"
            "    float e = src.read(uint2(0u, 0u)).r;\n"
            "    if (!isfinite(e) || e <= 0.0f) e = 1.0f;\n"
            "    dst.write(half4(half(clamp(e, 1e-4f, 65504.0f)), 0.0h, 0.0h, 1.0h), uint2(0u, 0u));\n"
            "}\n";
        NSError *error = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:source options:nil error:&error];
        NSString *names[3] = { @"mfx_finish", @"mfx_finish_rgb9e5", @"mfx_copy_exposure" };
        for (int i = 0; i < 3; i++) {
            id<MTLFunction> f = [lib newFunctionWithName:names[i]];
            if (f) pipelines[i] = [device newComputePipelineStateWithFunction:f error:&error];
            if (!pipelines[i]) fprintf(stderr, "winmac_metal: mfx finish (%s): %s\n",
                names[i].UTF8String, error.localizedDescription.UTF8String ?: "?");
        }
    });
    return (idx >= 0 && idx < 3) ? pipelines[idx] : nil;
}

// Cached MetalFX scaler + private intermediate textures (guarded by submit_lock).
struct mfx_temporal_key {
    MTLPixelFormat color_fmt, depth_fmt, motion_fmt, reactive_fmt;
    NSUInteger in_w, in_h, out_w, out_h;
    uint64_t cfg_flags;
};
struct mfx_spatial_key {
    MTLPixelFormat color_fmt;
    NSUInteger in_w, in_h, out_w, out_h;
    MTLFXSpatialScalerColorProcessingMode mode;
};
static id<MTLFXTemporalScaler> mfx_temporal;
static struct mfx_temporal_key mfx_temporal_k;
static id<MTLFXSpatialScaler> mfx_spatial;
static struct mfx_spatial_key mfx_spatial_k;
static id<MTLTexture> mfx_out;
static NSUInteger mfx_out_w, mfx_out_h;
static MTLTextureUsage mfx_out_usage;
static id<MTLTexture> mfx_exp;
static id<MTLTexture> mfx_unit_exp;

// MetalFX temporal upscaling needs a process with a valid code signature.
// Without one the Neural Engine refuses to compile the scaler's model. After
// that, under load, the scaler's command buffers have been seen to take about
// 4 s each and time out, and after a few such timeouts macOS ignores all of
// this process's work. Wine runs every program as its loader
// (lib/wine/x86_64-unix/wine), which tools/macos/winmac.sh signs. csops has no public
// header: CS_OPS_STATUS is 0 and CS_VALID is 0x1.
extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
static int mfx_temporal_allowed(void)
{
    static _Atomic int known = -1;
    int v = atomic_load(&known);
    if (v < 0) {
        uint32_t flags = 0;
        int ok = csops(getpid(), 0, &flags, sizeof(flags)) == 0 && (flags & 0x1u) != 0;
        int expect = -1;
        if (atomic_compare_exchange_strong(&known, &expect, ok) && !ok)
            fprintf(stderr, "winmac_metal: MetalFX temporal upscaling is off and spatial is used: this process has no valid code signature, "
                            "so the Neural Engine refuses the temporal scaler and the GPU would time out. The title still jitters its frames for temporal, "
                            "so the image shimmers. Sign Wine's loader (codesign -f -s - target/wine-cx/lib/wine/x86_64-unix/wine), or set WINMAC_FIDELITYFX_METALFX=spatial for a steady image.\n");
        v = ok;
    }
    return v;
}

static MTLFXTemporalScalerDescriptor *mfx_descriptor(struct mfx_temporal_key key)
{
    MTLFXTemporalScalerDescriptor *desc = [MTLFXTemporalScalerDescriptor new];
    desc.colorTextureFormat = key.color_fmt;
    desc.depthTextureFormat = key.depth_fmt;
    desc.motionTextureFormat = key.motion_fmt;
    desc.outputTextureFormat = MTLPixelFormatRGBA16Float;
    desc.inputWidth = key.in_w;
    desc.inputHeight = key.in_h;
    desc.outputWidth = key.out_w;
    desc.outputHeight = key.out_h;
    desc.autoExposureEnabled = (key.cfg_flags & 1) != 0;
    desc.requiresSynchronousInitialization = YES;
    if (key.cfg_flags & 8) {
        desc.inputContentPropertiesEnabled = YES;
        float min_s = [MTLFXTemporalScalerDescriptor supportedInputContentMinScaleForDevice:device];
        float max_s = [MTLFXTemporalScalerDescriptor supportedInputContentMaxScaleForDevice:device];
        desc.inputContentMinScale = min_s > 1.0f ? min_s : 1.0f;
        desc.inputContentMaxScale = max_s < 3.0f ? max_s : 3.0f;
    }
    if (key.cfg_flags & 16) {
        desc.reactiveMaskTextureEnabled = YES;
        desc.reactiveMaskTextureFormat = key.reactive_fmt;
    }
    if ((key.cfg_flags & 2) && [desc respondsToSelector:@selector(setOutputResolutionMotionVectorsEnabled:)])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(desc, @selector(setOutputResolutionMotionVectorsEnabled:), YES);
    if ((key.cfg_flags & 4) && [desc respondsToSelector:@selector(setJitteredMotionVectorsEnabled:)])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(desc, @selector(setJitteredMotionVectorsEnabled:), YES);
    return desc;
}

static int mfx_hint(const char *hint, struct mfx_temporal_key *key)
{
    unsigned width, height, out_width, out_height;
    char extra;
    if (!hint || hint[strspn(hint, "0123456789x,")] ||
        sscanf(hint, "%4ux%4u,%4ux%4u%c", &width, &height, &out_width, &out_height, &extra) != 4 ||
        !width || !height || width > out_width || height > out_height ||
        out_width > 4096 || out_height > 4096) return 0;
    *key = (struct mfx_temporal_key){
        .color_fmt = MTLPixelFormatRGBA16Float, .depth_fmt = MTLPixelFormatDepth32Float_Stencil8,
        .motion_fmt = MTLPixelFormatRG16Float, .in_w = width, .in_h = height,
        .out_w = out_width, .out_h = out_height
    };
    return 1;
}

static pthread_mutex_t prewarm_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t prewarm_done = PTHREAD_COND_INITIALIZER;
static id<MTLFXTemporalScaler> prewarmed;
static struct mfx_temporal_key prewarm_key;
static id<MTLDevice> prewarm_device;
static int prewarm_consumed, prewarm_making;

// The temporal scaler the title's upscale last had made, kept beside the shader cache: the next start makes the same
// one in the background at its first present (the menus), so the first upscale in the world does not wait the
// 0.5 to 1 s its making takes with the submit lock held. A key that no longer fits (another output or render size)
// is simply not used, and the upscale makes its own as before.
static NSString *mfx_key_path(void)
{
    return archive_root ? [archive_root stringByAppendingPathComponent:@"temporal-scaler.key"] : nil;
}

static void mfx_remember(struct mfx_temporal_key key)
{
    NSString *path = mfx_key_path();
    if (!path) return;
    NSData *now = [NSData dataWithBytes:&key length:sizeof(key)];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (![[NSData dataWithContentsOfFile:path] isEqualToData:now]) [now writeToFile:path atomically:YES];
    });
}

static int mfx_remembered(struct mfx_temporal_key *key)
{
    NSString *path = mfx_key_path();
    NSData *kept = path ? [NSData dataWithContentsOfFile:path] : nil;
    if (kept.length != sizeof(*key)) return 0;
    memcpy(key, kept.bytes, sizeof(*key));
    return key->in_w && key->in_h && key->in_w <= key->out_w && key->in_h <= key->out_h
        && key->out_w <= 8192 && key->out_h <= 8192 && key->cfg_flags < 32;
}

// WINMAC_METALFX_PREWARM: a size pair makes that scaler; 0 makes none; unset (or anything else) makes the one
// remembered from the last start.
static void mfx_prepare(struct mfx_temporal_key key, int remembered)
{
    id<MTLDevice> selected = device;
    pthread_mutex_lock(&prewarm_lock);
    if (prewarm_making) {
        pthread_mutex_unlock(&prewarm_lock);
        return;
    }
    prewarm_consumed = 0;
    prewarm_making = 1;
    prewarm_key = key;
    pthread_mutex_unlock(&prewarm_lock);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            u64 began = now_ns();
            id<MTLFXTemporalScaler> ready = [mfx_descriptor(key) newTemporalScalerWithDevice:selected];
            pthread_mutex_lock(&prewarm_lock);
            if (ready && !prewarm_consumed) {
                prewarmed = ready;
                prewarm_device = selected;
            }
            prewarm_making = 0;
            pthread_cond_broadcast(&prewarm_done);
            pthread_mutex_unlock(&prewarm_lock);
            fprintf(stderr, "winmac_metal: MetalFX temporal scaler %lux%lu -> %lux%lu %s in the background in %.0f ms%s\n",
                    (unsigned long)key.in_w, (unsigned long)key.in_h, (unsigned long)key.out_w, (unsigned long)key.out_h,
                    ready ? "made" : "not made", (double)(now_ns() - began) / 1e6,
                    remembered ? " (the last start's)" : "");
        }
    });
}

static void mfx_prewarm(void)
{
    struct mfx_temporal_key key;
    const char *mode = getenv("WINMAC_FIDELITYFX_METALFX");
    const char *hint = getenv("WINMAC_METALFX_PREWARM");
    if (hint && !strcmp(hint, "0")) return;
    if (!mode || strcmp(mode, "temporal") || !mfx_temporal_allowed() ||
        ![MTLFXTemporalScalerDescriptor supportsDevice:device]) return;
    int remembered = 0;
    if (!mfx_hint(hint, &key)) {
        if (!mfx_remembered(&key)) return;
        remembered = 1;
    }
    mfx_prepare(key, remembered);
}

// Measured on M5 Pro only. Prepare the other balanced-path tier while
// gameplay continues.
static void mfx_next_size(struct mfx_temporal_key key)
{
    const char *budget = getenv("WINMAC_FRAME_BUDGET");
    const char *hint = getenv("WINMAC_METALFX_PREWARM");
    int adaptive = budget && !strcmp(budget, "adaptive") && key.out_w == 1920 && key.out_h == 1080;
    // Launch at balanced even if the previous session ended at half size.
    if (!adaptive || key.in_w != 960 || key.in_h != 544) mfx_remember(key);
    if (!adaptive || (hint && !strcmp(hint, "0"))) return;
    if (key.in_w == 1120 && key.in_h == 624) {
        key.in_w = 960;
        key.in_h = 544;
    } else if (key.in_w == 960 && key.in_h == 544) {
        key.in_w = 1120;
        key.in_h = 624;
    } else return;
    mfx_prepare(key, 0);
}

static id<MTLFXTemporalScaler> mfx_take_prewarmed(struct mfx_temporal_key want)
{
    pthread_mutex_lock(&prewarm_lock);
    // The one being made is the one wanted: the rest of its making is shorter than making a second beside it.
    while (prewarm_making && !prewarm_consumed && !memcmp(&prewarm_key, &want, sizeof(want)))
        pthread_cond_wait(&prewarm_done, &prewarm_lock);
    prewarm_consumed = 1;
    id<MTLFXTemporalScaler> ready = prewarmed;
    int match = ready && prewarm_device == device && !memcmp(&prewarm_key, &want, sizeof(want));
    prewarmed = nil;
    prewarm_device = nil;
    pthread_mutex_unlock(&prewarm_lock);
    if (match) fprintf(stderr, "winmac_metal: reusing prewarmed MetalFX temporal scaler\n");
    return match ? ready : nil;
}

static id<MTLTexture> ensure_mfx_out(NSUInteger w, NSUInteger h, MTLTextureUsage req_usage, NSMutableArray *cb_retain)
{
    MTLTextureUsage need = req_usage | MTLTextureUsageShaderRead;
    if (mfx_out && mfx_out_w == w && mfx_out_h == h && (mfx_out_usage & need) == need) return mfx_out;
    if (mfx_out) {
        [cb_retain addObject:mfx_out];
        os_unfair_lock_lock(&residency_lock);
        [residency removeAllocation:mfx_out];
        os_unfair_lock_unlock(&residency_lock);
        mfx_out = nil;
    }
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                 width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    d.usage = need;
    mfx_out = [device newTextureWithDescriptor:d];
    if (mfx_out) {
        make_resident(mfx_out);
        mfx_out_w = w;
        mfx_out_h = h;
        mfx_out_usage = need;
    }
    return mfx_out;
}

static id<MTLTexture> ensure_mfx_exp(void)
{
    if (mfx_exp) return mfx_exp;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float
                                                                                 width:1 height:1 mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    mfx_exp = [device newTextureWithDescriptor:d];
    if (mfx_exp) make_resident(mfx_exp);
    return mfx_exp;
}

// A 1x1 R16Float exposure texture holding 1.0h. MetalFX's autoExposureEnabled
// writes an all-zero black frame whenever the HDR color input contains any
// +Inf texel; passing a constant 1.0 exposure texture avoids that blackout.
static id<MTLTexture> ensure_mfx_unit_exp(void)
{
    if (mfx_unit_exp) return mfx_unit_exp;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float
                                                                                 width:1 height:1 mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    d.usage = MTLTextureUsageShaderRead;
    mfx_unit_exp = [device newTextureWithDescriptor:d];
    if (mfx_unit_exp) {
        uint16_t one = 0x3c00u; // 1.0 in IEEE-754 binary16
        [mfx_unit_exp replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&one bytesPerRow:2];
        make_resident(mfx_unit_exp);
    }
    return mfx_unit_exp;
}
