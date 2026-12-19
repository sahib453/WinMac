// Reporting command buffers that end in a GPU error.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// Report the first few command buffers that caused GPU errors (not the victims
// of an earlier fault, code 1).
// WINMAC_METAL_ERROR_ENCODERS=1 (a diagnostic, off unless set): command buffers keep each encoder's state for a
// failed one's error, encoders are labelled with a letter (C compute, D the structure inputs' decode passes, B blit,
// R render, A structure builds), the stream word that began them and that command's kind, and a failed command
// buffer's line is followed by its encoders that faulted or were affected, with what the bridge noted for them
// (`notes`: a structure encoder's builds, a decode encoder's passes).
static int error_encoders(void)
{
    static int on = -1;
    if (on < 0) { const char *v = getenv("WINMAC_METAL_ERROR_ENCODERS"); on = v && v[0] && strcmp(v, "0") != 0; }
    return on;
}
static void report_error(id<MTLCommandBuffer> done, u64 serial, NSDictionary<NSString *, NSString *> *notes)
{
    static _Atomic u64 said, said_code1;
    NSError *e = done.error;
    if (e.code == 1) {
        if (atomic_fetch_add(&said_code1, 1) >= 4) return;
    } else if (atomic_fetch_add(&said, 1) >= 10) {
        return;
    }
    say_memory("a GPU error");
    fprintf(stderr, "winmac_metal: command buffer %llu failed: code %ld, %s\n", serial, (long)e.code,
            e.localizedDescription.UTF8String ?: "?");
    if (!error_encoders() || e.code == 1) return;
    NSArray<id<MTLCommandBufferEncoderInfo>> *infos = e.userInfo[MTLCommandBufferEncoderInfoErrorKey];
    u64 states[5] = {0};
    for (id<MTLCommandBufferEncoderInfo> info in infos) {
        MTLCommandEncoderErrorState st = info.errorState;
        if ((u64)st < 5) states[st]++;
        if (st != MTLCommandEncoderErrorStateFaulted && st != MTLCommandEncoderErrorStateAffected) continue;
        NSString *note = notes[info.label];
        fprintf(stderr, "winmac_metal: command buffer %llu: encoder %s %s%s%s\n", serial, info.label.UTF8String ?: "(no label)",
                st == MTLCommandEncoderErrorStateFaulted ? "FAULTED" : "affected", note ? ": " : "", note ? note.UTF8String : "");
    }
    fprintf(stderr, "winmac_metal: command buffer %llu: %lu encoders: %llu unknown, %llu completed, %llu affected, %llu pending, %llu faulted\n",
            serial, (unsigned long)infos.count, states[0], states[1], states[2], states[3], states[4]);
}
