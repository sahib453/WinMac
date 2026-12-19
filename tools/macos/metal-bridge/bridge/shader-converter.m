// Apple's Metal shader converter: loading it, its options, and DXIL to a Metal library with the cache on disk.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// The converter's C API (Apple's Metal shader converter), loaded at run time
// from WINMAC_MSC_LIB. The shader's DXIL container carries its root
// signature, which the converter honours.
typedef struct IRCompiler IRCompiler;
typedef struct IRObject IRObject;
typedef struct IRError IRError;
typedef struct IRMetalLibBinary IRMetalLibBinary;
typedef struct IRShaderReflection IRShaderReflection;
static struct {
    IRCompiler *(*CompilerCreate)(void);
    void (*CompilerDestroy)(IRCompiler *);
    IRObject *(*ObjectCreateFromDXIL)(const uint8_t *, size_t, int);
    IRObject *(*CompileAndLink)(IRCompiler *, const char *, const IRObject *, IRError **);
    int (*ObjectStage)(const IRObject *);
    IRMetalLibBinary *(*LibCreate)(void);
    bool (*ObjectLib)(const IRObject *, int, IRMetalLibBinary *);
    size_t (*LibSize)(const IRMetalLibBinary *);
    size_t (*LibBytes)(const IRMetalLibBinary *, uint8_t *);
    void (*LibDestroy)(IRMetalLibBinary *);
    uint32_t (*ErrorCode)(const IRError *);
    void (*ErrorDestroy)(IRError *);
    IRShaderReflection *(*ReflCreate)(void);
    bool (*ObjectRefl)(const IRObject *, int, IRShaderReflection *);
    const char *(*ReflEntry)(const IRShaderReflection *);
    const char *(*ReflJSON)(const IRShaderReflection *);
    void (*ReflReleaseString)(const char *);
    void (*ReflDestroy)(IRShaderReflection *);
    void (*ObjectDestroy)(IRObject *);
    // Geometry emulation; may be missing (then kind 3 pipelines are refused).
    void (*EnableEmulation)(IRCompiler *, bool);
    void (*HasGeometryShader)(IRCompiler *, bool);
    void (*InputTopology)(IRCompiler *, int);
    // Dual-source blending (IRDualSourceBlendingConfiguration); may be missing.
    void (*DualSource)(IRCompiler *, int);
    // The settings D3DMetal makes (`configure`); each may be missing.
    void (*CompatibilityFlags)(IRCompiler *, uint64_t);
    void (*MinimumFamily)(IRCompiler *, int);
    void (*Yield)(IRCompiler *, bool, int, uint16_t, uint16_t);
    void (*GloballyCoherent)(IRCompiler *, bool);
    void (*FP64Emulation)(IRCompiler *, bool);
    void (*FloatToUnorm)(IRCompiler *, bool);
    void (*PayloadReadWA)(IRCompiler *, bool);
    void (*ShaderDetection)(IRCompiler *, bool);
} ir;
static pthread_mutex_t converter_lock = PTHREAD_MUTEX_INITIALIZER;
// mac: one conversion at a time. D3DMetal's converter (GPTK 4.0 beta 4) gave
// damaged libraries when several workers converted at once: on an M5 Pro under
// macOS 27.2, a start that handed ~3000 early pipelines to the workers had
// ~1150 refused ("Failed to materializeAll", "unlowered function call to
// air.sample_.v4f32") and drew a black screen; one at a time, none was refused.
// WINMAC_MSC_SERIAL=0 lets conversions overlap again.
static pthread_mutex_t convert_lock = PTHREAD_MUTEX_INITIALIZER;
static int convert_serial(void)
{
    static int on = -1;
    if (on < 0) { const char *e = getenv("WINMAC_MSC_SERIAL"); on = !(e && strcmp(e, "0") == 0); }
    return on;
}
static void convert_enter(void) { if (convert_serial()) pthread_mutex_lock(&convert_lock); }
static void convert_leave(void) { if (convert_serial()) pthread_mutex_unlock(&convert_lock); }
// An early start (bit 32 of a pipeline's `kind`) takes its programs from the
// IR cache only: a program not there is not converted, and the pipeline comes
// back with `ok` 2, to be made when a draw asks for it. Otherwise a start with
// a cold IR cache and a long early list queues thousands of conversions, one
// at a time, ahead of the programs its first frames draw with.
#define ONLY_CACHED (1ull << 32)
#define WARM_IR_ONLY (1ull << 33)
static _Thread_local int only_cached, not_cached;

static int load_converter(char *err, size_t errlen)
{
    pthread_mutex_lock(&converter_lock);
    int ok = ir.CompilerCreate != NULL;
    if (!ok) {
        const char *path = getenv("WINMAC_MSC_LIB");
        void *h = path ? dlopen(path, RTLD_NOW | RTLD_LOCAL) : NULL;
        ok = h != NULL;
        if (!h) snprintf(err, errlen, "dlopen %s: %s", path ? path : "(WINMAC_MSC_LIB unset)", dlerror());
#define SYM(field, name) if (ok && !(*(void **)&ir.field = dlsym(h, name))) { snprintf(err, errlen, "missing %s", name); ok = 0; }
        SYM(CompilerDestroy, "IRCompilerDestroy")
        SYM(ObjectCreateFromDXIL, "IRObjectCreateFromDXIL") SYM(CompileAndLink, "IRCompilerAllocCompileAndLink")
        SYM(ObjectStage, "IRObjectGetMetalIRShaderStage") SYM(LibCreate, "IRMetalLibBinaryCreate")
        SYM(ObjectLib, "IRObjectGetMetalLibBinary") SYM(LibSize, "IRMetalLibGetBytecodeSize")
        SYM(LibBytes, "IRMetalLibGetBytecode") SYM(LibDestroy, "IRMetalLibBinaryDestroy")
        SYM(ErrorCode, "IRErrorGetCode") SYM(ErrorDestroy, "IRErrorDestroy")
        SYM(ReflCreate, "IRShaderReflectionCreate") SYM(ObjectRefl, "IRObjectGetReflection")
        SYM(ReflEntry, "IRShaderReflectionGetEntryPointFunctionName") SYM(ReflDestroy, "IRShaderReflectionDestroy")
        SYM(ReflJSON, "IRShaderReflectionCopyJSONString") SYM(ReflReleaseString, "IRShaderReflectionReleaseString")
        SYM(ObjectDestroy, "IRObjectDestroy")
        if (ok) {
            *(void **)&ir.EnableEmulation = dlsym(h, "IRCompilerEnableGeometryAndTessellationEmulation");
            *(void **)&ir.HasGeometryShader = dlsym(h, "IRCompilerSetHasGeometryShader");
            *(void **)&ir.InputTopology = dlsym(h, "IRCompilerSetInputTopology");
            *(void **)&ir.DualSource = dlsym(h, "IRCompilerSetDualSourceBlendingConfiguration");
            *(void **)&ir.CompatibilityFlags = dlsym(h, "IRCompilerSetCompatibilityFlags");
            *(void **)&ir.MinimumFamily = dlsym(h, "IRCompilerSetMinimumGPUFamily");
            // C++ entries of the converter D3DMetal ships, by their mangled names.
            *(void **)&ir.Yield = dlsym(h, "_Z21IRCompilerEnableYieldP10IRCompilerb17DXIL2AIRYieldModett");
            *(void **)&ir.GloballyCoherent = dlsym(h, "_Z33IRCompilerSupportGloballyCoherentP10IRCompilerb");
            *(void **)&ir.FP64Emulation = dlsym(h, "_Z29IRCompilerEnableFP64EmulationP10IRCompilerb");
            *(void **)&ir.FloatToUnorm = dlsym(h, "_Z27IRCompilerPatchFloatToUnormP10IRCompilerb");
            *(void **)&ir.PayloadReadWA = dlsym(h, "_Z32IRCompilerEnableGOSPayloadReadWAP10IRCompilerb");
            *(void **)&ir.ShaderDetection = dlsym(h, "_Z31IRCompilerEnableShaderDetectionP10IRCompilerb");
        }
        // Last: the other calls test this one to know the table is whole.
        SYM(CompilerCreate, "IRCompilerCreate")
#undef SYM
    }
    pthread_mutex_unlock(&converter_lock);
    return ok;
}

// The converter's compatibility flags. Bounds check 1 (below Apple 10 unless WINMAC_METAL_BOUNDS), positions inf to NaN 2,
// minimum LOD clamp 4, LOD bias 8 (below Apple 10), position invariance 16,
// sample NaN to zero 32 (below Apple 10), D3DMetal's 0x80 and 0x100 (below
// Apple 10), and 0x600.
// mac: WINMAC_METAL_NATIVE_SAMPLES=1 keeps sample NaN
// to zero (32) on Apple 10 too (the layer then also leaves biased compute
// samples to the converter); off until measured. WINMAC_METAL_IR_FLAGS (a
// number, 0x... allowed) replaces the whole set, for diagnostics. The IR cache
// keys on the flags (ir_cache_key).
static uint64_t ir_compat_flags(void)
{
    static int native_samples = -1;
    if (native_samples < 0) {
        const char *e = getenv("WINMAC_METAL_NATIVE_SAMPLES");
        native_samples = e && strcmp(e, "1") == 0;
    }
    const char *forced = getenv("WINMAC_METAL_IR_FLAGS");
    if (forced && forced[0]) return (uint64_t)strtoull(forced, NULL, 0);
    int family = gpu_family;
    uint64_t flags = 1 | 2 | 4 | 16 | 0x80 | 0x600;
    // 0x100 stays off on Apple 7/8/9: there it gave flat-colour panels and a
    // black world (zeroed deferred lighting) on an M3 Max.
    if (family < 1010) flags |= 8 | 32;
    if (native_samples) flags |= 32;
    // mac: no bounds checks on Apple 10; WINMAC_METAL_BOUNDS=1 keeps them. On a
    // 16 GB M5 with hardware rays, street walk at 960x544: GPU 64.7 to 62 ms a frame, 15.2 to 15.4-15.5 fps, the
    // tenth percentile 13.0-13.6 to 14.1-14.7; no GPU errors in six runs. Apple 7 to 9 keep them.
    static int bounds = -1;
    if (bounds < 0) { const char *e = getenv("WINMAC_METAL_BOUNDS"); bounds = e ? strcmp(e, "0") != 0 : family < 1010; }
    if (!bounds) flags &= ~(uint64_t)1;
    return flags;
}

// Configure the shader converter with bounds checks, loop yield on Apple 9/10,
// globally coherent views, FP64 emulation, and family workarounds for the
// highest GPU family supported by the device (up to Apple 10).
static void configure(IRCompiler *compiler)
{
    int family = gpu_family;
    int yield = (family == 1009 || family == 1010);
    uint64_t flags = ir_compat_flags();
    if (ir.CompatibilityFlags) ir.CompatibilityFlags(compiler, flags);
    if (ir.MinimumFamily) ir.MinimumFamily(compiler, family);
    if (ir.Yield) ir.Yield(compiler, yield, yield ? 3 : 0, yield ? 128 : 0, yield ? 2048 : 0);
    if (ir.GloballyCoherent) ir.GloballyCoherent(compiler, 1);
    if (ir.FP64Emulation) ir.FP64Emulation(compiler, 1);
    if (ir.FloatToUnorm) ir.FloatToUnorm(compiler, 1);
    if (ir.PayloadReadWA) ir.PayloadReadWA(compiler, 1);
    if (ir.ShaderDetection) ir.ShaderDetection(compiler, family >= 1008);
}

// How convert() takes a program: by itself, or as one of the converter's
// geometry emulation: a vertex program feeding a geometry program (its
// object function) or the geometry program (a mesh function).
enum { PLAIN = 0, EMULATED_VERTEX = 1, EMULATED_GEOMETRY = 2 };

// The attribute index the converter gave vertex input `name` (its
// "vertex_inputs" entry's "index"), or -1 if the program reads no such input.
static long vertex_input_index(NSString *json, const char *name)
{
    const char *text = json.UTF8String;
    const char *start = text ? strstr(text, "\"vertex_inputs\":[") : NULL;
    if (!start) return -1;
    const char *end = strchr(start, ']');
    char key[64];
    snprintf(key, sizeof(key), "\"name\":\"%s\"", name);
    const char *at = strstr(start, key);
    if (!at || (end && at > end)) return -1;
    const char *object = at;
    while (object > start && *object != '{') object--;
    const char *index = strstr(object, "\"index\":");
    return index && index < at ? strtol(index + 8, NULL, 10) : -1;
}

// "name":number in a reflection's text, else `otherwise`.
static long number(NSString *json, const char *name, long otherwise)
{
    const char *text = json.UTF8String;
    char key[96];
    snprintf(key, sizeof(key), "\"%s\":", name);
    const char *at = text ? strstr(text, key) : NULL;
    long value;
    return at && sscanf(at + strlen(key), "%ld", &value) == 1 ? value : otherwise;
}

static NSString *ir_cache_key(u64 dxil, u64 len, int mode, int dual)
{
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    // The converter's flags too: a library converted with other flags is another library.
    uint64_t flags = ir_compat_flags();
    uint32_t hdr[5] = {(uint32_t)mode, (uint32_t)dual, (uint32_t)gpu_family, (uint32_t)flags, (uint32_t)(flags >> 32)};
    CC_SHA256_Update(&ctx, hdr, sizeof(hdr));
    CC_SHA256_Update(&ctx, (const void *)(uintptr_t)dxil, (CC_LONG)len);
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    char hex[CC_SHA256_DIGEST_LENGTH * 2 + 1];
    static const char d[] = "0123456789abcdef";
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        hex[i * 2] = d[digest[i] >> 4];
        hex[i * 2 + 1] = d[digest[i] & 15];
    }
    hex[CC_SHA256_DIGEST_LENGTH * 2] = 0;
    return [NSString stringWithUTF8String:hex];
}

#include "msc-pool.h"

static id<MTLLibrary> ir_load_file(NSString *path, uint32_t magic, NSString **out_entry, NSString **out_reflected)
{
    NSData *blob = [NSData dataWithContentsOfFile:path];
    if (blob.length < 16) return nil;
    const uint8_t *p = (const uint8_t *)blob.bytes;
    uint32_t h[4];
    memcpy(h, p, 16);
    if (h[0] != magic || (size_t)16 + h[1] + h[2] + h[3] != blob.length || h[1] == 0 || h[3] == 0) return nil;
    NSString *e_str = [[NSString alloc] initWithBytes:p + 16 length:h[1] encoding:NSUTF8StringEncoding];
    NSString *j_str = h[2] ? [[NSString alloc] initWithBytes:p + 16 + h[1] length:h[2] encoding:NSUTF8StringEncoding] : nil;
    dispatch_data_t data = dispatch_data_create(p + 16 + h[1] + h[2], h[3], NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *lib_err = nil;
    id<MTLLibrary> lib = [device newLibraryWithData:data error:&lib_err];
    if (!lib || !e_str) return nil;
    *out_entry = e_str;
    *out_reflected = j_str;
    return lib;
}

// Converts one DXIL container (carrying its root signature) to a Metal
// function; with `json`, the converter's reflection as text. The emulated
// programs are specialized with the vertex program's output size,
// `*vertex_output` (the vertex program sets it). A pixel program for
// dual-source blending (`dual`) writes its second target as the first
// target's second source. Uses an in-memory and on-disk IR cache with
// single-flight deduplication; only cache misses invoke `libmetalirconverter`
// (via multi-process pool in prebuild mode, or in-process on a reusable 16 MiB stack).
static id<MTLFunction> convert_as_ex(u64 dxil, u64 len, int mode, long *vertex_output, int dual,
                                     char *err, size_t errlen, NSString **json, struct converted_fn *out_fn)
{
    static const uint32_t IR_MAGIC = 0x564D4952u; // "VMIR"
    NSString *key = ir_cache_key(dxil, len, mode, dual);
    id<MTLLibrary> library = nil;
    NSString *entry = nil, *reflected = nil;

    // 1. In-memory IR cache lookup.
    os_unfair_lock_lock(&ir_cache_lock);
    NSArray *cached = ir_cache[key];
    os_unfair_lock_unlock(&ir_cache_lock);
    if (cached) {
        library = cached[0];
        entry = cached[1];
        NSString *r = cached[2];
        reflected = r.length ? r : nil;
    }

    // Single-flight guard for concurrent misses of the same key.
    int owns_inflight = 0;
    if (!library) {
        pthread_mutex_lock(&ir_inflight_lock);
        if (!ir_inflight) ir_inflight = [NSMutableSet new];
        while ([ir_inflight containsObject:key]) {
            pthread_cond_wait(&ir_inflight_cv, &ir_inflight_lock);
        }
        os_unfair_lock_lock(&ir_cache_lock);
        NSArray *cached2 = ir_cache[key];
        os_unfair_lock_unlock(&ir_cache_lock);
        if (cached2) {
            library = cached2[0];
            entry = cached2[1];
            NSString *r = cached2[2];
            reflected = r.length ? r : nil;
        } else {
            [ir_inflight addObject:key];
            owns_inflight = 1;
        }
        pthread_mutex_unlock(&ir_inflight_lock);
    }

    // 2. On-disk IR cache lookup (primary dir, then sibling fallback dirs).
    NSString *ir_name = [key stringByAppendingString:@".ir"];
    NSString *file_path = (!library && ir_cache_dir) ? [ir_cache_dir stringByAppendingPathComponent:ir_name] : nil;
    if (!library && file_path) {
        id<MTLLibrary> lib = ir_load_file(file_path, IR_MAGIC, &entry, &reflected);
        if (lib) {
            library = lib;
            os_unfair_lock_lock(&ir_cache_lock);
            ir_cache[key] = @[library, entry, reflected ?: @""];
            os_unfair_lock_unlock(&ir_cache_lock);
        }
    }
    if (!library && ir_fallback_dirs) {
        for (NSString *fb_dir in ir_fallback_dirs) {
            NSString *fb_path = [fb_dir stringByAppendingPathComponent:ir_name];
            id<MTLLibrary> lib = ir_load_file(fb_path, IR_MAGIC, &entry, &reflected);
            if (lib) {
                library = lib;
                os_unfair_lock_lock(&ir_cache_lock);
                ir_cache[key] = @[library, entry, reflected ?: @""];
                os_unfair_lock_unlock(&ir_cache_lock);
                if (file_path && external_cache_path(file_path)) {
                    (void)link(fb_path.UTF8String, file_path.UTF8String);
                }
                break;
            }
        }
    }

    // 3. Cache miss: run Apple's DXIL-to-Metal-IR converter.
    if (!library && only_cached) {
        ir_inflight_release(key, owns_inflight);
        not_cached = 1;
        snprintf(err, errlen, "not in the IR cache");
        return nil;
    }
    if (!library) {
        NSMutableData *bytes = nil;
        int yield_on = (gpu_family == 1009 || gpu_family == 1010);
        int pool_rc = msc_pool_convert(dxil, len, mode, dual, gpu_family, yield_on, ir_compat_flags(),
                                       &bytes, &entry, &reflected, err, errlen);
        if (pool_rc == 0) {
            ir_inflight_release(key, owns_inflight);
            return nil;
        }
        if (pool_rc < 0) {
            if (!load_converter(err, errlen)) {
                ir_inflight_release(key, owns_inflight);
                return nil;
            }
            convert_enter();
            IRCompiler *compiler = ir.CompilerCreate();
            configure(compiler);
            if (dual) {
                if (!ir.DualSource) {
                    snprintf(err, errlen, "this converter has no dual-source blending");
                    ir.CompilerDestroy(compiler);
                    convert_leave();
                    ir_inflight_release(key, owns_inflight);
                    return nil;
                }
                ir.DualSource(compiler, 1);
            }
            if (mode != PLAIN) {
                if (!ir.EnableEmulation || !ir.HasGeometryShader || !ir.InputTopology) {
                    snprintf(err, errlen, "this converter has no geometry emulation");
                    ir.CompilerDestroy(compiler);
                    convert_leave();
                    ir_inflight_release(key, owns_inflight);
                    return nil;
                }
                ir.EnableEmulation(compiler, true);
                if (mode == EMULATED_VERTEX) {
                    ir.HasGeometryShader(compiler, true);
                    ir.InputTopology(compiler, 3);
                }
            }
            IRObject *in = ir.ObjectCreateFromDXIL((const uint8_t *)(uintptr_t)dxil, len, 0);
            __block IRError *e = NULL;
            __block IRObject *out = NULL;
            if (in) {
                on_big_stack(^{
                    out = ir.CompileAndLink(compiler, NULL, in, &e);
                });
            }
            if (!out) {
                snprintf(err, errlen, "the converter refused it (error %u)", e ? ir.ErrorCode(e) : 0);
                if (e) ir.ErrorDestroy(e);
                if (in) ir.ObjectDestroy(in);
                ir.CompilerDestroy(compiler);
                convert_leave();
                ir_inflight_release(key, owns_inflight);
                return nil;
            }
            int stage = ir.ObjectStage(out);
            IRMetalLibBinary *lib = ir.LibCreate();
            if (ir.ObjectLib(out, stage, lib)) {
                bytes = [NSMutableData dataWithLength:ir.LibSize(lib)];
                ir.LibBytes(lib, bytes.mutableBytes);
            }
            entry = @"main";
            IRShaderReflection *r = ir.ReflCreate();
            if (ir.ObjectRefl(out, stage, r)) {
                if (ir.ReflEntry(r)) entry = [NSString stringWithUTF8String:ir.ReflEntry(r)];
                const char *text = ir.ReflJSON(r);
                if (text) {
                    reflected = [NSString stringWithUTF8String:text];
                    ir.ReflReleaseString(text);
                }
            }
            ir.ReflDestroy(r);
            ir.LibDestroy(lib);
            ir.ObjectDestroy(out);
            ir.ObjectDestroy(in);
            ir.CompilerDestroy(compiler);
            convert_leave();
            if (!bytes) {
                snprintf(err, errlen, "no metallib for stage %d", stage);
                ir_inflight_release(key, owns_inflight);
                return nil;
            }
        }
        NSError *lib_err = nil;
        dispatch_data_t data = dispatch_data_create(bytes.bytes, bytes.length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        library = [device newLibraryWithData:data error:&lib_err];
        if (!library) {
            snprintf(err, errlen, "newLibraryWithData: %s", lib_err.localizedDescription.UTF8String ?: "?");
            ir_inflight_release(key, owns_inflight);
            return nil;
        }
        os_unfair_lock_lock(&ir_cache_lock);
        ir_cache[key] = @[library, entry, reflected ?: @""];
        os_unfair_lock_unlock(&ir_cache_lock);
        if (file_path && external_cache_path(file_path)) {
            NSData *e_data = [entry dataUsingEncoding:NSUTF8StringEncoding];
            NSData *j_data = reflected ? [reflected dataUsingEncoding:NSUTF8StringEncoding] : [NSData data];
            uint32_t h[4] = {IR_MAGIC, (uint32_t)e_data.length, (uint32_t)j_data.length, (uint32_t)bytes.length};
            NSMutableData *out_blob = [NSMutableData dataWithCapacity:16 + e_data.length + j_data.length + bytes.length];
            [out_blob appendBytes:h length:16];
            [out_blob appendData:e_data];
            [out_blob appendData:j_data];
            [out_blob appendData:bytes];
            NSString *tmp = [NSString stringWithFormat:@"%@.tmp.%d.%llu", file_path, (int)getpid(), (u64)(uintptr_t)pthread_self()];
            if ([out_blob writeToFile:tmp atomically:NO]) {
                rename(tmp.UTF8String, file_path.UTF8String);
            } else {
                unlink(tmp.UTF8String);
            }
        }
    }
    ir_inflight_release(key, owns_inflight);

    if (json) *json = reflected;
    NSError *error = nil;
    if (mode == PLAIN) {
        id<MTLFunction> function = [library newFunctionWithName:entry];
        if (!function) snprintf(err, errlen, "no function: %s", error.localizedDescription.UTF8String ?: "");
        if (out_fn && function) {
            out_fn->fn = function;
            out_fn->lib = library;
            out_fn->entry = entry;
            out_fn->constants = nil;
        }
        return function;
    }
    if (mode == EMULATED_VERTEX) {
        *vertex_output = number(reflected, "vertex_output_size_in_bytes", 0);
        entry = [entry stringByAppendingString:@".dxil_irconverter_object_shader"];
    }
    MTLFunctionConstantValues *constants = [MTLFunctionConstantValues new];
    bool tessellation = false;
    int size = (int)*vertex_output;
    [constants setConstantValue:&tessellation type:MTLDataTypeBool withName:@"tessellationEnabled"];
    [constants setConstantValue:&size type:MTLDataTypeInt withName:@"vertex_shader_output_size_fc"];
    id<MTLFunction> function = [library newFunctionWithName:entry constantValues:constants error:&error];
    if (!function) snprintf(err, errlen, "no %s: %s", entry.UTF8String, error.localizedDescription.UTF8String ?: "");
    if (out_fn && function) {
        out_fn->fn = function;
        out_fn->lib = library;
        out_fn->entry = entry;
        out_fn->constants = constants;
    }
    return function;
}

static id<MTLFunction> convert_as(u64 dxil, u64 len, int mode, long *vertex_output, int dual, char *err, size_t errlen, NSString **json)
{
    return convert_as_ex(dxil, len, mode, vertex_output, dual, err, errlen, json, NULL);
}

static id<MTLFunction> convert(u64 dxil, u64 len, char *err, size_t errlen, NSString **json)
{
    return convert_as_ex(dxil, len, PLAIN, NULL, 0, err, errlen, json, NULL);
}

// "name":[x,y,z] in a reflection's text, into `out`.
static void three(NSString *json, const char *name, u64 *out)
{
    const char *text = json.UTF8String;
    char key[64];
    snprintf(key, sizeof(key), "\"%s\":[", name);
    const char *at = text ? strstr(text, key) : NULL;
    unsigned x = 0, y = 0, z = 0;
    if (at && sscanf(at + strlen(key), "%u,%u,%u", &x, &y, &z) == 3) {
        out[0] = x;
        out[1] = y;
        out[2] = z;
    }
}
