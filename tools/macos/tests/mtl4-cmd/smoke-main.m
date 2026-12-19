static u64 f32_bits(float v) { uint32_t u = 0; memcpy(&u, &v, 4); return (u64)u; }

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 2) return 2;
        void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
        if (!lib) { fprintf(stderr, "dlopen failed: %s\n", dlerror()); return 3; }
        uint32_t (**calls)(void *) = dlsym(lib, "__wine_unix_call_funcs");
        if (!calls) { fprintf(stderr, "missing __wine_unix_call_funcs\n"); return 4; }

        _Atomic u64 comp = 0, errs = 0, gpu_ns = 0;
        struct init_args ia;
        memset(&ia, 0, sizeof(ia));
        ia.abi = ABI;
        ia.completion = (u64)(uintptr_t)&comp;
        ia.errors = (u64)(uintptr_t)&errs;
        ia.gpu_ns = (u64)(uintptr_t)&gpu_ns;
        if (calls[0](&ia) || !ia.ok) {
            fprintf(stderr, "init failed: %s\n", ia.err);
            return 5;
        }

        // Create two 64 KiB shared buffers (A and B) and one 64 KiB readback buffer (C).
        struct new_buffer_args ba = { .len = 65536 }, bb = { .len = 65536 }, bc = { .len = 65536 };
        if (calls[16](&ba) || !ba.ok || calls[16](&bb) || !bb.ok || calls[16](&bc) || !bc.ok) {
            fprintf(stderr, "make_buffer failed\n");
            return 6;
        }
        memset((void *)(uintptr_t)ba.cpu, 0, 65536);
        memset((void *)(uintptr_t)bb.cpu, 0, 65536);
        memset((void *)(uintptr_t)bc.cpu, 0, 65536);

        // Create 2D RGBA8Unorm textures: t_src, t_dst, t_msaa (4x), t_res (1x).
        // MTLTextureType2D = 2, MTLTextureType2DMultisample = 4, MTLPixelFormatRGBA8Unorm = 70
        // Usage: ShaderRead(1) | ShaderWrite(2) | RenderTarget(4) = 7; storage: Private = 2
        struct texture_args t_src = { .type = 2, .format = 70, .width = 16, .height = 16, .depth = 1, .layers = 1, .levels = 1, .samples = 1, .usage = 7, .storage = 2 };
        struct texture_args t_dst = t_src;
        struct texture_args t_msaa = { .type = 4, .format = 70, .width = 16, .height = 16, .depth = 1, .layers = 1, .levels = 1, .samples = 4, .usage = 4, .storage = 2 };
        struct texture_args t_res = { .type = 2, .format = 70, .width = 16, .height = 16, .depth = 1, .layers = 1, .levels = 1, .samples = 1, .usage = 5, .storage = 2 };
        if (calls[9](&t_src) || !t_src.ok || calls[9](&t_dst) || !t_dst.ok
            || calls[9](&t_msaa) || !t_msaa.ok || calls[9](&t_res) || !t_res.ok) {
            fprintf(stderr, "make_texture failed\n");
            return 7;
        }

        // Stream 1: K_FILL(A, 0x5A), K_COPY(A->B), K_CLEAR_UAV(mode 0 buf B[256..512] = 0x11223344),
        //           K_BARRIER, K_UPLOAD(A->t_src), K_COPY_TEXTURE(t_src->t_dst),
        //           K_CLEAR_RECT(t_dst [0..8, 0..8] = (1,0,0,1)), K_DRAIN(1),
        //           K_DOWNLOAD(t_dst -> C[0..]),
        //           K_PASS(t_msaa clear green) + K_END_PASS + K_RESOLVE(t_msaa->t_res) + K_DOWNLOAD(t_res -> C[4096..]).
        u64 s[512];
        u64 n = 0;
        // K_FILL = 4, len 5
        s[n++] = 4ull | (5ull << 16); s[n++] = ba.handle; s[n++] = 0; s[n++] = 4096; s[n++] = 0x5A;
        // K_COPY = 3, len 6 (A[0..1024] -> B[0..1024])
        s[n++] = 3ull | (6ull << 16); s[n++] = ba.handle; s[n++] = 0; s[n++] = bb.handle; s[n++] = 0; s[n++] = 1024;
        // K_CLEAR_UAV = 25, len 8 (mode 0 buffer B, off 256, 64 dwords = 0x11223344)
        s[n++] = 25ull | (8ull << 16); s[n++] = 0; s[n++] = bb.handle; s[n++] = 256; s[n++] = 64; s[n++] = 0; s[n++] = 0x11223344ull; s[n++] = 0;
        // K_BARRIER = 2, len 1
        s[n++] = 2ull | (1ull << 16);
        // K_UPLOAD = 17, len 14 (A -> t_src, 16x16 RGBA8, bpr=256, bpi=4096)
        s[n++] = 17ull | (14ull << 16);
        s[n++] = ba.handle; s[n++] = 0; s[n++] = 256; s[n++] = 4096;
        s[n++] = t_src.handle; s[n++] = 0; s[n++] = 0;
        s[n++] = 0; s[n++] = 0; s[n++] = 0;
        s[n++] = 16; s[n++] = 16; s[n++] = 1;
        // K_COPY_TEXTURE = 20, len 16 (t_src -> t_dst)
        s[n++] = 20ull | (16ull << 16);
        s[n++] = t_src.handle; s[n++] = 0; s[n++] = 0; s[n++] = 0; s[n++] = 0; s[n++] = 0;
        s[n++] = 16; s[n++] = 16; s[n++] = 1;
        s[n++] = t_dst.handle; s[n++] = 0; s[n++] = 0; s[n++] = 0; s[n++] = 0; s[n++] = 0;
        // K_CLEAR_RECT = 44, len 10 (t_dst [0..8, 0..8] float (1.0, 0.0, 0.0, 1.0))
        s[n++] = 44ull | (10ull << 16);
        s[n++] = t_dst.handle; s[n++] = 0; s[n++] = 0; s[n++] = 1; s[n++] = 0;
        s[n++] = 0; s[n++] = 8ull | (8ull << 32);
        s[n++] = f32_bits(1.0f) | (f32_bits(0.0f) << 32);
        s[n++] = f32_bits(0.0f) | (f32_bits(1.0f) << 32);
        // K_DRAIN = 42, len 2 (wait_cpu = 1)
        s[n++] = 42ull | (2ull << 16); s[n++] = 1;
        // K_DOWNLOAD = 18, len 14 (t_dst -> C[0..4096])
        s[n++] = 18ull | (14ull << 16);
        s[n++] = t_dst.handle; s[n++] = 0; s[n++] = 0;
        s[n++] = 0; s[n++] = 0; s[n++] = 0;
        s[n++] = 16; s[n++] = 16; s[n++] = 1;
        s[n++] = bc.handle; s[n++] = 0; s[n++] = 256; s[n++] = 4096;
        // K_PASS = 5, len 53 (clear t_msaa to (0, 1, 0, 1))
        u64 pass_at = n;
        s[n++] = 5ull | (53ull << 16);
        memset(&s[n], 0, 52 * sizeof(u64));
        s[pass_at + 1] = t_msaa.handle;
        s[pass_at + 2] = 0;
        s[pass_at + 3] = 1ull | (0ull << 8); // Clear | Store
        s[pass_at + 4] = f32_bits(0.0f) | (f32_bits(1.0f) << 32);
        s[pass_at + 5] = f32_bits(0.0f) | (f32_bits(1.0f) << 32);
        s[pass_at + 49] = 16; s[pass_at + 50] = 16; s[pass_at + 51] = 4; s[pass_at + 52] = 1;
        n += 52;
        // K_END_PASS = 6, len 1
        s[n++] = 6ull | (1ull << 16);
        // K_RESOLVE = 43, len 7 (t_msaa -> t_res)
        s[n++] = 43ull | (7ull << 16);
        s[n++] = t_msaa.handle; s[n++] = 0; s[n++] = 0;
        s[n++] = t_res.handle; s[n++] = 0; s[n++] = 0;
        // K_DOWNLOAD = 18, len 14 (t_res -> C[4096..8192])
        s[n++] = 18ull | (14ull << 16);
        s[n++] = t_res.handle; s[n++] = 0; s[n++] = 0;
        s[n++] = 0; s[n++] = 0; s[n++] = 0;
        s[n++] = 16; s[n++] = 16; s[n++] = 1;
        s[n++] = bc.handle; s[n++] = 4096; s[n++] = 256; s[n++] = 4096;

        struct submit_args sa = { .stream = (u64)(uintptr_t)s, .words = n };
        if (calls[7](&sa) || !sa.ok) {
            fprintf(stderr, "submit failed at word %llu\n", sa.bad);
            return 8;
        }
        struct wait_args wa = { .serial = sa.serial, .timeout_ms = 5000 };
        if (calls[8](&wa) || wa.done < sa.serial) {
            fprintf(stderr, "wait failed: done=%llu serial=%llu\n", wa.done, sa.serial);
            return 9;
        }
        // Allow feedback handler a moment to finish updating completion_word & CounterHeap.
        for (int i = 0; i < 100 && atomic_load(&comp) < sa.serial; i++) usleep(1000);
        if (atomic_load(&comp) < sa.serial) {
            fprintf(stderr, "completion_word did not advance: %llu < %llu\n", atomic_load(&comp), sa.serial);
            return 10;
        }
        if (atomic_load(&errs) != 0) {
            fprintf(stderr, "GPU error count non-zero: %llu\n", atomic_load(&errs));
            return 11;
        }

        // Verify K_FILL + K_COPY + K_CLEAR_UAV on buffer B.
        const uint8_t *bptr = (const uint8_t *)(uintptr_t)bb.cpu;
        for (int i = 0; i < 256; i++) {
            if (bptr[i] != 0x5A) { fprintf(stderr, "B[%d] = 0x%02x != 0x5A\n", i, bptr[i]); return 12; }
        }
        const uint32_t *bu32 = (const uint32_t *)(bptr + 256);
        for (int i = 0; i < 64; i++) {
            if (bu32[i] != 0x11223344u) { fprintf(stderr, "B_u32[%d] = 0x%08x != 0x11223344\n", i, bu32[i]); return 13; }
        }

        // Verify K_UPLOAD + K_COPY_TEXTURE + K_CLEAR_RECT + K_DOWNLOAD on t_dst -> C[0..].
        const uint8_t *cptr = (const uint8_t *)(uintptr_t)bc.cpu;
        // (0,0) inside [0..8, 0..8] must be red (255, 0, 0, 255).
        if (cptr[0] != 255 || cptr[1] != 0 || cptr[2] != 0 || cptr[3] != 255) {
            fprintf(stderr, "t_dst(0,0) = (%u,%u,%u,%u) != (255,0,0,255)\n", cptr[0], cptr[1], cptr[2], cptr[3]);
            return 14;
        }
        // (12,12) outside clear rect must retain 0x5A uploaded from A.
        const uint8_t *p12 = cptr + 12 * 256 + 12 * 4;
        if (p12[0] != 0x5A || p12[1] != 0x5A || p12[2] != 0x5A || p12[3] != 0x5A) {
            fprintf(stderr, "t_dst(12,12) = (%u,%u,%u,%u) != 0x5A\n", p12[0], p12[1], p12[2], p12[3]);
            return 15;
        }

        // Verify K_PASS(MSAA clear green) + K_RESOLVE + K_DOWNLOAD on t_res -> C[4096..].
        const uint8_t *rptr = cptr + 4096;
        if (rptr[0] != 0 || rptr[1] != 255 || rptr[2] != 0 || rptr[3] != 255) {
            fprintf(stderr, "t_res(0,0) = (%u,%u,%u,%u) != (0,255,0,255)\n", rptr[0], rptr[1], rptr[2], rptr[3]);
            return 16;
        }

        // Stream 2: exercises post-queue-replacement execution when WINMAC_MTL4_TEST_QUEUE_REPLACE=1.
        u64 s2[32];
        u64 n2 = 0;
        // K_FILL(A, 0xA5, 512 bytes) + K_BARRIER + K_COPY(A -> B, 512 bytes)
        s2[n2++] = 4ull | (5ull << 16); s2[n2++] = ba.handle; s2[n2++] = 0; s2[n2++] = 512; s2[n2++] = 0xA5;
        s2[n2++] = 2ull | (1ull << 16);
        s2[n2++] = 3ull | (6ull << 16); s2[n2++] = ba.handle; s2[n2++] = 0; s2[n2++] = bb.handle; s2[n2++] = 0; s2[n2++] = 512;
        struct submit_args sa2 = { .stream = (u64)(uintptr_t)s2, .words = n2 };
        if (calls[7](&sa2) || !sa2.ok) {
            fprintf(stderr, "submit 2 failed at word %llu\n", sa2.bad);
            return 17;
        }
        struct wait_args wa2 = { .serial = sa2.serial, .timeout_ms = 5000 };
        if (calls[8](&wa2) || wa2.done < sa2.serial) {
            fprintf(stderr, "wait 2 failed: done=%llu serial=%llu\n", wa2.done, sa2.serial);
            return 18;
        }
        for (int i = 0; i < 100 && atomic_load(&comp) < sa2.serial; i++) usleep(1000);
        if (atomic_load(&comp) < sa2.serial) {
            fprintf(stderr, "completion_word 2 did not advance: %llu < %llu\n", atomic_load(&comp), sa2.serial);
            return 19;
        }
        if (atomic_load(&errs) != 0) {
            fprintf(stderr, "GPU error count 2 non-zero: %llu\n", atomic_load(&errs));
            return 20;
        }
        for (int i = 0; i < 512; i++) {
            if (bptr[i] != 0xA5) { fprintf(stderr, "B2[%d] = 0x%02x != 0xA5\n", i, bptr[i]); return 21; }
        }

        // Release handles cleanly.
        u64 handles[] = { ba.handle, bb.handle, bc.handle, t_src.handle, t_dst.handle, t_msaa.handle, t_res.handle };
        for (size_t i = 0; i < sizeof(handles) / sizeof(handles[0]); i++) {
            struct release_args ra = { .handle = handles[i] };
            calls[5](&ra);
        }
        return 0;
    }
}
