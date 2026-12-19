int main(void) {
    struct fps_hud_uniform hud = {0};
    hud.inv_target[2] = 2;
    hud_window_points = (CGSize){1280, 800};
    CGSize target = {2560, 1600}, viewport = {2560, 1440};
