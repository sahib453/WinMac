static BOOL exchangeDigest(const void *data, size_t length, const char *expected)
{
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data,(CC_LONG)length,digest);
    char hex[65];
    for (unsigned index=0; index<sizeof digest; index++) snprintf(hex+index*2,3,"%02x",digest[index]);
    return !strcmp(hex,expected);
}

static id<MTLComputePipelineState> exchangeVariant(BOOL lighting) API_AVAILABLE(macos(26.0))
{
    const char *path=getenv(lighting ? "WINMAC_LIGHTLIST_DXIL" : "WINMAC_EXCHANGE_DXIL");
    if (!path || path[0]!='/') return nil;
    const char *name=lighting ? "light30" : "exchange28";
    const char *fallback=lighting ? "fallback" : "original pipeline";
    const char *digest=lighting ? "02f8e193b4db074863d446cb5e7931022b7d2fe8461e06725a309a85e5f9e34c" :
                                  "aa75f88c4d1b76ce79dade09fb2645c3cc410ae770f2a8e6bba4c77650d3ee86";
    NSData *program=[NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path]];
    if (program.length!=(lighting ? 279772 : 281080) || !exchangeDigest(program.bytes,program.length,digest)) {
        fprintf(stderr,"%s: %s (missing or unmatched variant)\n",name,fallback);
        return nil;
    }
    NSString *json=nil;
    char reason[512]={};
    id<MTLFunction> function=convert((u64)(uintptr_t)program.bytes,program.length,reason,sizeof reason,&json);
    if (not_cached) return nil;
    u64 threads[3]={};
    if (function) three(json,"tg_size",threads);
    if (!function || threads[0]!=8 || threads[1]!=8 || threads[2]!=1) {
        fprintf(stderr,"%s: %s (conversion or layout: %s)\n",name,fallback,reason);
        return nil;
    }
    MTLComputePipelineDescriptor *candidate=[MTLComputePipelineDescriptor new];
    candidate.requiredThreadsPerThreadgroup=MTLSizeMake(8,8,1);
    candidate.maxTotalThreadsPerThreadgroup=64;
    candidate.computeFunction=function;
    NSError *error=nil;
    id<MTLComputePipelineState> state=[function.device newComputePipelineStateWithDescriptor:candidate
        options:MTLPipelineOptionNone reflection:nil error:&error];
    if (state.threadExecutionWidth!=32 || state.maxTotalThreadsPerThreadgroup<64) state=nil;
    fprintf(stderr,"%s: %s HairOnly active=%d %s\n",name,lighting?"light-list":"uniform",state!=nil,error.localizedDescription.UTF8String ?: "");
    return state;
}

static id<MTLComputePipelineState> exchangePipeline(const void *original) API_AVAILABLE(macos(26.0))
{
    const char *enabled=getenv("WINMAC_EXCHANGE_28"), *light=getenv("WINMAC_LIGHTLIST_30");
    BOOL uniform=enabled && !strcmp(enabled,"1"), lighting=light && !strcmp(light,"1");
    if (!(lighting || uniform) ||
        !exchangeDigest(original,281460,"57956b6b528faeb2377a294255c60425c54f01982daa0561fa0d73fd3026e241")) return nil;
    id<MTLComputePipelineState> state=lighting ? exchangeVariant(YES) : nil;
    if (state || not_cached || !uniform) return state;
    return exchangeVariant(NO);
}
