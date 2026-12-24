// Native mod UI, included by metal-bridge.sh. All GPU buffers are copied during
// entry 31; retained presentation command buffers keep old resources alive.
struct mod_ui_input {
    uint32_t size, flags;
    float width, height, dt, mouse_x, mouse_y, wheel_x, wheel_y;
    uint32_t pad_buttons;
    float left_x, left_y, right_x, right_y, left_trigger, right_trigger;
    uint32_t mouse_buttons, text_count;
    uint8_t keys[256];
    uint32_t text[32];
};
struct mod_ui_vertex { float x, y, u, v; uint32_t color; };
struct mod_ui_command { float clip[4]; uint32_t count, index_offset, vertex_offset, texture; };
struct mod_ui_texture { uint32_t id, width, height, destroy; const uint8_t *pixels; };
struct mod_ui_frame {
    uint32_t size, flags, vertex_count, index_count, command_count, texture_count;
    const struct mod_ui_vertex *vertices;
    const uint32_t *indices;
    const struct mod_ui_command *commands;
    const struct mod_ui_texture *textures;
    char error[160];
};
struct mod_ui_args { u64 op, input, frame, capture, ok; char error[160]; };
_Static_assert(sizeof(struct mod_ui_input) == 456, "UI input ABI");
_Static_assert(offsetof(struct mod_ui_input, text) == 328, "UI text ABI");
_Static_assert(sizeof(struct mod_ui_vertex) == 20, "UI vertex ABI");
_Static_assert(sizeof(struct mod_ui_command) == 32, "UI command ABI");
_Static_assert(sizeof(struct mod_ui_texture) == 24, "UI texture ABI");
_Static_assert(sizeof(struct mod_ui_frame) == 216, "UI frame ABI");

static os_unfair_lock mod_ui_input_lock = OS_UNFAIR_LOCK_INIT;
static struct mod_ui_input mod_ui_hardware;
static _Atomic int mod_ui_refresh_pending;
static int mod_ui_monitor_installed, mod_ui_restore_mouse;
static uint32_t mod_ui_pressed;
static os_unfair_lock mod_ui_draw_lock = OS_UNFAIR_LOCK_INIT;
static id<MTLRenderPipelineState> mod_ui_pipeline;
static id<MTLBuffer> mod_ui_vertices, mod_ui_indices;
static id<MTLBuffer> mod_ui_size;
static id<MTLResidencySet> mod_ui_residency;
static NSData *mod_ui_commands;
static NSMutableDictionary<NSNumber *, id<MTLTexture>> *mod_ui_textures;
static float mod_ui_width, mod_ui_height;
static int mod_ui_visible;

static void mod_ui_refresh_main(void)
{
    NSView *view = (__bridge NSView *)metal_view;
    if (![view isKindOfClass:[NSView class]]) return;
    NSWindow *win = view.window;
    BOOL focused = NSApp.active && win.keyWindow;
    BOOL capture = focused && atomic_load(&mod_ui_capture);
    if (capture && mouse_captured) {
        mod_ui_restore_mouse = 1;
        set_mouse_captured_main(0);
    } else if (!capture && mod_ui_restore_mouse) {
        mod_ui_restore_mouse = 0;
        if (focused) set_mouse_captured_main(1);
    }
    NSPoint p = [view convertPoint:win.mouseLocationOutsideOfEventStream fromView:nil];
    NSRect b = view.bounds;
    CGSize size = layer.drawableSize;
    os_unfair_lock_lock(&mod_ui_input_lock);
    mod_ui_hardware.flags = (focused ? 1u : 0u) | ((size.width > 0 && size.height > 0) ? 4u : 0u);
    mod_ui_hardware.width = (float)size.width;
    mod_ui_hardware.height = (float)size.height;
    mod_ui_hardware.mouse_x = b.size.width > 0 ? (p.x - b.origin.x) * size.width / b.size.width : -1;
    mod_ui_hardware.mouse_y = b.size.height > 0 ?
        (view.flipped ? p.y - b.origin.y : NSMaxY(b) - p.y) * size.height / b.size.height : -1;
    mod_ui_hardware.mouse_buttons = focused ? (uint32_t)NSEvent.pressedMouseButtons & 31u : 0;
    if (!focused) {
        mod_ui_pressed = 0;
        mod_ui_hardware.text_count = 0;
        mod_ui_hardware.wheel_x = mod_ui_hardware.wheel_y = 0;
    }
    os_unfair_lock_unlock(&mod_ui_input_lock);
}

static void install_mod_ui_main(void)
{
    if (mod_ui_monitor_installed) return;
    mod_ui_monitor_installed = 1;
    NSEventMask mask = NSEventMaskKeyDown | NSEventMaskScrollWheel |
        NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown;
    [NSEvent addLocalMonitorForEventsMatchingMask:mask handler:^NSEvent *(NSEvent *event) {
        NSView *view = (__bridge NSView *)metal_view;
        if (![view isKindOfClass:[NSView class]] || event.window != view.window ||
            !view.window.keyWindow || !atomic_load(&mod_ui_capture)) return event;
        os_unfair_lock_lock(&mod_ui_input_lock);
        if (event.type == NSEventTypeScrollWheel) {
            float scale = event.hasPreciseScrollingDeltas ? 0.1f : 1.f;
            mod_ui_hardware.wheel_x += event.scrollingDeltaX * scale;
            mod_ui_hardware.wheel_y += event.scrollingDeltaY * scale;
        } else if (event.type == NSEventTypeKeyDown &&
                   !(event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl))) {
            NSString *text = event.characters;
            for (NSUInteger i = 0; i < text.length && mod_ui_hardware.text_count < 32; ++i) {
                uint32_t c = [text characterAtIndex:i];
                if (c >= 0xd800 && c <= 0xdbff && i + 1 < text.length) {
                    uint32_t low = [text characterAtIndex:i + 1];
                    if (low >= 0xdc00 && low <= 0xdfff) { c = 0x10000 + ((c - 0xd800) << 10) + low - 0xdc00; ++i; }
                }
                if (c >= 32 && !(c >= 0xd800 && c <= 0xdfff) && !(c >= 0xf700 && c <= 0xf8ff))
                    mod_ui_hardware.text[mod_ui_hardware.text_count++] = c;
            }
        } else if (event.type == NSEventTypeLeftMouseDown || event.type == NSEventTypeRightMouseDown ||
                   event.type == NSEventTypeOtherMouseDown) {
            if (event.buttonNumber < 5) mod_ui_pressed |= 1u << event.buttonNumber;
        }
        os_unfair_lock_unlock(&mod_ui_input_lock);
        return event;
    }];
    mod_ui_refresh_main();
}

static BOOL make_mod_ui_pipeline(MTLPixelFormat format, char *error, size_t capacity)
{
    if (mod_ui_pipeline) return YES;
    NSString *source =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        @"#ifndef WINMAC_OUT_COLOUR\n#define out_colour(c) (c)\n#endif\n"
        @"struct In { packed_float2 p; packed_float2 uv; uint color; };\n"
        @"struct Out { float4 p [[position]]; float2 uv; float4 color; };\n"
        @"vertex Out ui_v(uint id [[vertex_id]], const device In *v [[buffer(0)]],"
        @" constant float2 &size [[buffer(1)]]) { Out o; In a=v[id];"
        @" o.p=float4(float2(a.p)/size*float2(2,-2)+float2(-1,1),0,1); o.uv=a.uv;"
        @" o.color=float4(a.color&255,(a.color>>8)&255,(a.color>>16)&255,a.color>>24)/255.; return o; }\n"
        @"fragment float4 ui_f(Out v [[stage_in]], texture2d<float> t [[texture(0)]]) {"
        @" constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);"
        @" float4 c=v.color*t.sample(s,v.uv); return float4(out_colour(c.rgb),c.a); }\n";
    NSError *e = nil;
    id<MTLLibrary> lib = format == MTLPixelFormatBGR10A2Unorm ? hdr_library(source, 1, &e) :
        [device newLibraryWithSource:source options:nil error:&e];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"ui_v"];
    d.fragmentFunction = [lib newFunctionWithName:@"ui_f"];
    d.colorAttachments[0].pixelFormat = format;
    d.colorAttachments[0].blendingEnabled = YES;
    d.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    d.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    d.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
    d.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    if (lib) mod_ui_pipeline = [device newRenderPipelineStateWithDescriptor:d error:&e];
    if (!mod_ui_pipeline) snprintf(error, capacity, "UI pipeline: %s", e.localizedDescription.UTF8String ?: "no Metal library");
    return mod_ui_pipeline != nil;
}

static NTSTATUS mod_ui(void *pointer)
{
    struct mod_ui_args *a = pointer;
    struct mod_ui_input *input = (void *)(uintptr_t)a->input;
    a->ok = 0;
    if (!input || input->size != sizeof(*input)) { SAY(a->error, "invalid UI input ABI"); return 0; }
    atomic_store(&mod_ui_capture, a->capture != 0);
    if (!atomic_exchange(&mod_ui_refresh_pending, 1)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            install_mod_ui_main();
            mod_ui_refresh_main();
            atomic_store(&mod_ui_refresh_pending, 0);
        });
    }
    if (a->op == 0) {
        os_unfair_lock_lock(&mod_ui_input_lock);
        input->flags = mod_ui_hardware.flags;
        input->width = mod_ui_hardware.width; input->height = mod_ui_hardware.height;
        input->mouse_x = mod_ui_hardware.mouse_x; input->mouse_y = mod_ui_hardware.mouse_y;
        input->wheel_x = mod_ui_hardware.wheel_x; input->wheel_y = mod_ui_hardware.wheel_y;
        input->mouse_buttons = mod_ui_hardware.mouse_buttons | mod_ui_pressed;
        input->text_count = mod_ui_hardware.text_count;
        memcpy(input->text, mod_ui_hardware.text, sizeof(input->text));
        mod_ui_pressed = mod_ui_hardware.text_count = 0;
        mod_ui_hardware.wheel_x = mod_ui_hardware.wheel_y = 0;
        os_unfair_lock_unlock(&mod_ui_input_lock);
        a->ok = 1;
        return 0;
    }
    struct mod_ui_frame *f = (void *)(uintptr_t)a->frame;
    if (a->op != 1 || !f || f->size != sizeof(*f) ||
        f->vertex_count > 1000000 || f->index_count > 3000000 || f->command_count > 16384 || f->texture_count > 64) {
        SAY(a->error, "invalid UI draw ABI"); return 0;
    }
    @autoreleasepool {
        os_unfair_lock_lock(&mod_ui_draw_lock);
        if (f->flags & 8) {
            mod_ui_visible = (f->flags & 1) != 0;
            a->ok = 1;
            os_unfair_lock_unlock(&mod_ui_draw_lock);
            return 0;
        }
        if (!(f->flags & 1) && !f->texture_count) {
            mod_ui_visible = 0;
            mod_ui_vertices = nil; mod_ui_indices = nil; mod_ui_commands = nil;
            mod_ui_size = nil; mod_ui_residency = nil;
            a->ok = 1;
            os_unfair_lock_unlock(&mod_ui_draw_lock);
            return 0;
        }
        if (!device || !isfinite(input->width) || !isfinite(input->height) ||
            input->width <= 0 || input->height <= 0 ||
            !make_mod_ui_pipeline(hdr_present_format(), a->error, sizeof a->error)) {
            if (!a->error[0]) SAY(a->error, "UI has no drawable or Metal device");
            os_unfair_lock_unlock(&mod_ui_draw_lock);
            return 0;
        }
        NSMutableDictionary *textures = mod_ui_textures ? [mod_ui_textures mutableCopy] : [NSMutableDictionary new];
        for (uint32_t i = 0; i < f->texture_count; ++i) {
            const struct mod_ui_texture *t = &f->textures[i];
            if (t->destroy) { [textures removeObjectForKey:@(t->id)]; continue; }
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                width:t->width height:t->height mipmapped:NO];
            d.storageMode = MTLStorageModeShared; d.usage = MTLTextureUsageShaderRead;
            id<MTLTexture> tex = [device newTextureWithDescriptor:d];
            if (!tex) { SAY(a->error, "UI texture allocation failed"); break; }
            [tex replaceRegion:MTLRegionMake2D(0, 0, t->width, t->height) mipmapLevel:0 withBytes:t->pixels bytesPerRow:t->width * 4];
            textures[@(t->id)] = tex;
        }
        id<MTLBuffer> vertices = f->vertex_count ? [device newBufferWithBytes:f->vertices
            length:f->vertex_count * sizeof(*f->vertices) options:MTLResourceStorageModeShared] : nil;
        id<MTLBuffer> indices = f->index_count ? [device newBufferWithBytes:f->indices
            length:f->index_count * sizeof(*f->indices) options:MTLResourceStorageModeShared] : nil;
        if ((f->vertex_count && !vertices) || (f->index_count && !indices)) SAY(a->error, "UI geometry allocation failed");
        float size[2] = {input->width, input->height};
        id<MTLBuffer> size_buffer = [device newBufferWithBytes:size length:sizeof size options:MTLResourceStorageModeShared];
        NSError *error = nil;
        MTLResidencySetDescriptor *rd = [MTLResidencySetDescriptor new];
        rd.initialCapacity = textures.count + 3;
        id<MTLResidencySet> resident = [device newResidencySetWithDescriptor:rd error:&error];
        if (!size_buffer || !resident) {
            snprintf(a->error, sizeof a->error, "UI resource allocation failed: %s",
                error.localizedDescription.UTF8String ?: "no size buffer or residency set");
        }
        if (!a->error[0]) {
            if (vertices) [resident addAllocation:vertices];
            if (indices) [resident addAllocation:indices];
            [resident addAllocation:size_buffer];
            for (id<MTLTexture> texture in textures.allValues) [resident addAllocation:texture];
            [resident commit];
            mod_ui_vertices = vertices; mod_ui_indices = indices; mod_ui_textures = textures;
            mod_ui_size = size_buffer; mod_ui_residency = resident;
            mod_ui_commands = [NSData dataWithBytes:f->commands length:f->command_count * sizeof(*f->commands)];
            mod_ui_width = input->width; mod_ui_height = input->height;
            mod_ui_visible = (f->flags & 1) != 0; a->ok = 1;
        }
        os_unfair_lock_unlock(&mod_ui_draw_lock);
    }
    return 0;
}

static MTLScissorRect mod_ui_scissor(const struct mod_ui_command *c, NSUInteger width, NSUInteger height)
{
    double sx = width / (double)mod_ui_width, sy = height / (double)mod_ui_height;
    NSUInteger x = (NSUInteger)fmax(0, fmin(width, floor(c->clip[0] * sx)));
    NSUInteger y = (NSUInteger)fmax(0, fmin(height, floor(c->clip[1] * sy)));
    NSUInteger r = (NSUInteger)fmax(0, fmin(width, ceil(c->clip[2] * sx)));
    NSUInteger b = (NSUInteger)fmax(0, fmin(height, ceil(c->clip[3] * sy)));
    return (MTLScissorRect){x, y, r > x ? r - x : 0, b > y ? b - y : 0};
}

static void draw_mod_ui(id<MTLRenderCommandEncoder> encoder, NSUInteger width, NSUInteger height)
{
    os_unfair_lock_lock(&mod_ui_draw_lock);
    if (mod_ui_visible && mod_ui_pipeline && mod_ui_vertices && mod_ui_indices && width && height) {
        float size[2] = {mod_ui_width, mod_ui_height};
        [encoder setViewport:(MTLViewport){0, 0, width, height, 0, 1}];
        [encoder setRenderPipelineState:mod_ui_pipeline];
        [encoder setCullMode:MTLCullModeNone];
        [encoder setVertexBuffer:mod_ui_vertices offset:0 atIndex:0];
        [encoder setVertexBytes:size length:sizeof size atIndex:1];
        const struct mod_ui_command *commands = mod_ui_commands.bytes;
        for (NSUInteger i = 0; i < mod_ui_commands.length / sizeof(*commands); ++i) {
            const struct mod_ui_command *c = &commands[i];
            MTLScissorRect clip = mod_ui_scissor(c, width, height);
            if (!clip.width || !clip.height) continue;
            [encoder setScissorRect:clip];
            [encoder setFragmentTexture:mod_ui_textures[@(c->texture)] atIndex:0];
            [encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:c->count indexType:MTLIndexTypeUInt32
                indexBuffer:mod_ui_indices indexBufferOffset:c->index_offset * sizeof(uint32_t)
                instanceCount:1 baseVertex:c->vertex_offset baseInstance:0];
        }
        [encoder setScissorRect:(MTLScissorRect){0, 0, width, height}];
    }
    os_unfair_lock_unlock(&mod_ui_draw_lock);
}

#if WINMAC_HAVE_MTL4
static void draw_mod_ui_mtl4(
    id<MTL4CommandBuffer> commands, id<MTL4RenderCommandEncoder> encoder,
    id<MTL4ArgumentTable> at_v, id<MTL4ArgumentTable> at_f,
    NSUInteger width, NSUInteger height, NSMutableArray *retain) API_AVAILABLE(macos(26.0))
{
    os_unfair_lock_lock(&mod_ui_draw_lock);
    if (mod_ui_visible && mod_ui_pipeline && mod_ui_vertices && mod_ui_indices && width && height) {
        // Each submission's immutable resources must outlive both real and generated GPU frames.
        [commands useResidencySet:mod_ui_residency];
        [retain addObject:mod_ui_residency];
        [retain addObject:mod_ui_vertices];
        [retain addObject:mod_ui_indices];
        [retain addObject:mod_ui_size];
        [retain addObject:mod_ui_textures];
        [encoder setViewport:(MTLViewport){0, 0, width, height, 0, 1}];
        [encoder setRenderPipelineState:mod_ui_pipeline];
        [encoder setCullMode:MTLCullModeNone];
        [encoder setArgumentTable:at_v atStages:MTLRenderStageVertex];
        [encoder setArgumentTable:at_f atStages:MTLRenderStageFragment];
        [at_v setAddress:mod_ui_vertices.gpuAddress atIndex:0];
        [at_v setAddress:mod_ui_size.gpuAddress atIndex:1];
        const struct mod_ui_command *draws = mod_ui_commands.bytes;
        for (NSUInteger i = 0; i < mod_ui_commands.length / sizeof(*draws); ++i) {
            const struct mod_ui_command *c = &draws[i];
            MTLScissorRect clip = mod_ui_scissor(c, width, height);
            if (!clip.width || !clip.height) continue;
            [encoder setScissorRect:clip];
            [at_f setTexture:mod_ui_textures[@(c->texture)].gpuResourceID atIndex:0];
            NSUInteger offset = c->index_offset * sizeof(uint32_t);
            [encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:c->count indexType:MTLIndexTypeUInt32
                indexBuffer:mod_ui_indices.gpuAddress + offset indexBufferLength:mod_ui_indices.length - offset
                instanceCount:1 baseVertex:c->vertex_offset baseInstance:0];
        }
        [encoder setScissorRect:(MTLScissorRect){0, 0, width, height}];
    }
    os_unfair_lock_unlock(&mod_ui_draw_lock);
}
#endif
