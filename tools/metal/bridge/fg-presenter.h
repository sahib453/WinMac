// Included before present(): fixed-refresh FG composes into two reusable pairs of textures.
// One serial worker acquires drawables in order, after the corresponding composition has been submitted.
#pragma once

typedef BOOL (^PresenterReady)(void);
struct PresenterFrame {
    __strong id<MTLTexture> real, made;
};

static dispatch_queue_t presenter_worker;
static dispatch_semaphore_t presenter_slots;
static id<MTLCommandQueue> presenter_queue;
static unsigned presenter_next;
static BOOL presenter_active;
static PresenterFrame presenter_frames[PRESENTER_SLOTS];

static void presenter_drain(void)
{
    if (presenter_active) dispatch_sync(presenter_worker, ^{});
    presenter_active = NO;
}

static id<MTLTexture> presenter_texture(id<MTLTexture> old, NSUInteger w, NSUInteger h, MTLPixelFormat format)
{
    if (old.width == w && old.height == h && old.pixelFormat == format) return old;
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                   width:w
                                                                                  height:h
                                                                               mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    // The slot is explicitly synchronized across queues by the producer and worker.
    desc.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return [device newTextureWithDescriptor:desc];
}

static PresenterFrame *presenter_acquire(BOOL want_made)
{
    u64 size = atomic_load(&presenter_size);
    if (!size) return NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        presenter_queue = [device newCommandQueue];
        presenter_worker = dispatch_queue_create("winmac.fg-present", DISPATCH_QUEUE_SERIAL);
        presenter_slots = dispatch_semaphore_create(PRESENTER_SLOTS);
    });
    if (!presenter_queue) return NULL;
    dispatch_semaphore_wait(presenter_slots, DISPATCH_TIME_FOREVER);
    PresenterFrame *slot = &presenter_frames[presenter_next];
    NSUInteger w = size >> 32, h = (uint32_t)size;
    MTLPixelFormat format = hdr_present_format();
    // MTL4 requires explicit residency. A slot's old textures have no GPU users once it is acquired.
    id<MTLTexture> real = presenter_texture(slot->real, w, h, format);
    id<MTLTexture> made = want_made ? presenter_texture(slot->made, w, h, format) : slot->made;
    if (!real || (want_made && !made)) {
        dispatch_semaphore_signal(presenter_slots);
        return NULL;
    }
    if (slot->real != real || slot->made != made) {
        if (slot->real != real) {
            if (slot->real) unresident(slot->real);
            make_resident(real);
            slot->real = real;
        }
        if (slot->made != made) {
            if (slot->made) unresident(slot->made);
            make_resident(made);
            slot->made = made;
        }
        os_unfair_lock_lock(&residency_lock);
        drain_pending_residency();
        if (residency_dirty) { pace_residency(residency); if (keep_ms() || detach_on()) keep_resident(); residency_dirty = 0; }
        os_unfair_lock_unlock(&residency_lock);
    }
    presenter_next = presenter_next_slot(presenter_next);
    if (!presenter_active)
        fprintf(stderr, "winmac_metal: fixed-refresh frame generation presenter active (%u slots)\n", PRESENTER_SLOTS);
    presenter_active = YES;
    return slot;
}

static id<MTLCommandBuffer> presenter_show(id<MTLTexture> picture, id<MTLRenderPipelineState> copy,
                                           double hold, u64 frame, int made)
{
    id<CAMetalDrawable> drawable = [layer nextDrawable];
    if (!drawable || drawable.texture.pixelFormat != picture.pixelFormat) return nil;
    id<MTLCommandBuffer> cb = [presenter_queue commandBuffer];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = drawable.texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
    if (!enc) return nil;
    [enc setRenderPipelineState:copy];
    [enc setFragmentTexture:picture atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    if (frame) pace_display(drawable, frame, made);
    if (hold > 0) [cb presentDrawable:drawable afterMinimumDuration:hold];
    else [cb presentDrawable:drawable];
    [cb commit];
    return cb;
}

static void presenter_send(PresenterFrame *slot, PresenterReady made_ready, PresenterReady real_ready,
                           id<MTLRenderPipelineState> copy, double hold, u64 frame)
{
    id<MTLTexture> made = slot->made, real = slot->real;
    dispatch_async(presenter_worker, ^{
        @autoreleasepool {
            id<MTLCommandBuffer> generated = nil, rendered = nil;
            if (made_ready && made_ready() && real_ready) {
                generated = presenter_show(made, copy, 0, frame, 1);
                if (generated) fg_note_shown();
            }
            if (real_ready && real_ready())
                rendered = presenter_show(real, copy, generated ? hold : 0, frame, 0);
            [generated waitUntilCompleted];
            [rendered waitUntilCompleted];
            dispatch_semaphore_signal(presenter_slots);
        }
    });
}

static PresenterReady presenter_m3_ready(id<MTLCommandBuffer> cb)
{
    if (!cb) return nil;
    return ^{
        [cb waitUntilCompleted];
        return (BOOL)(cb.status == MTLCommandBufferStatusCompleted);
    };
}
