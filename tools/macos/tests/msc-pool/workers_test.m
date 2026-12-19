#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <os/lock.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
typedef unsigned long long u64;
static id<MTLDevice> device;
static int prebuild_mode(void) { return 0; }
static int load_converter(void) { return 0; }
#include "msc-pool.h"
int main(void) {
    assert(msc_pool_compute_workers(10, 16ull << 30, 10ull << 30, 0, 1) == 2);
    assert(msc_pool_compute_workers(10, 16ull << 30, 10ull << 30, 1, 1) == 6);
    assert(msc_pool_compute_workers(10, 16ull << 30, 10ull << 30, 0, 0) == 0);
    assert(msc_pool_compute_workers(10, 16ull << 30, 10ull << 30, 1, 0) == 6);
    assert(msc_pool_compute_workers(10, 24ull << 30, 16ull << 30, 0, 1) == 6);
    assert(msc_pool_compute_workers(10, 24ull << 30, 16ull << 30, 1, 1) == 6);
    assert(msc_pool_compute_workers(16, 64ull << 30, 51ull << 30, 0, 1) == 12);
    assert(msc_pool_compute_workers(16, 64ull << 30, 51ull << 30, 1, 1) == 12);
    return 0;
}
