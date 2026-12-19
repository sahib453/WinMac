// Entries 15 and 16: buffer views and buffers.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// 15: a typed buffer view: a texture buffer of `width` texels of `format`
// over `buffer` from byte `offset` (16-byte aligned), read and written by
// shaders. The converter takes a typed view's heap entry as {address,
// the texture buffer's resource id, length}; it applies no element offset
// of its own, so the view starts where the title's does.
struct buffer_view_args { u64 buffer, offset, width, format, bytes_per_texel, ok, handle, resource_id; };
static NTSTATUS make_buffer_view(void *p)
{
    struct buffer_view_args *a = p;
    @autoreleasepool {
        id<MTLBuffer> b = OBJ(a->buffer);
        MTLTextureUsage usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        const MTLTextureUsage kAtomic = (MTLTextureUsage)0x20;
        if (@available(macOS 14.0, *)) {
            if (format_supports_shader_atomic((MTLPixelFormat)a->format))
                usage |= kAtomic;
        }
        MTLTextureDescriptor *d = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:(MTLPixelFormat)a->format
                                                                                         width:a->width
                                                                               resourceOptions:b.resourceOptions
                                                                                         usage:usage];
        id<MTLTexture> t = [b newTextureWithDescriptor:d offset:a->offset bytesPerRow:a->width * a->bytes_per_texel];
        if (!t && (usage & kAtomic)) {
            d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            t = [b newTextureWithDescriptor:d offset:a->offset bytesPerRow:a->width * a->bytes_per_texel];
        }
        if (!t) return 0;
        a->resource_id = t.gpuResourceID._impl;
        a->handle = hand_out(t);
        a->ok = 1;
    }
    return 0;
}

// Shared buffer heap pool for PhysicalHeap sections, staging chunks, and
// shadow slabs <= 32 MiB (64 KiB aligned). Smaller buffer heaps fragment
// less and empty out sooner when pager steps or idle staging chunks are
// released. WINMAC_METAL_BUF_HEAP_MB overrides (default 256, clamped 32..256).
static const NSUInteger BUF_HEAP_MAX_ALLOC = 32ull << 20;
static NSUInteger buf_heap_bytes(void)
{
    static NSUInteger v;
    if (!v) {
        const char *e = getenv("WINMAC_METAL_BUF_HEAP_MB");
        int mb = e ? atoi(e) : 256;
        if (mb <= 0) mb = 256;
        v = (NSUInteger)(mb < 32 ? 32 : mb > 256 ? 256 : mb) << 20;
    }
    return v;
}

// 16: allocates a shared, untracked Metal buffer of `len` bytes (zeroed) for
// backing a physical-page section, made resident (directly or via its heap).
// With `ok` 2 on the way in (WINMAC_METAL_ALIAS_LAZY, as call 4 has it for wraps): a buffer of its own, in no
// heap and not resident, so that a page of it nothing writes does not exist; call 17 makes it resident.
// With ok=3 the GPU writes all consumed bytes before use. Older bridges
// treat this as an ordinary resident buffer and still clear it.
struct new_buffer_args { u64 len, ok, handle, gpu, cpu; };
static NTSTATUS make_buffer(void *p)
{
    struct new_buffer_args *a = p;
    @autoreleasepool {
        if (a->len == 0) return 0;
        int deferred = a->ok == 2;
        int blit_scratch = a->ok == 3;
        a->ok = 0;
        MTLResourceOptions opts = MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked;
        id<MTLBuffer> b = nil;
        int pooled = 0;
        // Suballocate 64 KiB-multiple sections up to 32 MiB from shared heaps
        // (256 MiB default, configurable via WINMAC_METAL_BUF_HEAP_MB); verify
        // 16 KiB page alignment required by mach_vm_remap.
        if (!deferred && a->len <= BUF_HEAP_MAX_ALLOC && (a->len & 0xffffull) == 0) {
            NSUInteger heap_bytes = buf_heap_bytes();
            MTLSizeAndAlign sa = [device heapBufferSizeAndAlignWithLength:a->len options:opts];
            if (sa.size > 0 && sa.size <= heap_bytes) {
                os_unfair_lock_lock(&buf_heap_lock);
                if (!buf_heaps) buf_heaps = [NSMutableArray new];
                NSUInteger count = buf_heaps.count;
                for (NSUInteger k = 0; k < count; k++) {
                    id<MTLHeap> h = buf_heaps[k];
                    if ([h maxAvailableSizeWithAlignment:sa.align] >= sa.size) {
                        id<MTLBuffer> cand = [h newBufferWithLength:a->len options:opts];
                        if (cand && ((uintptr_t)cand.contents & 0x3fffull) == 0) {
                            b = cand;
                            pooled = 1;
                            break;
                        }
                    }
                }
                if (!b) {
                    { NSUInteger kp[3]; keep_heaps(kp); prune_heap_pool_locked(buf_heaps, kp[2]); }
                    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
                    hd.type = MTLHeapTypeAutomatic;
                    hd.storageMode = MTLStorageModeShared;
                    hd.cpuCacheMode = MTLCPUCacheModeDefaultCache;
                    hd.hazardTrackingMode = MTLHazardTrackingModeUntracked;
                    hd.size = heap_bytes;
                    id<MTLHeap> h = [device newHeapWithDescriptor:hd];
                    if (h) {
                        make_resident(h);
                        [buf_heaps addObject:h];
                        id<MTLBuffer> cand = [h newBufferWithLength:a->len options:opts];
                        if (cand && ((uintptr_t)cand.contents & 0x3fffull) == 0) {
                            b = cand;
                            pooled = 1;
                        }
                    }
                }
                os_unfair_lock_unlock(&buf_heap_lock);
            }
        }
        if (pooled) {
            // Reused heap regions are not guaranteed zeroed by Metal.
            if (!blit_scratch) memset(b.contents, 0, a->len);
        } else {
            b = [device newBufferWithLength:a->len options:opts];
            if (!b) return 0;
            atomic_fetch_add(&mem_buf, (long long)a->len);
            if (!deferred) make_resident(b);
        }
        a->handle = hand_out(b);
        a->gpu = b.gpuAddress;
        a->cpu = (u64)(uintptr_t)b.contents;
        a->ok = 1;
    }
    return 0;
}
