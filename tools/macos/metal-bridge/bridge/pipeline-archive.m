// The entries that flush the pipeline archive and report its counts.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

// Entry 24, called after offline pipeline workers have joined.
static NTSTATUS flush_archive(void *p)
{
    @autoreleasepool {
        u64 *out = p;
        flush_all_archives();
        u64 hits = atomic_load(&archive_hits);
        u64 added = atomic_load(&archive_added);
        u64 failed = atomic_load(&archive_add_failures) + atomic_load(&archive_save_failures) + atomic_load(&archive_rename_failures);
        u64 shards = atomic_load(&archive_shards_written);
        out[0] = hits;
        out[1] = added;
        out[2] = failed;
        out[3] = (hits > 0 || shards > 0 || (added > 0 && failed == 0)) ? 1 : 0;
    }
    return 0;
}

// Entry 25: binary archive and compiler summary (optional flush).
struct archive_stats_args { u64 flush, enabled, hits, misses, shards_loaded, shards_written, add_failures, save_failures, rename_failures, compiler_mtl4; };
static NTSTATUS archive_stats(void *p)
{
    @autoreleasepool {
        struct archive_stats_args *a = p;
        if (a->flush) flush_all_archives();
        a->enabled = archive_write_enabled();
        a->hits = atomic_load(&archive_hits);
        a->misses = atomic_load(&archive_misses);
        a->shards_loaded = atomic_load(&archive_shards_loaded);
        a->shards_written = atomic_load(&archive_shards_written);
        a->add_failures = atomic_load(&archive_add_failures);
        a->save_failures = atomic_load(&archive_save_failures);
        a->rename_failures = atomic_load(&archive_rename_failures);
        a->compiler_mtl4 = mtl4_compiler_active ? 1 : 0;
    }
    return 0;
}
