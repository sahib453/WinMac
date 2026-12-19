static void check(NSUInteger width, NSUInteger height, BOOL fit, MTLViewport expected)
{
    MTLViewport actual = picture_viewport(width, height, fit);
    assert(actual.originX == expected.originX);
    assert(actual.originY == expected.originY);
    assert(actual.width == expected.width);
    assert(actual.height == expected.height);
}

int main(void)
{
    const char *key = "WINMAC_METAL_ASPECT_16_9";
    unsetenv(key);
    check(3024, 1898, picture_fit_enabled(), (MTLViewport){0, 98, 3024, 1701, 0, 1});
    setenv(key, "0", 1);
    check(3024, 1898, picture_fit_enabled(), (MTLViewport){0, 0, 3024, 1898, 0, 1});
    setenv(key, "1", 1);
    check(3024, 1898, picture_fit_enabled(), (MTLViewport){0, 98, 3024, 1701, 0, 1});
    check(2560, 1600, YES, (MTLViewport){0, 80, 2560, 1440, 0, 1});
    check(2560, 1080, YES, (MTLViewport){320, 0, 1920, 1080, 0, 1});
    check(1920, 1080, YES, (MTLViewport){0, 0, 1920, 1080, 0, 1});
    check(1512, 983, YES, (MTLViewport){0, 66, 1512, 850, 0, 1});
    check(2560, 1600, NO,  (MTLViewport){0, 0, 2560, 1600, 0, 1});
    check(1, 1, YES, (MTLViewport){0, 0, 1, 1, 0, 1});
}
