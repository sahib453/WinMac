int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> device=MTLCreateSystemDefaultDevice();
        if (!device || argc!=2) return 1;
        for (gpu_family=1010; gpu_family>1001 && ![device supportsFamily:(MTLGPUFamily)gpu_family]; gpu_family--) {}
        char reason[512]={};
        if (!load_converter(reason,sizeof reason)) { fprintf(stderr,"%s\n",reason); return 1; }
        NSData *data=NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;
        if (data.length!=66612 && data.length!=3860 && data.length!=195984 && data.length!=281460 &&
            data.length!=281080 && data.length!=11060 && data.length!=10684 &&
            data.length!=280136 && data.length!=12772 && data.length!=12076) return 1;
        IRCompiler *compiler=ir.CompilerCreate();
        if (!compiler) return 1;
        configure(compiler);
        IRObject *input=ir.ObjectCreateFromDXIL(data.bytes,data.length,0);
        IRError *error=NULL;
        IRObject *program=input ? ir.CompileAndLink(compiler,NULL,input,&error) : NULL;
        if (!program) {
            fprintf(stderr,"DXIL conversion failed (%u)\n",error ? ir.ErrorCode(error) : 0);
            return 1;
        }
        IRMetalLibBinary *library=ir.LibCreate();
        int stage=ir.ObjectStage(program);
        if (!ir.ObjectLib(program,stage,library) || !ir.LibSize(library)) return 1;
        NSMutableData *bytes=[NSMutableData dataWithLength:ir.LibSize(library)];
        ir.LibBytes(library,bytes.mutableBytes);
        ir.LibDestroy(library);
        ir.ObjectDestroy(program);
        ir.ObjectDestroy(input);
        ir.CompilerDestroy(compiler);
        fprintf(stderr,"verified DXIL bytes=%lu family=%d flags=0x%llx metallib=%lu\n",
                data.length,gpu_family,ir_compat_flags(),bytes.length);
        return [bytes writeToFile:@(argv[1]) options:NSDataWritingWithoutOverwriting error:nil] ? 0 : 1;
    }
}
