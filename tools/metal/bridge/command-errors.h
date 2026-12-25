// Metal 3 presentation, all Apple families. Observed on M4 Pro only.
// An error completion still retires its resources. Only an explicit revocation
// is terminal. Do not infer device loss from a timeout or a discarded buffer.
#include <stdatomic.h>

static int access_revoked(NSError *error)
{
    return error.code == MTLCommandBufferErrorAccessRevoked &&
           [error.domain isEqualToString:MTLCommandBufferErrorDomain];
}

// Rejected submissions can arrive before a later fault from in-flight work.
// Keep their log limit separate so that fault still gets encoder diagnostics.
static int should_report_error(NSError *error)
{
    static _Atomic unsigned long long discarded, rejected, other;
    if (error.code == 1) return atomic_fetch_add(&discarded, 1) < 4;
    if (access_revoked(error)) return atomic_fetch_add(&rejected, 1) < 4;
    return atomic_fetch_add(&other, 1) < 10;
}

static _Atomic int present_revoked;

static void note_present_error(NSError *error)
{
    if (!access_revoked(error)) return;
    const char *v = getenv("WINMAC_METAL_REVOKE_GUARD");
    if (!v || strcmp(v, "1") != 0) return;
    if (!atomic_exchange(&present_revoked, 1))
        fprintf(stderr, "winmac_metal: macOS revoked GPU access. Presentation stopped. "
                        "Audio and input may continue. Close the game and restart it.\n");
}
