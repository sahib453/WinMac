static BOOL maskLighting(id<MTLCommandQueue> queue,MTLComputePipelineDescriptor *descriptor,
    id<MTLComputePipelineState> original,NSString *path,NSDictionary *sample,BOOL hair,int count,NSString *output,BOOL multi)
{
    id<MTLDevice> gpu=queue.device;
    const unsigned width=832,height=464,groups=104*58;
    const unsigned sources=multi?2:1, capacity=groups*sources;
    const uint32_t *classes=[sample[@"flags"] bytes];
    unsigned eligible=0;
    for (unsigned index=0;index<52*29;index++) {
        check((classes[index]&0xffffff80u)==0x3f800000u,@"Expected finite synthetic classification tiles");
        if (!!(classes[index]&64)==hair) eligible+=4;
    }
    check(eligible>0,@"No active tiles for this mask variant");
    NSMutableArray *resources=[NSMutableArray array];
    __attribute__((objc_precise_lifetime)) NSMutableArray *samplers=[NSMutableArray array];
    id<MTLBuffer> (^buffer)(NSUInteger)=^id<MTLBuffer>(NSUInteger size) {
        id<MTLBuffer> result=[gpu newBufferWithLength:size options:MTLResourceStorageModeShared];
        check(result!=nil,@"Cannot allocate light resources");
        memset(result.contents,0,size);
        [resources addObject:result];
        return result;
    };
    id<MTLBuffer> heap=buffer(1024*24), formats=buffer(4096), table=buffer(256), blank=buffer(1024*1024);
    MatrixDescriptor *slots=heap.contents;
    uint32_t *strides=formats.contents;
    id<MTLTexture> flags=upload(gpu,MTLPixelFormatR32Float,52,29,sample[@"flags"]);
    [resources addObject:flags];
    unsigned local=32,global=512;
    uint64_t root[6]={0,0,(uint64_t)global*32|((uint64_t)local*32<<32),0,formats.gpuAddress,table.gpuAddress};
    for (int index=0;index<4;index++) {
        MTLSamplerDescriptor *filter=[MTLSamplerDescriptor new];
        filter.minFilter=filter.magFilter=index<2?MTLSamplerMinMagFilterLinear:MTLSamplerMinMagFilterNearest;
        filter.mipFilter=index<2?MTLSamplerMipFilterLinear:MTLSamplerMipFilterNearest;
        filter.sAddressMode=filter.tAddressMode=filter.rAddressMode=index==0?MTLSamplerAddressModeRepeat:
            index==3?MTLSamplerAddressModeClampToZero:MTLSamplerAddressModeClampToEdge;
        if (index==1) filter.compareFunction=MTLCompareFunctionLessEqual;
        filter.supportArgumentBuffers=YES;
        id<MTLSamplerState> sampler=[gpu newSamplerStateWithDescriptor:filter];
        check(sampler!=nil,@"Cannot allocate light sampler");
        [samplers addObject:sampler];
        ((MatrixDescriptor *)table.contents)[index]=(MatrixDescriptor){sampler.gpuResourceID._impl,0,0};
    }
    id<MTLTexture> (^image)(unsigned,unsigned,MTLPixelFormat)=^id<MTLTexture>(unsigned cols,unsigned rows,MTLPixelFormat format) {
        MTLTextureDescriptor *desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:cols height:rows mipmapped:NO];
        desc.storageMode=MTLStorageModeShared;
        desc.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
        id<MTLTexture> result=[gpu newTextureWithDescriptor:desc];
        check(result!=nil,@"Missing mask image");
        [resources addObject:result];
        return result;
    };
    id<MTLTexture> material=image(width,height,MTLPixelFormatRGBA32Float);
    NSMutableData *surface=[NSMutableData dataWithLength:width*height*16];
    float *texels=surface.mutableBytes;
    for (unsigned index=0;index<width*height;index++) {
        texels[index*4]=0.2f+(index%8)*0.1f;
        texels[index*4+1]=0.5f;
        texels[index*4+2]=1;
        texels[index*4+3]=1;
    }
    [material replaceRegion:MTLRegionMake2D(0,0,width,height) mipmapLevel:0 withBytes:texels bytesPerRow:width*16];
    for (unsigned slot=0;slot<1024;slot++) {
        slots[slot]=(MatrixDescriptor){blank.gpuAddress,material.gpuResourceID._impl,blank.length};
        strides[slot]=4;
    }
    id<MTLTexture> depth=image(width,height,MTLPixelFormatR32Float);
    NSMutableData *depthData=[NSMutableData dataWithLength:width*height*4];
    for (unsigned index=0;index<width*height;index++) ((float *)depthData.mutableBytes)[index]=texels[index*4];
    [depth replaceRegion:MTLRegionMake2D(0,0,width,height) mipmapLevel:0 withBytes:depthData.bytes bytesPerRow:width*4];
    slots[global+124].view=depth.gpuResourceID._impl;
    id<MTLTexture> shadow=image(16,16,MTLPixelFormatRGBA32Float);
    slots[0].view=shadow.gpuResourceID._impl;
    void (^setShadow)(float)=^(float value) {
        float pixels[16*16*4];
        for (unsigned index=0;index<16*16*4;index++)
            pixels[index]=value<0 ? (float)((index/4*7)%19)/18.f : value;
        [shadow replaceRegion:MTLRegionMake2D(0,0,16,16) mipmapLevel:0 withBytes:pixels bytesPerRow:16*16];
    };
    setShadow(0.75f);
    id<MTLBuffer> (^bind)(unsigned,unsigned)=^id<MTLBuffer>(unsigned slot,unsigned size) {
        id<MTLBuffer> data=buffer(size);
        slots[slot]=(MatrixDescriptor){data.gpuAddress,0,size};
        return data;
    };
    id<MTLTexture> (^typed)(unsigned,id<MTLBuffer>)=^id<MTLTexture>(unsigned slot,id<MTLBuffer> data) {
        MTLTextureDescriptor *desc=[MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatR32Float
            width:data.length/4 resourceOptions:data.resourceOptions usage:MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite];
        id<MTLTexture> view=[data newTextureWithDescriptor:desc offset:0 bytesPerRow:data.length];
        check(view!=nil,@"Missing typed view");
        slots[slot].view=view.gpuResourceID._impl;
        [resources addObject:view];
        return view;
    };
    typed(global+13,bind(global+13,65536));
    id<MTLBuffer> counters=bind(local+7,65536);
    typed(local+7,counters);
    id<MTLBuffer> jobs=bind(local+8,capacity*16+256);
    id<MTLBuffer> mapping=bind(local+9,capacity*16+256);
    float *camera=bind(local+4,65536).contents;
    camera[2]=1;camera[7]=1;camera[12]=1;
    camera[17]=width;camera[18]=height;camera[19]=1.0f/width;camera[20]=1.0f/height;
    uint32_t *config=bind(global+178,65536).contents;
    config[20]=width/8;config[21]=capacity;config[22]=0;config[24]=256;
    uint32_t *lights=bind(global+27,65536).contents;
    lights[21]=511;
    uint32_t *light=lights+23*128;
    ((float *)light)[2]=1;
    light[3]=0x3000;light[5]=0x3c003c00;light[11]=0x3c003c00;
    ((float *)light)[14]=1;
    light[34]=0x48004800;
    uint32_t *second=lights+55*128;
    memcpy(second,light,512);
    lights[32*128+21]=511;
    if (multi) {
        uint32_t *offsets=bind(local+3,65536).contents;
        offsets[2]=width;
        second[21]=1;
        second[3]=0x3400;
    }
    MTLTextureDescriptor *volume=[MTLTextureDescriptor new];
    volume.textureType=MTLTextureType3D;
    volume.pixelFormat=MTLPixelFormatR32Float;
    volume.width=104;volume.height=58;volume.depth=3;
    volume.storageMode=MTLStorageModeShared;
    volume.usage=MTLTextureUsageShaderRead;
    id<MTLTexture> indices=[gpu newTextureWithDescriptor:volume];
    check(indices!=nil,@"Missing light list");
    [resources addObject:indices];
    NSMutableData *list=[NSMutableData dataWithLength:104*58*12];
    uint32_t *words=list.mutableBytes;
    for (unsigned index=0;index<groups;index++) {
        words[index]=multi?1u<<16:0;
        words[groups+index]=(1u<<23)|1;
        words[2*groups+index]=multi?words[groups+index]:0;
    }
    MTLRegion volumeRegion=MTLRegionMake3D(0,0,0,104,58,3);
    [indices replaceRegion:volumeRegion mipmapLevel:0 slice:0 withBytes:list.bytes bytesPerRow:416 bytesPerImage:416*58];
    slots[local+5]=(MatrixDescriptor){0,flags.gpuResourceID._impl,0};
    slots[local+6]=(MatrixDescriptor){0,indices.gpuResourceID._impl,0};
    NSMutableArray *targets=[NSMutableArray array];
    NSMutableData *sentinel=[NSMutableData dataWithLength:width*height*sources*4];
    memset(sentinel.mutableBytes,0x55,sentinel.length);
    for (int index=0;index<3;index++) {
        id<MTLTexture> target=image(width,height*sources,MTLPixelFormatR32Float);
        slots[local+12+index]=(MatrixDescriptor){0,target.gpuResourceID._impl,0};
        [targets addObject:target];
    }
    NSData *arguments=[NSData dataWithBytes:root length:sizeof root];
    MTLRegion region=MTLRegionMake2D(0,0,width,height*sources);
    __block BOOL bounded=NO;
    double (^run)(id<MTLComputePipelineState>)=^double(id<MTLComputePipelineState> state) {
        memset(counters.contents,0,counters.length);
        memset(jobs.contents,0,jobs.length);
        memset(mapping.contents,0,mapping.length);
        ((float *)counters.contents)[3]=-1;
        for (id<MTLTexture> target in targets)
            [target replaceRegion:region mipmapLevel:0 withBytes:sentinel.bytes bytesPerRow:width*4];
        id<MTLCommandBuffer> commands=[queue commandBuffer];
        id<MTLComputeCommandEncoder> encoder=[commands computeCommandEncoder];
        [encoder setComputePipelineState:state];
        [encoder setBuffer:heap offset:0 atIndex:0];
        [encoder setBuffer:table offset:0 atIndex:1];
        [encoder setBytes:arguments.bytes length:arguments.length atIndex:2];
        for (id<MTLResource> resource in resources)
            [encoder useResource:resource usage:MTLResourceUsageRead|MTLResourceUsageWrite];
        if (bounded) check(maskEncode(commands,encoder,state,hair,NO)!=nil,@"Missing shadow bounds");
        else [encoder dispatchThreadgroups:MTLSizeMake(width/8,height/8,1) threadsPerThreadgroup:MTLSizeMake(hair?8:4,8,1)];
        [encoder endEncoding];
        finish(commands);
        return (commands.GPUEndTime-commands.GPUStartTime)*1000;
    };
    NSData *(^resolve)(unsigned)=^NSData *(unsigned expected) {
        NSMutableArray *planes=[NSMutableArray array];
        for (id<MTLTexture> target in targets) {
            NSMutableData *data=[NSMutableData dataWithLength:sentinel.length];
            [target getBytes:data.mutableBytes bytesPerRow:width*4 fromRegion:region mipmapLevel:0];
            [planes addObject:data];
        }
        const uint32_t *tiles=[planes[2] bytes], *counts=counters.contents;
        check(counts[0]<=capacity && counts[4]<=capacity && counts[5]<=capacity,@"Invalid tile counters");
        NSMutableData *result=[NSMutableData dataWithLength:sentinel.length*2];
        uint32_t *resolved=result.mutableBytes;
        memset(resolved,0xff,result.length);
        unsigned written=0,allocated=0;
        uint8_t seen[104*58*2]={};
        for (unsigned source=0;source<sources;source++)
        for (unsigned tile=0;tile<groups;tile++) {
            unsigned col=tile%104,row=tile/104;
            uint32_t entry=tiles[row*width+col+source*104];
            if (entry==0x55555555) continue;
            check(!!(classes[(row/2)*52+col/2]&64)==hair,@"Unexpected tile write");
            written++;
            unsigned slot=entry-256;
            if (entry>=256) {
                check(slot<counts[0] && !seen[slot],@"Invalid or duplicate tile index");
                seen[slot]=1;
                allocated++;
            }
            for (unsigned plane=0;plane<2;plane++) {
                const uint32_t *pixels=[planes[plane] bytes];
                for (unsigned lane=0;lane<64;lane++) {
                    unsigned offset=lane/8*width+lane%8;
                    uint32_t value=entry<256 ? entry : pixels[(slot/104*width+slot%104)*8+offset];
                    check(value!=0x55555555,@"Unwritten mask pixel");
                    resolved[(row*width+col)*8+offset+(plane+source*2)*width*height]=value;
                }
            }
        }
        if (written!=expected || allocated!=counts[0])
            fprintf(stderr,"written=%u expected=%u allocated=%u counter=%u\n",written,expected,allocated,counts[0]);
        check(written==expected && allocated==counts[0],@"Missing mask tiles");
        return result;
    };
    NSArray *names=hair ? (multi ? @[@"original",@"lighting",@"multi"] : @[@"original",@"uniform",@"ballot",@"lighting"]) : @[@"original"];
    NSMutableDictionary *states=[@{@"original":original} mutableCopy], *times=[NSMutableDictionary dictionary];
    for (NSString *name in names) {
        times[name]=[NSMutableArray array];
        if (states[name]) continue;
        NSString *file=[path.stringByDeletingLastPathComponent stringByAppendingPathComponent:[name stringByAppendingString:@".metallib"]];
        NSError *error=nil;
        id<MTLLibrary> library=[gpu newLibraryWithURL:[NSURL fileURLWithPath:file] error:&error];
        check(library && library.functionNames.count==1,error.description ?: @"Invalid lighting library");
        descriptor.computeFunction=[library newFunctionWithName:library.functionNames.firstObject];
        id<MTLComputePipelineState> state=[gpu newComputePipelineStateWithDescriptor:descriptor options:0 reflection:nil error:&error];
        check(state && state.threadExecutionWidth==32,error.description ?: @"Missing lighting state");
        states[name]=state;
    }
    run(original);
    unsigned total=eligible*sources;
    NSData *baseline=resolve(total);
    unsigned allocated=((uint32_t *)counters.contents)[0];
    check(allocated==total,@"Missing detailed shadow writes");
    setShadow(0.25f);
    run(original);
    NSData *control=resolve(total);
    unsigned responsive=0,perLight=width*height*2;
    NSMutableArray *responses=[NSMutableArray array];
    for (unsigned source=0;source<sources;source++) {
        unsigned changed=0;
        for (unsigned index=source*perLight;index<(source+1)*perLight;index++)
            changed+=((const uint32_t *)control.bytes)[index]!=((const uint32_t *)baseline.bytes)[index];
        check(changed>0,@"Shadow texture had no effect");
        [responses addObject:@(changed)];
        responsive+=changed;
    }
    for (NSString *name in names) @autoreleasepool {
        run(states[name]);
        check([control isEqual:resolve(total)],@"Changed shadow input mismatch");
    }
    if (multi) {
        check(memcmp(baseline.bytes,(const uint32_t *)baseline.bytes+perLight,perLight*4)!=0,@"Identical light planes");
        setShadow(-1);
        run(original);
        NSData *patterned=resolve(total);
        check(![patterned isEqual:baseline] && ![patterned isEqual:control],@"Missing textured shadow response");
        for (NSString *name in names) @autoreleasepool {
            run(states[name]);
            check([patterned isEqual:resolve(total)],@"Textured shadow mismatch");
        }
    }
    setShadow(0.75f);
    for (unsigned disabled=0;disabled<sources;disabled++) {
        uint32_t *record=disabled?second:light;
        record[21]=511;
        NSMutableData *expected=[baseline mutableCopy];
        memset((uint32_t *)expected.mutableBytes+disabled*perLight,0xff,perLight*4);
        for (NSString *name in names) @autoreleasepool {
            run(states[name]);
            check([expected isEqual:resolve(total-eligible)],@"Disabling a light affected other masks");
        }
        record[21]=disabled;
    }
    NSMutableData *longList=[NSMutableData dataWithLength:list.length];
    [indices replaceRegion:volumeRegion mipmapLevel:0 slice:0 withBytes:longList.bytes bytesPerRow:416 bytesPerImage:416*58];
    for (NSString *name in names) @autoreleasepool {
        run(states[name]);
        resolve(0);
    }
    for (unsigned index=0;index<groups;index++) {
        ((uint32_t *)longList.mutableBytes)[index]=1u<<16;
        ((uint32_t *)longList.mutableBytes)[2*groups+index]=(1u<<23)|1;
    }
    [indices replaceRegion:volumeRegion mipmapLevel:0 slice:0 withBytes:longList.bytes bytesPerRow:416 bytesPerImage:416*58];
    for (NSString *name in names) @autoreleasepool {
        run(states[name]);
        NSData *expected=baseline;
        if (multi) {
            NSMutableData *isolated=[baseline mutableCopy];
            memset(isolated.mutableBytes,0xff,perLight*4);
            expected=isolated;
        }
        check([expected isEqual:resolve(eligible)],@"Second light word changed the resolved masks");
    }
    if (multi) {
        memcpy(lights+24*128,second,512);
        uint32_t *packed=longList.mutableBytes;
        for (unsigned tile=0;tile<groups;tile++) {
            packed[tile]=0;
            packed[groups+tile]=1|(1u<<23)|(1u<<24);
            packed[2*groups+tile]=0;
        }
        [indices replaceRegion:volumeRegion mipmapLevel:0 slice:0 withBytes:longList.bytes bytesPerRow:416 bytesPerImage:416*58];
        for (NSString *name in names) @autoreleasepool {
            run(states[name]);
            check([baseline isEqual:resolve(total)],@"Packed light traversal mismatch");
        }
        NSMutableData *mixed=[baseline mutableCopy];
        for (unsigned tile=0;tile<groups;tile++) {
            unsigned col=tile%104,row=tile/104,source=(col+row)&1;
            packed[tile]=words[tile];
            packed[groups+tile]=source?1:words[groups+tile];
            packed[2*groups+tile]=source?words[2*groups+tile]:1;
            for (unsigned plane=0;plane<2;plane++)
                for (unsigned line=0;line<8;line++) {
                    unsigned offset=(2*(1-source)+plane)*width*height+(row*8+line)*width+col*8;
                    memset((uint32_t *)mixed.mutableBytes+offset,0xff,8*4);
                }
        }
        [indices replaceRegion:volumeRegion mipmapLevel:0 slice:0 withBytes:longList.bytes bytesPerRow:416 bytesPerImage:416*58];
        for (NSString *name in names) @autoreleasepool {
            run(states[name]);
            check([mixed isEqual:resolve(eligible)],@"Per-tile light selection mismatch");
        }
    }
    [indices replaceRegion:volumeRegion mipmapLevel:0 slice:0 withBytes:list.bytes bytesPerRow:416 bytesPerImage:416*58];
    maskPrepare(gpu,1,hair?0x62263841688637baull:0x79cff452a9d03aefull);
    check(maskPipeline!=nil,@"Cannot verify bounded lighting");
    bounded=YES;
    run(states[names.lastObject]);
    check([baseline isEqual:resolve(total)],@"Bounded dispatch changed the resolved masks");
    bounded=NO;
    maskRelease(1);
    printf("active=%u allocated=%u shadow_response=%u no_light=0 disabled=%u\n",eligible,allocated,responsive,total-eligible);
    NSMutableDictionary *runs=[NSMutableDictionary dictionary];
    BOOL match=YES;
    for (int iteration=-4;iteration<count;iteration++) {
        for (NSUInteger turn=0;turn<names.count;turn++) @autoreleasepool {
            NSString *name=names[(iteration+4+turn)%names.count];
            double elapsed=run(states[name]);
            if (iteration>=0) [times[name] addObject:@(elapsed)];
            if (iteration!=count-1 && iteration!=-1) continue;
            NSData *pixels=resolve(total);
            unsigned changed=0;
            for (unsigned index=0;index<perLight*sources;index++)
                changed+=((const uint32_t *)pixels.bytes)[index]!=((const uint32_t *)baseline.bytes)[index];
            match &= changed==0;
            if (iteration==-1) continue;
            NSMutableDictionary *summary=[v2Summary(times[name]) mutableCopy];
            summary[@"changed"]=@(changed);
            runs[name]=summary;
            printf("%s changed=%u median_ms=%.6f p99_ms=%.6f\n",name.UTF8String,changed,
                [summary[@"gpu_median_ms"] doubleValue],[summary[@"gpu_p99_ms"] doubleValue]);
            if (output) check([pixels writeToFile:[output stringByAppendingPathComponent:[name stringByAppendingString:@".bin"]]
                options:NSDataWritingWithoutOverwriting error:nil],@"Mask write failed");
        }
    }
    if (output) {
        for (unsigned plane=0;plane<2*sources;plane++) {
            NSMutableData *preview=[NSMutableData dataWithLength:width*height*4];
            uint32_t *pixels=preview.mutableBytes;
            const uint32_t *mask=(const uint32_t *)baseline.bytes+plane*width*height;
            for (unsigned index=0;index<width*height;index++)
                pixels[index]=mask[index]==UINT32_MAX ? 0x182237 : (mask[index]&255)*0x010101;
            export_png(preview,width,height,[output stringByAppendingPathComponent:
                [NSString stringWithFormat:@"mask-%u.png",plane]]);
        }
        NSDictionary *report=@{@"device":gpu.name,@"synthetic":@YES,@"pattern":sample[@"pattern"],@"hair":@(hair),
            @"active_tiles":@(eligible),@"allocated_tiles":@(allocated),@"shadow_response":@(responsive),
            @"width":@(width),@"height":@(height),@"light_indices":multi?@[@0,@23,@32,@55]:@[@0,@23],
            @"responses":responses,@"second_word_match":@YES,@"disabled_tiles":@(total-eligible),
            @"active_lights":@(sources),@"packed_checked":@(multi),@"patterned_checked":@(multi),
            @"no_light_tiles":@0,@"bounded_match":@YES,@"match":@(match),@"runs":runs};
        NSData *json=[NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:nil];
        check([json writeToFile:[output stringByAppendingPathComponent:@"report.json"] options:NSDataWritingWithoutOverwriting error:nil],@"Cannot save lighting report");
    }
    return match;
}
