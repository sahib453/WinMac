// System and project headers, the switches for what this SDK has, the word types and the ABI number.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

#import <AppKit/AppKit.h>
#include "dualsense.h"
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#ifdef WINMAC_HAVE_FSR4
#include "winmac_fsr4.h"
#endif
#if __has_include(<MetalFX/MTLFXFrameInterpolator.h>)
#define WINMAC_HAVE_MFX_FG 1
#else
#define WINMAC_HAVE_MFX_FG 0
#endif
#ifndef WINMAC_HAVE_MTL4
#if __has_include(<Metal/MTL4Compiler.h>)
#define WINMAC_HAVE_MTL4 1
#else
#define WINMAC_HAVE_MTL4 0
#endif
#endif
#import <objc/message.h>
#import <objc/runtime.h>
#include "tools/metal/fg-projection/projected.h"
#import <QuartzCore/QuartzCore.h>
#import <QuartzCore/CAMetalLayer.h>
#include <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <math.h>
#include <mach/mach_time.h>
#include <mach/mach_vm.h>
#include <os/lock.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <errno.h>
#include <limits.h>
#include <time.h>
#include <sys/wait.h>
#include <unistd.h>
#include <dirent.h>

typedef uint32_t NTSTATUS;
typedef uint64_t u64;

// Raised whenever an entry, an argument struct or a stream command changes.
#define ABI 35
