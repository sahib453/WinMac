// Entries 0 and 1: the device set-up and the no-op.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

static int mtl4_cmd_active(void);
static void mtl4_cmd_init(void);
static int mtl4_fx_enabled(void);
static void mtl4_fg_project_release(void);
static void mtl4_sync_to_m3(id<MTLCommandBuffer> m3_cb);
static void mtl4_sync_from_m3(id<MTLCommandBuffer> m3_cb);
struct present_args;
static BOOL present_mtl4_body(
    struct present_args *a, id<CAMetalDrawable> drawable, id<CAMetalDrawable> drawable_interp,
    id<MTLTexture> target, BOOL fit, MTLViewport viewport, id<MTLRenderPipelineState> pipeline,
    u64 start, u64 before_fg, u64 before_real, u64 real_ns);

// 0: the device, its queue, the completion event and the residency set,
// made once. `completion` and `errors` are PE words this library writes.
// `cache`: the folder for the shader cache (a POSIX path; empty: none unless the environment names one).
struct init_args { u64 abi, ok, completion, errors, gpu_ns, max_buffer, working_set, unified, max_samplers, flags; char name[64]; char err[128]; char cache[512]; };
static NTSTATUS init(void *p)
{
    struct init_args *a = p;
    @autoreleasepool {
        if (a->abi != ABI) {
            SAY(a->err, "the library has ABI %d and the caller %llu: rebuild both", ABI, a->abi);
            a->abi = ABI;
            return 0;
        }
        // WINMAC_METAL_NO_APP_NAP=1: a process activity for the game's process (App Nap off for it alone, not a system
        // setting): macOS logs "Set AppNap state ... cpu:Y" for wine in the runs that fall into the slow state
        // (docs/SLOW-RUNS.md). The activity lives as long as the process. play-main-mac.sh sets it for the native backend.
        static id nap_activity;
        if (!nap_activity && getenv("WINMAC_METAL_NO_APP_NAP") && strcmp(getenv("WINMAC_METAL_NO_APP_NAP"), "0")) {
            nap_activity = [[NSProcessInfo processInfo] beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep | NSActivityLatencyCritical reason:@"WinMac frame loop"];
            fprintf(stderr, "winmac_metal: App Nap off for this process (WINMAC_METAL_NO_APP_NAP)\n");
        }
        if (!device) {
            device = MTLCreateSystemDefaultDevice();
            queue = [device newCommandQueueWithMaxCommandBufferCount:256];
            event = [device newSharedEvent];
            fence = [device newFence];
            MTLResidencySetDescriptor *rd = [MTLResidencySetDescriptor new];
            rd.label = @"winmac";
            rd.initialCapacity = 4096;
            NSError *e = nil;
            residency = [device newResidencySetWithDescriptor:rd error:&e];
            if (residency) {
                [residency requestResidency];
                if (!detach_on()) [queue addResidencySet:residency];
                if (keep_ms() > 1) { pthread_t th; if (!pthread_create(&th, NULL, keep_worker, NULL)) pthread_detach(th); }
            }
            a->cache[sizeof a->cache - 1] = 0;
            prebuild_init_flag = (a->flags & 2) != 0;
            init_cache(a->cache, !(a->flags & 1));
            mtl4_cmd_init();
#if WINMAC_HAVE_MFX_FG
            if (@available(macOS 26.0, *)) {
                const char *opt = getenv("WINMAC_METALFX_FG_PROJECT");
                const char *budget = getenv("WINMAC_FRAME_BUDGET");
                fg_project_adaptive = budget && !strcmp(budget, "adaptive");
                fg_project_enabled = opt && !strcmp(opt, "1") && gpu_family == 1010;
                fg_ui_split_enabled = fg_ui_split_env(fg_project_enabled, getenv("WINMAC_METALFX_FG_UI_SPLIT"));
            }
#endif
        }
        if (!device || !queue || !event || !fence || !residency) {
            SAY(a->err, "no Metal device, queue, event or residency set");
            return 0;
        }
        completion_word = (_Atomic u64 *)(uintptr_t)a->completion;
        error_word = (_Atomic u64 *)(uintptr_t)a->errors;
        gpu_word = (_Atomic u64 *)(uintptr_t)a->gpu_ns;
        a->max_buffer = device.maxBufferLength;
        a->working_set = device.recommendedMaxWorkingSetSize;
        a->unified = device.hasUnifiedMemory;
        a->max_samplers = device.maxArgumentBufferSamplerCount;
        strncpy(a->name, device.name.UTF8String, sizeof(a->name) - 1);
        a->ok = 1;
    }
    return 0;
}

// 1: nothing; the cost of a call.
static NTSTATUS nop(void *p)
{
    (void)p;
    return 0;
}
