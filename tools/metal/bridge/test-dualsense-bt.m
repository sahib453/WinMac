// Bluetooth haptics and speaker. Offline by default. --play sends about ten
// seconds of cues to one Bluetooth DualSense through the bridge's own path.
#define WM_USB_SPEAKER
#define WM_USB_AUDIO_TRIAL
#include "dualsense.m"
#include <assert.h>

static float tone(double hz, unsigned frame) { return .5f * sin(2 * M_PI * hz * frame / 48000.); }

static void reports(void)
{
    assert(bt_crc(NULL, 0) == 0xEADA2D49u);
    int8_t grips[2 * BT_GRIP];
    uint8_t opus[2 * BT_OPUS], out[BT_REPORT], counter = 254;
    for (unsigned i = 0; i < sizeof(grips); i++) grips[i] = i - 64;
    for (unsigned i = 0; i < sizeof(opus); i++) opus[i] = i * 7;
    assert(bt_audio_report(out, &counter, grips, NULL) == 142 && counter == 0);
    const uint8_t small[] = {0x32, 0, 0x91, 4, 0x66, 48, 48, 254, 0xd2, 64};
    assert(!memcmp(out, small, sizeof(small)) && !memcmp(out + 10, grips, sizeof(grips)));
    assert(bt_audio_report(out, &counter, grips, opus) == 547 && counter == 2);
    const uint8_t large[] = {0x39, 0, 0x91, 6, 0x7e, 48, 48, 48, 48, 0, 0xd2, 64};
    assert(!memcmp(out, large, sizeof(large)) && !memcmp(out + 12, grips, sizeof(grips)));
    assert(out[140] == 0xd3 && out[141] == 200 && !memcmp(out + 142, opus, sizeof(opus)));
    uint8_t state[48];
    speaker_report(state, true);
    wireless_level(state, true);
    assert(state[1] == 0xa0 && state[2] == 0x80 && state[6] == 0x64 && state[8] == 0x30 && state[38] == 2);
    speaker_report(state, false);
    wireless_level(state, false);
    assert(state[1] == 0x80 && state[2] == 0x80 && !state[6] && !state[8] && !state[38]);
    uint8_t input[78] = {0x31};
    assert(no_headphones_bt(input, 78) && !no_headphones_bt(input, 55));
    input[55] = 1;
    assert(!no_headphones_bt(input, 78));
}

// Peak of a grip tone after resampling, in pad units.
static int grip_peak(double hz, unsigned channel)
{
    static BtOutput b;
    b = (BtOutput){0};
    bt_filters(&b);
    static float mix[BT_FRAMES * 4];
    int peak = 0;
    for (unsigned block = 0; block < 8; block++) {
        memset(mix, 0, sizeof(mix));
        for (unsigned i = 0; i < BT_FRAMES; i++) mix[4*i + 2 + channel] = tone(hz, block * BT_FRAMES + i);
        int8_t out[2 * BT_GRIP];
        bt_grips(&b, mix, out);
        for (unsigned i = 0; i < BT_GRIP; i++) {
            assert(out[2*i + !channel] == 0);
            if (block) peak = MAX(peak, abs(out[2*i + channel]));
        }
    }
    return peak;
}

static void signals(void)
{
    for (unsigned c = 0; c < 2; c++) {
        assert(abs(grip_peak(100, c) - 64) <= 2);
        assert(grip_peak(2900, c) <= 2); // would fold back to 100 Hz
    }
    static BtOutput b;
    bt_filters(&b);
    assert((b.opus = bt_encoder()));
    static float mix[BT_FRAMES * 4];
    float worst = 0;
    for (unsigned block = 0; block < 20; block++) {
        for (unsigned i = 0; i < BT_FRAMES; i++) mix[4*i] = mix[4*i+1] = tone(1000, block * BT_FRAMES + i);
        bt_voice(&b, mix);
        // Same pitch at the pad's 45 kHz, with no seam between blocks.
        for (unsigned n = 0; block && n < BT_VOICE; n++) {
            double at = (block * BT_VOICE + n) * 16 / 15. - (BT_TAPS / 2);
            worst = fmaxf(worst, fabs(b.pcm[2*n] - .5 * sin(2 * M_PI * 1000 * at / 48000.)));
        }
        uint8_t opus[2 * BT_OPUS];
        assert(bt_encode(&b, opus) && opus[0] == 0xf4 && opus[BT_OPUS] == 0xf4);
        assert(b.pcm_at == BT_VOICE); // nothing carried over, so no drift
    }
    printf("Resampler error %.5f\n", worst);
    assert(worst < .005f);
    AudioConverterDispose(b.opus);
}

static void queueing(void)
{
    bool primed = false;
    unsigned head = 0, count = 0, sent = 0;
    // Blocks of 256 against reports of 1024: no gap once primed.
    for (unsigned i = 1; i <= 400; i++) {
        count += DS_FRAME;
        if (i % 4) continue;
        bool ready = bt_ready(&primed, &head, &count);
        assert(count <= BT_PRIME);
        if (sent) assert(ready);
        if (ready) { count -= BT_FRAMES; sent++; }
    }
    assert(sent >= 98);
    count = BT_FRAMES - 1;
    assert(!bt_ready(&primed, &head, &count));
    count = BT_FRAMES; // enough to go on, not to start again
    assert(!bt_ready(&primed, &head, &count) && count == BT_FRAMES);
    // A held source keeps its samples while the other one plays.
    SpeakerQueue q = {.level = 3, .mode = 1, .connection = 1};
    float block[DS_FRAME], out[DS_FRAME * 4] = {0};
    for (unsigned i = 0; i < DS_FRAME; i++) block[i] = .5f;
    speaker_push(&q, DS_SCANNER, block, 1, 1);
    speaker_push(&q, DS_PAD_VOICE, block, 1, 1);
    q.sources[DS_SCANNER].hold = true;
    speaker_pull(&q, out, DS_FRAME, 1.001);
    assert(q.stats.frames[DS_PAD_VOICE] == DS_FRAME && !q.stats.frames[DS_SCANNER]);
    assert(q.sources[DS_SCANNER].count == DS_FRAME && out[0] > 0);
}

static void sleep_until(double at)
{
    double left = at - CACurrentMediaTime();
    if (left > 0) [NSThread sleepForTimeInterval:left];
}

static int play(void)
{
    trace = true;
    usb_queue = dispatch_queue_create("test.usb", DISPATCH_QUEUE_SERIAL);
    __block bool open = false;
    dispatch_sync(usb_queue, ^{
        usb_update(1, 2, 10, CACurrentMediaTime());
        open = bt_pad != NULL;
        if (open) handoff(false, CACurrentMediaTime());
    });
    if (!open) { puts("No single Bluetooth DualSense."); return 1; }
    PadAudio pad = {.sample = {.op = 8, .connection = 1, .buttons = sizeof(PadAudio)}};
    PadAudio voice = {.sample = {.op = 11, .connection = 1, .packet = DS_PAD_VOICE, .buttons = sizeof(PadAudio)}};
    double start = CACurrentMediaTime();
    unsigned state = 0, last = 0;
    // Left, right, both, then the same with notes on the speaker.
    for (unsigned i = 0; i < 1875; i++) {
        double t = i * DS_FRAME / 48000.;
        unsigned step = (unsigned)(t / .5) % 4;
        for (unsigned n = 0; n < DS_FRAME; n++) {
            unsigned frame = i * DS_FRAME + n;
            float v = .6f * tone(100, frame);
            pad.left[n] = step == 0 || step == 2 ? v : 0;
            pad.right[n] = step == 1 || step == 2 ? v : 0;
            voice.left[n] = t > 5 ? tone((unsigned)(t / .4) & 1 ? 880 : 660, frame) : 0;
        }
        wm_dualsense_call(&pad);
        wm_dualsense_call(&voice);
        if (i % 24 == 0) dispatch_sync(usb_queue, ^{
            usb_update(1, 2, 10, CACurrentMediaTime());
            handoff(false, CACurrentMediaTime());
        });
        if (i % 24 == 12) {
            __block unsigned now_state;
            dispatch_sync(usb_queue, ^{ now_state = update_speaker(1, 5, 0, CACurrentMediaTime()); });
            state = now_state;
            if (state != last) printf("speaker status %u at %.2fs\n", state, t);
            last = state;
        }
        sleep_until(start + t + DS_FRAME / 48000.);
    }
    __block unsigned errors;
    dispatch_sync(usb_queue, ^{
        errors = bt.errors;
        usb_close();
    });
    printf("Finished: write errors=%u blocked=%d speaker=%u\n", errors, usb_blocked, state);
    return errors || usb_blocked || state != 4;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        if (argc == 2 && !strcmp(argv[1], "--play")) return play();
        reports();
        signals();
        queueing();
        puts("Bluetooth reports, resampling and queueing passed.");
        return 0;
    }
}
