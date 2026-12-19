int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 2);
        BOOL enabled = atoi(argv[1]) != 0;
        assert(fg_drawable_fallback() == enabled);
        for (unsigned mask = 0; mask < 8; mask++) {
            TestLayer *layer = [TestLayer new];
            layer.first = mask & 1 ? (id)[NSObject new] : nil;
            layer.second = mask & 2 ? (id)[NSObject new] : nil;
            BOOL want_fg = (mask & 4) != 0;
            struct { uint64_t waited_ns; } args = {0}, *a = &args;
            uint64_t asked = 10, before_fg = 0;
