#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef uint64_t u64;
#define WINMAC_HAVE_MTL4 1
static id<MTLDevice> device;
static id<MTLSharedEvent> event;
static id<MTLResidencySet> residency;
static u64 last_serial = 100;
static _Atomic u64 *completion_word = NULL;
static u64 now_ns(void) { return 1000000000ull; }
static int detach_on(void) { return 0; }
static void make_resident(id<MTLAllocation> a) { (void)a; }
static void unresident(id<MTLAllocation> a) { (void)a; }
static void say_memory(const char *w) { (void)w; }
static id<MTLCommandQueue> queue;
static id<MTLFence> fence;
