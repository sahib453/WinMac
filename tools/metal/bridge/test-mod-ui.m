#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stddef.h>
#include <math.h>
#include <assert.h>
#include <dlfcn.h>
#include <pthread.h>
#include <sys/mman.h>
#include <unistd.h>

typedef uint64_t u64;
typedef uint32_t NTSTATUS;
#define SAY(dst, ...) snprintf(dst, sizeof(dst), __VA_ARGS__)
static id<MTLDevice> device;
static CAMetalLayer *layer;
static void *metal_view;
static int mouse_captured;
static _Atomic int mod_ui_capture;
static void set_mouse_captured_main(int on) { mouse_captured = on; }
static struct { void (*on_main_thread)(dispatch_block_t); } *macdrv;
#if __has_include(<Metal/MTL4CommandBuffer.h>)
#define WINMAC_HAVE_MTL4 1
#else
#define WINMAC_HAVE_MTL4 0
#endif
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-function"
#include "hdr.h"
#pragma clang diagnostic pop
#include "mod-ui.m"

static void submit(struct mod_ui_input *input, struct mod_ui_frame *frame)
{
    struct mod_ui_args args = { .op = 1, .input = (u64)input, .frame = (u64)frame };
    mod_ui(&args);
    if (!args.ok) { fprintf(stderr, "%s\n", args.error); abort(); }
}

static MTLPixelFormat test_format = MTLPixelFormatBGRA8Unorm;

#if WINMAC_HAVE_MTL4
static void render_mtl4(uint8_t *pixels, NSUInteger width, NSUInteger height, BOOL interpolated,
    struct mod_ui_input *replacement_input, struct mod_ui_frame *replacement_frame)
    API_AVAILABLE(macos(26.0))
{
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:test_format
        width:width height:height mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> target = [device newTextureWithDescriptor:td];
    id<MTL4CommandQueue> queue = [device newMTL4CommandQueue];
    id<MTL4CommandAllocator> allocator = [device newCommandAllocator];
    id<MTL4CommandBuffer> cb = [device newCommandBuffer];
    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxBufferBindCount = 2;
    ad.maxTextureBindCount = 1;
    NSError *error = nil;
    id<MTL4ArgumentTable> at_v = [device newArgumentTableWithDescriptor:ad error:&error];
    id<MTL4ArgumentTable> at_f = [device newArgumentTableWithDescriptor:ad error:&error];
    assert(target && queue && allocator && cb && at_v && at_f && !error);
    id<MTLResidencySet> resident = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
    assert(resident && !error);
    [resident addAllocation:target];
    [resident commit];
    [cb beginCommandBufferWithAllocator:allocator];
    [cb useResidencySet:resident];
    MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTL4RenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
    NSMutableArray *retain = [NSMutableArray new];
    // Compile the actual presentation call sites, so omitting either one fails the pixel checks.
    if (interpolated) {
        id<MTL4CommandBuffer> cb_i4 = cb;
        id<MTL4RenderCommandEncoder> ienc = encoder;
        id<MTLTexture> itarget = target;
        NSMutableArray *disp_i_retain = retain;
        (void)cb_i4; (void)ienc; (void)itarget; (void)disp_i_retain;
        #include "mod-ui-interpolated.h"
    } else {
        id<MTL4CommandBuffer> cb_r4 = cb;
        id<MTL4RenderCommandEncoder> renc = encoder;
        NSMutableArray *real_retain = retain;
        (void)cb_r4; (void)renc; (void)real_retain;
        #include "mod-ui-real.h"
    }
    [encoder endEncoding];
    [cb endCommandBuffer];
    if (replacement_frame) submit(replacement_input, replacement_frame);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSError *gpu_error = nil;
    MTL4CommitOptions *options = [MTL4CommitOptions new];
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
        (void)retain;
        gpu_error = feedback.error;
        dispatch_semaphore_signal(done);
    }];
    [queue commit:&cb count:1 options:options];
    assert(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) == 0);
    if (gpu_error) { fprintf(stderr, "%s\n", gpu_error.localizedDescription.UTF8String); abort(); }
    [target getBytes:pixels bytesPerRow:width * 4 fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
}
#endif

static void render(uint8_t *pixels, NSUInteger width, NSUInteger height)
{
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:test_format
        width:width height:height mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> target = [device newTextureWithDescriptor:td];
    id<MTLCommandQueue> queue = [device newCommandQueue];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
    draw_mod_ui(encoder, width, height);
    [encoder endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    assert(cb.status == MTLCommandBufferStatusCompleted);
    [target getBytes:pixels bytesPerRow:width * 4 fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
#if WINMAC_HAVE_MTL4
    if (@available(macOS 26.0, *)) {
        size_t bytes = width * height * 4;
        uint8_t *actual = malloc(bytes);
        assert(actual);
        for (unsigned interpolated = 0; interpolated < 2; ++interpolated) {
            render_mtl4(actual, width, height, interpolated, NULL, NULL);
            if (memcmp(pixels, actual, bytes)) {
                fprintf(stderr, "Metal 4 %s frame differs from the Metal 3 UI pixels\n",
                    interpolated ? "generated" : "real");
                abort();
            }
        }
        free(actual);
    }
#endif
}

int main(int argc, const char **argv)
{
    @autoreleasepool {
        if (argc == 4 && !strcmp(argv[1], "--bridge")) {
            void *lib = dlopen(argv[2], RTLD_NOW | RTLD_LOCAL);
            if (!lib) { fprintf(stderr, "%s\n", dlerror()); return 1; }
            uint32_t (**calls)(void *) = dlsym(lib, "__wine_unix_call_funcs");
            assert(calls);
            _Atomic u64 completion = 0, errors = 0, gpu_ns = 0;
            struct {
                u64 abi, ok, completion, errors, gpu_ns, max_buffer, working_set, unified,
                    max_samplers, flags, host_flags;
                char name[64], err[128], cache[512];
            } init = {.abi = strtoull(argv[3], NULL, 10), .completion = (u64)&completion,
                .errors = (u64)&errors, .gpu_ns = (u64)&gpu_ns};
            if (calls[0](&init) || !init.ok) {
                fprintf(stderr, "Bridge initialization: %s\n", init.err);
                return 1;
            }
            struct display_args display = {0};
            assert(calls[30](&display) == 0);
            assert(display.paper_white >= 80 && display.paper_white <= 500);
            size_t page = (size_t)getpagesize();
            void *mapping = mmap(NULL, page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
            assert(mapping != MAP_FAILED);
            struct { u64 at, len, answer, tag; } writable = {.at = (u64)mapping, .len = page};
            assert(calls[31](&writable) == 0 && writable.answer == 1);
            assert(mprotect(mapping, page, PROT_READ) == 0);
            assert(calls[31](&writable) == 0 && writable.answer == 0);
            assert(munmap(mapping, page) == 0);
            struct { u64 len, ok, handle, gpu, cpu; } buffer = {.len = page};
            assert(calls[16](&buffer) == 0 && buffer.ok && buffer.handle);
            struct { u64 handles, count; } batch = {.handles = (u64)&buffer.handle, .count = 1};
            assert(calls[32](&batch) == 0);
            struct mod_ui_input input = {.size = sizeof input};
            struct mod_ui_frame frame = {.size = sizeof frame};
            struct mod_ui_args args = {.op = 1, .input = (u64)&input, .frame = (u64)&frame};
            assert(calls[33](&args) == 0 && args.ok);
            printf("Live bridge ABI %llu: HDR call 30, writable-memory call 31, batch-release call 32 and native UI call 33 passed\n", init.abi);
            return 0;
        }
        device = MTLCreateSystemDefaultDevice();
        assert(device);
#if WINMAC_HAVE_MTL4
        if (@available(macOS 26.0, *)) {
            puts("Checking Metal 4 real and generated presentation pixels against Metal 3");
        } else {
            puts("SKIP: Metal 4 pixel checks require macOS 26");
        }
#else
        puts("SKIP: Metal 4 pixel checks require a macOS 26 SDK");
#endif
        BOOL hdr_test = argc == 2 && !strcmp(argv[1], "--hdr");
        struct display_args display = {0};
        hdr_display(&display);
        layer = [CAMetalLayer layer];
        if (hdr_test) {
            test_format = MTLPixelFormatBGR10A2Unorm;
            hdr_tag_layer(layer);
            assert(layer.pixelFormat == MTLPixelFormatBGR10A2Unorm);
            char error[160] = {0};
            if (!make_mod_ui_pipeline(test_format, error, sizeof error)) {
                fprintf(stderr, "%s\n", error);
                abort();
            }
        }
        uint8_t white[] = {255, 255, 255, 255};
        struct mod_ui_texture texture = {1, 1, 1, 0, white};
        struct mod_ui_vertex vertices[] = {
            {-999, -999, 0, 0, 0},
            {0, 0, 0, 0, 0x800000ff}, {16, 0, 1, 0, 0x800000ff},
            {16, 16, 1, 1, 0x800000ff}, {0, 16, 0, 1, 0x800000ff},
        };
        uint32_t indices[] = {999, 0, 1, 2, 0, 2, 3};
        struct mod_ui_command command = {{4, 4, 12, 12}, 6, 1, 1, 1};
        struct mod_ui_input input = {.size = sizeof input, .width = 16, .height = 16};
        struct mod_ui_frame frame = {.size = sizeof frame, .flags = 1, .vertex_count = 5, .index_count = 7,
            .command_count = 1, .texture_count = 1, .vertices = vertices, .indices = indices,
            .commands = &command, .textures = &texture};
        if (hdr_test) {
            for (unsigned i = 1; i < 5; ++i) vertices[i].color = 0xffffffff;
            submit(&input, &frame);
            uint32_t pixels[16 * 16];
            render((uint8_t *)pixels, 16, 16);
            assert((pixels[0] & 1023) == 1023 && ((pixels[0] >> 20) & 1023) == 0);
            double layer_white = display.paper_white * HDR_LAYER_WHITE / HDR_REFERENCE_WHITE;
            double p = pow(layer_white / 10000.0, 0.1593017578125);
            int white_pq = (int)lround(1023 * pow((0.8359375 + 18.8515625 * p) /
                (1.0 + 18.6875 * p), 78.84375));
            uint32_t center = pixels[8 * 16 + 8];
            for (unsigned shift = 0; shift <= 20; shift += 10)
                assert(abs((int)((center >> shift) & 1023) - white_pq) <= 2);
            puts("Metal UI HDR: BGR10A2 output, SDR-to-PQ paper white and clipping passed");
            return 0;
        }
        submit(&input, &frame);
        uint8_t pixels[32 * 32 * 4];
        render(pixels, 16, 16);
        assert(pixels[0] == 255 && pixels[2] == 0);
        unsigned center = (8 * 16 + 8) * 4;
        assert(abs(pixels[center] - 127) <= 1 && abs(pixels[center + 2] - 128) <= 1);
        render(pixels, 32, 32);
        center = (16 * 32 + 16) * 4;
        assert(abs(pixels[center + 2] - 128) <= 1 && pixels[(7 * 32 + 7) * 4 + 2] == 0);
#if WINMAC_HAVE_MTL4
        if (@available(macOS 26.0, *)) {
            for (unsigned interpolated = 0; interpolated < 2; ++interpolated) {
                white[3] = 255;
                submit(&input, &frame);
                white[3] = 0;
                render_mtl4(pixels, 16, 16, interpolated, &input, &frame);
                assert(abs(pixels[(8 * 16 + 8) * 4 + 2] - 128) <= 1);
                render(pixels, 16, 16);
                assert(pixels[(8 * 16 + 8) * 4 + 2] == 0);
            }
            puts("Metal 4 UI: texture and geometry replacement before GPU commit preserves in-flight frames");
        }
#endif
        white[3] = 0;
        submit(&input, &frame);
        render(pixels, 16, 16);
        assert(pixels[(8 * 16 + 8) * 4 + 2] == 0);
        white[3] = 255;
        frame.flags = 0; // A font upload on the closing frame must survive reopening.
        submit(&input, &frame);
        frame.flags = 1;
        frame.texture_count = 0;
        submit(&input, &frame);
        render(pixels, 16, 16);
        assert(abs(pixels[(8 * 16 + 8) * 4 + 2] - 128) <= 1);
        struct mod_ui_frame retained = {.size = sizeof retained, .flags = 8};
        submit(&input, &retained);
        render(pixels, 16, 16);
        assert(pixels[(8 * 16 + 8) * 4 + 2] == 0);
        retained.flags |= 1;
        submit(&input, &retained);
        render(pixels, 16, 16);
        assert(abs(pixels[(8 * 16 + 8) * 4 + 2] - 128) <= 1);
        struct mod_ui_frame closed = {.size = sizeof closed};
        submit(&input, &closed);
        render(pixels, 16, 16);
        assert(pixels[(8 * 16 + 8) * 4 + 2] == 0);
        puts("Metal UI: blending, scissor, offsets, resize, texture update, retained geometry, close/reopen passed");

        // Optional real trainer frame, exported by the ASI smoke test.
        if (argc == 2) {
            FILE *file = fopen(argv[1], "rb");
            assert(file);
            uint32_t counts[6];
            assert(fread(counts, sizeof counts, 1, file) == 1);
            assert(counts[0] <= 16384 && counts[1] <= 16384 && counts[2] <= 1000000 &&
                counts[3] <= 3000000 && counts[4] <= 16384 && counts[5] <= 64);
            input.width = counts[0]; input.height = counts[1];
            frame = (struct mod_ui_frame){.size = sizeof frame, .flags = 1, .vertex_count = counts[2],
                .index_count = counts[3], .command_count = counts[4], .texture_count = counts[5]};
            void *v = malloc(counts[2] * sizeof(struct mod_ui_vertex));
            void *i = malloc(counts[3] * sizeof(uint32_t));
            void *c = malloc(counts[4] * sizeof(struct mod_ui_command));
            struct mod_ui_texture *textures = calloc(counts[5], sizeof(*textures));
            assert(fread(v, sizeof(struct mod_ui_vertex), counts[2], file) == counts[2]);
            assert(fread(i, sizeof(uint32_t), counts[3], file) == counts[3]);
            assert(fread(c, sizeof(struct mod_ui_command), counts[4], file) == counts[4]);
            for (uint32_t t = 0; t < counts[5]; ++t) {
                assert(fread(&textures[t], 16, 1, file) == 1);
                assert(textures[t].width <= 4096 && textures[t].height <= 4096 && !textures[t].destroy);
                size_t bytes = textures[t].width * textures[t].height * 4;
                void *p = malloc(bytes);
                assert(fread(p, bytes, 1, file) == 1);
                textures[t].pixels = p;
            }
            fclose(file);
            frame.vertices = v; frame.indices = i; frame.commands = c; frame.textures = textures;
            submit(&input, &frame);
            size_t bytes = counts[0] * counts[1] * 4;
            uint8_t *result = malloc(bytes);
            render(result, counts[0], counts[1]);
            size_t changed = 0;
            for (size_t p = 0; p < bytes; p += 4)
                changed += result[p] != 255 || result[p + 1] != 0 || result[p + 2] != 0;
            assert(changed > 10000);
            printf("Real trainer frame: %u vertices, %u commands, %zu rendered pixels\n", counts[2], counts[4], changed);
            for (uint32_t t = 0; t < counts[5]; ++t) free((void *)textures[t].pixels);
            free(textures); free(v); free(i); free(c); free(result);
        }
    }
    return 0;
}
