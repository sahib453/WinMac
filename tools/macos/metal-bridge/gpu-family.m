#include <stdio.h>
int main(void) {
    @autoreleasepool { printf("%d\n", winmac_family(MTLCreateSystemDefaultDevice())); }
    return 0;
}
