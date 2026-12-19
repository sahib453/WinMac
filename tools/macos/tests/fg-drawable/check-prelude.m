#import <QuartzCore/QuartzCore.h>
#include <assert.h>

@interface TestLayer : NSObject
@property(nonatomic, strong) id<CAMetalDrawable> first;
@property(nonatomic, strong) id<CAMetalDrawable> second;
@property(nonatomic) unsigned calls;
@end
@implementation TestLayer
- (id<CAMetalDrawable>)nextDrawable {
    return self.calls++ == 0 ? self.first : self.second;
}
@end

typedef unsigned long long u64;
static uint64_t now_ns(void) { return 42; }
