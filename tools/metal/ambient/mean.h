// Compare the two ambient_mean kernels on identical histories and cell data.
static int test_mean(id<MTLDevice> dev, id<MTLCommandQueue> queue) {
    id<MTLComputePipelineState> ps[2];
    id<MTLBuffer> buffers[2];
    id<MTLTexture> sky = texture(dev, MTLPixelFormatR32Float);
    if (!queue || !sky) return 1;
    for (int m = 0; m < 2; m++) {
        MTLCompileOptions *co = [MTLCompileOptions new];
        co.mathMode = MTLMathModeSafe;
        co.preprocessorMacros = @{@"AMBIENT_SIMD_MEAN": @(m)};
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:@(AMBIENT_SOURCE) options:co error:&err];
        if (!lib) { NSLog(@"Library failed %@", err); return 1; }
        ps[m] = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"ambient_mean"] error:&err];
        if (!ps[m]) { NSLog(@"Pipeline failed %@", err); return 1; }
        buffers[m] = [dev newBufferWithLength:(2*CELLS+2)*16 options:MTLResourceStorageModeShared];
        if (!buffers[m]) return 1;
    }
    printf("Testing serial vs %lu lanes on %s\n", (unsigned long)ps[1].threadExecutionWidth,
           dev.name.UTF8String);
    static float pixels[W*H];
    for (int i = 0; i < W*H; i++) pixels[i] = (i%97)/100.0f;
    [sky replaceRegion:MTLRegionMake2D(0,0,W,H) mipmapLevel:0 withBytes:pixels bytesPerRow:W*4];
    // AmbientSet follow, jump, dt and RGB floor. Repeat the varied scene with sky and history.
    float s[29] = {[5]=0.2f, [12]=3, [14]=0.016f, [23]=0.1f, 0.2f, 0.3f};
    for (int scene = 0; scene < 6; scene++) {
        if (scene == 5) {
            s[20] = 0.36f; s[21] = 0.01f; s[22] = 0.4f;
            memcpy(s+26, (uint32_t[]){W,H}, 8);
        }
        float *data = buffers[0].contents;
        for (int i = 0; i < CELLS; i++)
            for (int c = 0; c < 3; c++)
                data[i*4+c] = scene == 0 ? 0 : scene == 1 ? (i%97 ? 0 : 12)
                            : (scene == 2 || scene == 5) ? ((i*7919+c*193)%509)/127.0f
                            : scene == 3 ? 3.00001f : 0.333333f;
        float *ref = data + CELLS*4;
        float *actual = (float *)buffers[1].contents + CELLS*4;
        double times[2][SAMPLES], error = 0;
        for (int j = -3; j < SAMPLES; j++) {
            if (scene != 5 || j == -3) {
                for (int c = 0; c < 4; c++) ref[c] = 1;
                memcpy(buffers[1].contents, data, buffers[0].length);
            }
            for (int k = 0; k < 2; k++) @autoreleasepool {
                int m = (k+j+3)%2;
                id<MTLCommandBuffer> cmd = [queue commandBuffer];
                id<MTLComputeCommandEncoder> e = [cmd computeCommandEncoder];
                [e setComputePipelineState:ps[m]];
                [e setBuffer:buffers[m] offset:0 atIndex:0];
                [e setBytes:s length:sizeof s atIndex:2];
                [e setTexture:sky atIndex:2];
                [e dispatchThreadgroups:MTLSizeMake(1,1,1)
                    threadsPerThreadgroup:MTLSizeMake(m ? ps[m].threadExecutionWidth : 1,1,1)];
                [e endEncoding];
                double us = finish(cmd);
                if (j >= 0) times[m][j] = us;
            }
            if (!isfinite(ref[3]) || ref[3] == 1 || actual[3] != ref[3]) return 2;
            size_t floorAt = (2*CELLS+1)*4;
            if (memcmp(data+floorAt, (float *)buffers[1].contents+floorAt, 4*sizeof(float))) return 2;
            for (int c = 0; c < 3; c++) {
                if (!isfinite(actual[c]) || !isfinite(ref[c])) return 2;
                error = fmax(error, fabs(actual[c]-ref[c]));
            }
            if (error > 1e-4 || ((scene == 3 || scene == 4) && error != 0)) return 3;
        }
        for (int m = 0; m < 2; m++) qsort(times[m], SAMPLES, sizeof(double), compare);
        printf("scene %d  mean median %.2f -> %.2f us  max RGB error %.8g  age %.4f\n",
               scene, times[0][SAMPLES/2], times[1][SAMPLES/2], error, ref[3]);
    }
    return 0;
}
