int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc!=3) return 1;
        void *library=dlopen(argv[1],RTLD_NOW|RTLD_LOCAL);
        if (!library) { fprintf(stderr,"%s\n",dlerror()); return 1; }
        uint32_t (**calls)(void *)=dlsym(library,"__wine_unix_call_funcs");
        struct init_args init={.abi=ABI};
        if (!calls || calls[0](&init) || !init.ok) return 1;
        NSData *program=[NSData dataWithContentsOfFile:@(argv[2])];
        struct pipeline_args pipeline={.dxil=(uintptr_t)program.bytes,.len=program.length};
        if (getenv("TEST_EARLY_MISS")) {
            // Warm the original alone in memory. A cache-only lookup must
            // defer to first use, then the warm variant must work as well.
            setenv("WINMAC_EXCHANGE_28","0",1);
            struct pipeline_args warm=pipeline;
            if (calls[6](&warm) || warm.ok!=1 || !warm.handle) return 2;
            struct release_args release={.handle=warm.handle};
            calls[5](&release);
            setenv("WINMAC_EXCHANGE_28","1",1);
            struct pipeline_args early=pipeline;
            early.kind=ONLY_CACHED;
            if (calls[6](&early) || early.ok!=2 || early.handle) return 3;
            struct pipeline_args retry=pipeline;
            if (calls[6](&retry) || retry.ok!=1 || !retry.handle) return 4;
            release.handle=retry.handle;
            calls[5](&release);
            pipeline.kind=ONLY_CACHED;
        }
        if (calls[6](&pipeline) || pipeline.ok!=1 || !pipeline.handle) {
            fprintf(stderr,"%s\n",pipeline.err);
            return 1;
        }
        struct release_args release={.handle=pipeline.handle};
        calls[5](&release);
        return pipeline.threads_x!=8 || pipeline.threads_y!=8 || pipeline.threads_z!=1;
    }
}
