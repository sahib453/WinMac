#!/bin/sh
# Synthetic Metal errors on all Apple families. Tested on M4 Pro only.
set -eu
cd "$(dirname "$0")/../../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
clang -x objective-c -fobjc-arc -mmacosx-version-min=15.0 -Wall -Werror \
    -framework Foundation -framework Metal -Itools/metal/bridge -o "$tmp/test" - <<'OBJC'
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include "command-errors.h"

static NSError *failure(NSInteger code)
{
    return [NSError errorWithDomain:MTLCommandBufferErrorDomain code:code userInfo:nil];
}

int main(void)
{
    @autoreleasepool {
        NSError *hang = failure(MTLCommandBufferErrorTimeout);
        NSError *rejected = failure(MTLCommandBufferErrorAccessRevoked);
        assert(should_report_error(hang));
        assert(should_report_error(hang));
        for (int i = 0; i < 100; ++i) {
            assert(should_report_error(rejected) == (i < 4));
            assert(should_report_error(failure(1)) == (i < 4));
        }
        for (int i = 2; i <= 10; ++i)
            assert(should_report_error(hang) == (i < 10));

        unsetenv("WINMAC_METAL_REVOKE_GUARD");
        note_present_error(rejected);
        setenv("WINMAC_METAL_REVOKE_GUARD", "0", 1);
        note_present_error(rejected);
        setenv("WINMAC_METAL_REVOKE_GUARD", "1", 1);
        note_present_error(nil);
        note_present_error(hang);
        note_present_error(failure(MTLCommandBufferErrorNotPermitted));
        note_present_error([NSError errorWithDomain:@"unrelated" code:4 userInfo:nil]);
        assert(!atomic_load(&present_revoked));
        note_present_error(rejected);
        note_present_error(rejected);
        assert(atomic_load(&present_revoked));
    }
}
OBJC
"$tmp/test" 2>"$tmp/log"
test "$(grep -c 'macOS revoked GPU access' "$tmp/log")" -eq 1
