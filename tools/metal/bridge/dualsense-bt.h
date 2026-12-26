// Haptics and speaker audio over Bluetooth. macOS has no sound device for a
// wireless pad, so the same rings go out as raw HID reports. The pad plays
// 3 kHz signed 8-bit stereo on its grips and 10 ms Opus frames on its speaker,
// both paced by 1024 frames of the game's 48 kHz mix (21.3 ms) per report.
// usb_queue opens and closes the pad. bt_queue alone encodes and sends, so a
// slow Bluetooth write never holds up routing, input or the game's mixer.
#pragma once
#import <AudioToolbox/AudioToolbox.h>
#include "dualsense-usb-mode.h"

enum {
    BT_FRAMES = 1024, BT_GRIP = 64, BT_VOICE = 960, BT_OPUS = 200,
    BT_FIR = 128, BT_PHASES = 15, BT_TAPS = 32,
    // Two spare mixer blocks absorb jitter. The oldest sample stays well
    // inside the 45 ms age limit that audio_pull and speaker_mix enforce.
    BT_PRIME = BT_FRAMES + 2 * DS_FRAME,
};

typedef struct {
    float grip_fir[BT_FIR], voice_fir[BT_PHASES][BT_TAPS];
    float grip[2][BT_FIR - 1 + BT_FRAMES], voice[BT_TAPS - 1 + BT_FRAMES];
    float pcm[BT_VOICE * 2];
    unsigned pcm_at;
    AudioConverterRef opus;
    uint8_t counter;
    bool grips_primed, voice_primed[2];
    unsigned errors;
    double next, active_until, voice_until;
} BtOutput;
static BtOutput bt; // bt_queue while the timer runs, usb_queue otherwise
static IOHIDDeviceRef bt_pad;
static dispatch_queue_t bt_queue;
static dispatch_source_t bt_timer;

static float bt_sinc(double x, double cutoff)
{
    return x == 0 ? cutoff : sin(M_PI * x * cutoff) / (M_PI * x);
}

static void bt_filters(BtOutput *b)
{
    // 1 kHz low-pass before keeping every 16th sample for the grips.
    double sum = 0;
    for (unsigned i = 0; i < BT_FIR; i++) {
        double window = .54 - .46 * cos(2 * M_PI * i / (BT_FIR - 1));
        sum += b->grip_fir[i] = window * bt_sinc(i - (BT_FIR - 1) / 2., 1. / 24);
    }
    for (unsigned i = 0; i < BT_FIR; i++) b->grip_fir[i] /= sum;
    // 1024 to 960 samples. The pad plays one 480-sample frame per 10.67 ms.
    for (unsigned p = 0; p < BT_PHASES; p++) {
        sum = 0;
        for (unsigned i = 0; i < BT_TAPS; i++) {
            double x = (double)i - (BT_TAPS / 2 - 1) - p / (double)BT_PHASES;
            double window = .5 + .5 * cos(M_PI * x / (BT_TAPS / 2));
            sum += b->voice_fir[p][i] = window * bt_sinc(x, .9);
        }
        for (unsigned i = 0; i < BT_TAPS; i++) b->voice_fir[p][i] /= sum;
    }
}

// Interleaved four-channel mix in, 64 bytes of left/right pairs per 32 frames
// out. Returns whether anything is left above the pad's 8-bit resolution.
static bool bt_grips(BtOutput *b, const float *mix, int8_t out[2 * BT_GRIP])
{
    bool active = false;
    for (unsigned c = 0; c < 2; c++) {
        float *x = b->grip[c];
        for (unsigned i = 0; i < BT_FRAMES; i++) x[BT_FIR - 1 + i] = mix[4*i + 2 + c];
        for (unsigned n = 0; n < BT_GRIP; n++) {
            float sum = 0;
            for (unsigned i = 0; i < BT_FIR; i++) sum += b->grip_fir[i] * x[16 * n + i];
            out[2*n + c] = (int8_t)lroundf(fmaxf(-1, fminf(1, sum)) * 127);
            active |= out[2*n + c] != 0;
        }
        memmove(x, x + BT_FRAMES, (BT_FIR - 1) * sizeof(*x));
    }
    return active;
}

static void bt_voice(BtOutput *b, const float *mix)
{
    float *x = b->voice;
    for (unsigned i = 0; i < BT_FRAMES; i++) x[BT_TAPS - 1 + i] = mix[4*i];
    for (unsigned n = 0; n < BT_VOICE; n++) {
        const float *at = x + n * 16 / BT_PHASES, *fir = b->voice_fir[n * 16 % BT_PHASES];
        float sum = 0;
        for (unsigned i = 0; i < BT_TAPS; i++) sum += fir[i] * at[i];
        b->pcm[2*n] = b->pcm[2*n+1] = sum;
    }
    memmove(x, x + BT_FRAMES, (BT_TAPS - 1) * sizeof(*x));
    b->pcm_at = 0;
}

static OSStatus bt_feed(AudioConverterRef converter, UInt32 *frames, AudioBufferList *list,
                        AudioStreamPacketDescription **packets, void *context)
{
    BtOutput *b = context;
    UInt32 left = BT_VOICE - b->pcm_at;
    if (*frames > left) *frames = left;
    list->mBuffers[0].mData = b->pcm + 2 * b->pcm_at;
    list->mBuffers[0].mDataByteSize = *frames * 2 * sizeof(float);
    list->mBuffers[0].mNumberChannels = 2;
    b->pcm_at += *frames;
    return *frames ? noErr : 'more';
}

// The system's own encoder. The pad expects exactly 200 bytes per frame.
static AudioConverterRef bt_encoder(void)
{
    AudioStreamBasicDescription in = {48000, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked, 8, 1, 8, 2, 32, 0};
    AudioStreamBasicDescription out = {48000, kAudioFormatOpus, 0, 0, 480, 0, 2, 0, 0};
    AudioConverterRef opus = NULL;
    if (AudioConverterNew(&in, &out, &opus)) return NULL;
    UInt32 mode = kAudioCodecBitRateControlMode_Constant, rate = 160000;
    if (AudioConverterSetProperty(opus, kAudioCodecPropertyBitRateControlMode, sizeof(mode), &mode) ||
        AudioConverterSetProperty(opus, kAudioConverterEncodeBitRate, sizeof(rate), &rate)) {
        AudioConverterDispose(opus);
        return NULL;
    }
    return opus;
}

static bool bt_encode(BtOutput *b, uint8_t out[2 * BT_OPUS])
{
    for (unsigned i = 0; i < 2; i++) {
        AudioBufferList list = {1, {{2, BT_OPUS, out + i * BT_OPUS}}};
        AudioStreamPacketDescription packet;
        UInt32 count = 1;
        if (AudioConverterFillComplexBuffer(b->opus, bt_feed, b, &count, &list, &packet) ||
            count != 1 || list.mBuffers[0].mDataByteSize != BT_OPUS) return false;
    }
    return true;
}

// Audio control, two grip blocks and optionally two speaker frames.
static unsigned bt_audio_report(uint8_t out[BT_REPORT], uint8_t *counter, const int8_t *grips, const uint8_t *opus)
{
    memset(out, 0, BT_REPORT);
    unsigned buffers = opus ? 4 : 2, at = 0;
    out[at++] = opus ? 0x39 : 0x32;
    at++; // sequence, set by bt_send
    out[at++] = 0x91;
    out[at++] = buffers + 2;
    out[at++] = opus ? 0x7e : 0x66;
    for (unsigned i = 0; i < buffers; i++) out[at++] = 48;
    out[at++] = *counter;
    *counter += 2;
    out[at++] = 0xd2;
    out[at++] = BT_GRIP;
    memcpy(out + at, grips, 2 * BT_GRIP);
    at += 2 * BT_GRIP;
    if (!opus) return 142;
    out[at++] = 0xd3;
    out[at++] = BT_OPUS;
    memcpy(out + at, opus, 2 * BT_OPUS);
    return BT_REPORT;
}

// Reports take 1024 frames at once. Start with some in hand and pause a
// source that runs short, instead of cutting a hole into every report. Drop
// what piled up beyond that before the start: it would only add delay.
static bool bt_ready(bool *primed, unsigned *head, unsigned *count)
{
    if (!*primed && *count > BT_PRIME) {
        *head = (*head + *count - BT_PRIME) % DS_RING;
        *count = BT_PRIME;
    }
    return *primed = *count >= (*primed ? BT_FRAMES : BT_PRIME);
}

static void bt_tick(void)
{
    static float mix[BT_FRAMES * 4]; // bt_queue only
    memset(mix, 0, sizeof(mix));
    double now = CACurrentMediaTime(), drift = 0;
    os_unfair_lock_lock(&stream_lock);
    stream.callback_at = now;
    if (!usb_paused) {
        if (bt_ready(&bt.grips_primed, &stream.head, &stream.count)) {
            unsigned queued = stream.count;
            audio_pull(&stream, mix, BT_FRAMES, now);
            // Follow the mixer's clock with at most 0.2% of the period.
            drift = fmax(-1, fmin(1, ((double)queued - BT_PRIME) / BT_PRIME)) * .002;
        }
#ifdef WM_USB_SPEAKER
        for (unsigned i = 0; i < DS_SOURCES; i++) {
            SpeakerRing *ring = &speaker.sources[i];
            ring->hold = !bt_ready(&bt.voice_primed[i], &ring->head, &ring->count);
        }
        speaker_pull(&speaker, mix, BT_FRAMES, now);
#endif
    }
    os_unfair_lock_unlock(&stream_lock);

    bt.next += BT_FRAMES / 48000. * (1 - drift);
    if (bt.next < now) bt.next = now; // a stalled write, never a burst to catch up
    dispatch_source_set_timer(bt_timer, dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(fmax(0, bt.next - CACurrentMediaTime()) * NSEC_PER_SEC)), DISPATCH_TIME_FOREVER, 0);

    int8_t grips[2 * BT_GRIP];
    if (bt_grips(&bt, mix, grips)) bt.active_until = now + 2;
    bool voice = false;
    for (unsigned i = 0; !voice && i < BT_FRAMES; i++) voice = mix[4*i] != 0;
    if (voice && bt.opus) {
        if (now >= bt.voice_until) {
            AudioConverterReset(bt.opus);
            memset(bt.voice, 0, sizeof(bt.voice));
        }
        bt.active_until = now + 2;
        bt.voice_until = now + .5;
    }
    // Leave the radio alone between effects.
    if (now >= bt.active_until) return;
    uint8_t opus[2 * BT_OPUS], report[BT_REPORT];
    bool speaking = now < bt.voice_until;
    if (speaking) {
        bt_voice(&bt, mix);
        speaking = bt_encode(&bt, opus);
    }
    unsigned size = bt_audio_report(report, &bt.counter, grips, speaking ? opus : NULL);
    bt.errors = bt_send(bt_pad, report, size) == kIOReturnSuccess ? 0 : bt.errors + 1;
    if (bt.errors == 3) atomic_store(&usb_failed, true);
}

static bool bt_attached(void)
{
    io_service_t service = bt_pad ? IOHIDDeviceGetService(bt_pad) : 0;
    return service && IORegistryEntryInPlane(service, kIOServicePlane);
}

static void bt_close(void)
{
    if (!bt_pad) return;
    dispatch_source_cancel(bt_timer);
    dispatch_sync(bt_queue, ^{}); // the last report has returned
    bt_timer = nil;
    if (bt.opus) AudioConverterDispose(bt.opus);
    bt.opus = NULL;
    IOHIDDeviceClose(bt_pad, kIOHIDOptionsTypeNone);
    CFRelease(bt_pad);
    bt_pad = NULL;
}

static bool bt_open(void)
{
    IOHIDDeviceRef pad = find_pad(@"Bluetooth");
    if (!pad) return false;
    if (IOHIDDeviceOpen(pad, kIOHIDOptionsTypeNone)) { CFRelease(pad); return false; }
    if (!bt_queue) bt_queue = dispatch_queue_create("winmac.dualsense.bluetooth",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    bt = (BtOutput){.next = CACurrentMediaTime()};
    bt_filters(&bt);
#ifdef WM_USB_SPEAKER
    bt.opus = bt_encoder();
    if (!bt.opus) fprintf(stderr, "winmac_metal: no Opus encoder, DualSense speaker stays silent on Bluetooth\n");
#endif
    bt_pad = pad;
    bt_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, DISPATCH_TIMER_STRICT, 0, bt_queue);
    dispatch_source_set_event_handler(bt_timer, ^{ @autoreleasepool { bt_tick(); } });
    dispatch_source_set_timer(bt_timer, DISPATCH_TIME_NOW, DISPATCH_TIME_FOREVER, 0);
    dispatch_resume(bt_timer);
    return true;
}
