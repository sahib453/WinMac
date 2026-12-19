    assert(fabsf(hud.inv_target[0] * 2560 - 1) < 1e-6f);
    assert(fabsf(hud.inv_target[1] * 1440 - 1) < 1e-6f);
    struct fps_hud_uniform fg_hud_last = hud;
    hud_window_points = (CGSize){960, 540};
    CGSize itarget = {960, 540}, iviewport = itarget;
