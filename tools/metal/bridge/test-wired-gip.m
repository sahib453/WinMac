// Offline mock tests only. No USB device is opened.
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

static unsigned pm_requests, pm_releases;
static bool pm_deny;

static IOReturn request_display(CFStringRef type, IOPMAssertionLevel level,
    CFStringRef name, IOPMAssertionID *id)
{
    assert(CFEqual(type, kIOPMAssertPreventUserIdleDisplaySleep));
    assert(level == kIOPMAssertionLevelOn && name);
    ++pm_requests;
    if (pm_deny) return kIOReturnNotPermitted;
    *id = 42;
    return kIOReturnSuccess;
}

static IOReturn release_display(IOPMAssertionID id)
{
    assert(id == 42);
    ++pm_releases;
    return kIOReturnSuccess;
}

#define IOPMAssertionCreateWithName request_display
#define IOPMAssertionRelease release_display
#include "wired-gip.h"

typedef struct {
    UInt8 direction, number, type;
    UInt16 size;
} MockPipe;

typedef struct {
    IOReturn result;
    uint8_t data[64];
    UInt32 length;
    double delay_sec;
    bool stall;
} MockStep;

typedef struct {
    IOUSBInterfaceInterface500 *vtable;
    IOUSBInterfaceInterface500 ops;
    UInt16 vendor, product;
    UInt8 intf_number, intf_class, intf_sub, intf_proto, num_endpoints;
    UInt32 location;
    MockPipe pipes[3];
    IOReturn open_rc;
    bool stall_write, drop_source, complete_on_close, source_released;
    double abort_delay;
    uint8_t *pending_buffer;
    MockStep steps[16];
    size_t step_count, step_pos;

    unsigned opens, closes, writes, reads, aborts;
    uint8_t written[16][64];
    UInt32 written_len[16];

    CFRunLoopSourceRef source;
    CFRunLoopTimerRef timer;
    IOAsyncCallback1 pending_cb;
    void *pending_ref;
    IOReturn pending_rc;
    UInt32 pending_bytes;
    bool pending;
    UInt8 pending_pipe;
} MockPad;

static MockPad *mock_from(void *self)
{
    return (MockPad *)self;
}

static double fake_now;
static double mock_clock_fn(void)
{
    return fake_now;
}

static void mock_reset_globals(void)
{
    memset(gip_devices, 0, sizeof(gip_devices));
    gip_publish((GipSample){0});
    pm_requests = pm_releases = 0;
    pm_deny = false;
    gip_hyperx_timeout = gip_handshake_timeout = 0.06;
    gip_write_timeout = 0.04;
    gip_abort_drain_timeout = 0.05;
    gip_clock = NULL;
}

static void mock_fire_pending(MockPad *m)
{
    if (!m->pending) return;
    IOAsyncCallback1 cb = m->pending_cb;
    void *ref = m->pending_ref;
    IOReturn rc = m->pending_rc;
    UInt32 bytes = m->pending_bytes;
    m->pending = false;
    m->pending_cb = NULL;
    m->pending_ref = NULL;
    if (cb) cb(ref, rc, (void *)(uintptr_t)bytes);
}

static void mock_source_perform(void *info)
{
    mock_fire_pending((MockPad *)info);
}

static void mock_timer_fire(CFRunLoopTimerRef timer, void *info)
{
    (void)timer;
    MockPad *m = info;
    if (m->timer) {
        CFRunLoopTimerInvalidate(m->timer);
        CFRelease(m->timer);
        m->timer = NULL;
    }
    mock_fire_pending(m);
}

static void mock_schedule_pending(MockPad *m, double delay_sec)
{
    if (delay_sec <= 0) {
        CFRunLoopSourceSignal(m->source);
        CFRunLoopWakeUp(CFRunLoopGetCurrent());
        return;
    }
    CFRunLoopTimerContext tctx = { .info = m };
    m->timer = CFRunLoopTimerCreate(NULL, CFAbsoluteTimeGetCurrent() + delay_sec,
        0, 0, 0, mock_timer_fire, &tctx);
    CFRunLoopAddTimer(CFRunLoopGetCurrent(), m->timer, CFSTR("winmac.gip.io"));
}

static void mock_source_release(const void *info)
{
    ((MockPad *)info)->source_released = true;
}

static IOReturn mock_create_source(void *self, CFRunLoopSourceRef *out)
{
    MockPad *m = mock_from(self);
    if (!m->source) {
        CFRunLoopSourceContext ctx = {
            .info = m, .perform = mock_source_perform, .release = mock_source_release
        };
        m->source = CFRunLoopSourceCreate(NULL, 0, &ctx);
    }
    // The plugin and the caller each own a reference.
    *out = (CFRunLoopSourceRef)CFRetain(m->source);
    return kIOReturnSuccess;
}

static IOReturn mock_open(void *self)
{
    MockPad *m = mock_from(self);
    ++m->opens;
    return m->open_rc;
}

static IOReturn mock_close(void *self)
{
    MockPad *m = mock_from(self);
    ++m->closes;
    if (m->pending) {
        // Simulate a completion at teardown after the drain expired. Both
        // transfer storage and callback context must still be valid here.
        assert(m->complete_on_close && !CFRunLoopSourceIsValid(m->source));
        if (m->stall_write) assert(m->pending_buffer[0] == 0x05);
        else m->pending_buffer[0] = 0x20;
        mock_fire_pending(m);
    }
    return kIOReturnSuccess;
}

static IOReturn mock_intf_num(void *self, UInt8 *v) { *v = mock_from(self)->intf_number; return 0; }
static IOReturn mock_intf_cls(void *self, UInt8 *v) { *v = mock_from(self)->intf_class; return 0; }
static IOReturn mock_intf_sub(void *self, UInt8 *v) { *v = mock_from(self)->intf_sub; return 0; }
static IOReturn mock_intf_proto(void *self, UInt8 *v) { *v = mock_from(self)->intf_proto; return 0; }
static IOReturn mock_vendor(void *self, UInt16 *v) { *v = mock_from(self)->vendor; return 0; }
static IOReturn mock_product(void *self, UInt16 *v) { *v = mock_from(self)->product; return 0; }
static IOReturn mock_num_eps(void *self, UInt8 *v) { *v = mock_from(self)->num_endpoints; return 0; }
static IOReturn mock_location(void *self, UInt32 *v) { *v = mock_from(self)->location; return 0; }

static IOReturn mock_pipe_props(void *self, UInt8 pipe, UInt8 *dir, UInt8 *num,
    UInt8 *type, UInt16 *size, UInt8 *interval)
{
    MockPad *m = mock_from(self);
    if (pipe < 1 || pipe > m->num_endpoints || pipe > 2) return kIOReturnBadArgument;
    *dir = m->pipes[pipe].direction;
    *num = m->pipes[pipe].number;
    *type = m->pipes[pipe].type;
    *size = m->pipes[pipe].size;
    *interval = 4;
    return kIOReturnSuccess;
}

static IOReturn mock_abort_pipe(void *self, UInt8 pipe)
{
    MockPad *m = mock_from(self);
    ++m->aborts;
    if (m->timer) {
        CFRunLoopTimerInvalidate(m->timer);
        CFRelease(m->timer);
        m->timer = NULL;
    }
    if (m->pending && m->pending_pipe == pipe) {
        m->pending_rc = kIOReturnAborted;
        m->pending_bytes = 0;
        if (!m->complete_on_close) mock_schedule_pending(m, m->abort_delay);
    }
    return kIOReturnSuccess;
}

static IOReturn mock_write_async(void *self, UInt8 pipe, void *buf, UInt32 size,
    IOAsyncCallback1 cb, void *ref)
{
    MockPad *m = mock_from(self);
    if (m->writes < 16 && size <= 64) {
        memcpy(m->written[m->writes], buf, size);
        m->written_len[m->writes] = size;
    }
    ++m->writes;
    m->pending = true;
    m->pending_pipe = pipe;
    m->pending_cb = cb;
    m->pending_ref = ref;
    m->pending_buffer = buf;
    m->pending_rc = kIOReturnSuccess;
    m->pending_bytes = size;
    if (!m->stall_write) mock_schedule_pending(m, 0);
    return kIOReturnSuccess;
}

static IOReturn mock_read_async(void *self, UInt8 pipe, void *buf, UInt32 size,
    IOAsyncCallback1 cb, void *ref)
{
    MockPad *m = mock_from(self);
    ++m->reads;
    m->pending = true;
    m->pending_pipe = pipe;
    m->pending_cb = cb;
    m->pending_ref = ref;
    m->pending_buffer = buf;
    if (m->step_pos >= m->step_count) {
        m->pending_rc = kIOReturnNoDevice;
        m->pending_bytes = 0;
        mock_schedule_pending(m, 0);
        return kIOReturnSuccess;
    }
    MockStep *step = &m->steps[m->step_pos++];
    if (step->stall) {
        if (m->drop_source) CFRunLoopSourceInvalidate(m->source);
        return kIOReturnSuccess;
    }
    if (step->result == kIOReturnSuccess) {
        UInt32 copy = step->length <= size ? step->length : size;
        memcpy(buf, step->data, copy);
        m->pending_rc = kIOReturnSuccess;
        m->pending_bytes = copy;
    } else {
        m->pending_rc = step->result;
        m->pending_bytes = 0;
    }
    mock_schedule_pending(m, step->delay_sec);
    return kIOReturnSuccess;
}

static IOReturn mock_forbidden_to(void *self, UInt8 pipe, void *buf, UInt32 *size,
    UInt32 no_data_to, UInt32 comp_to)
{
    (void)self; (void)pipe; (void)buf; (void)size; (void)no_data_to; (void)comp_to;
    assert(!"ReadPipeTO must never be called on interrupt endpoints");
    return kIOReturnBadArgument;
}

static void mock_init(MockPad *m, UInt16 vendor, UInt16 product, UInt8 ep_num)
{
    memset(m, 0, sizeof(*m));
    m->vtable = &m->ops;
    m->ops.CreateInterfaceAsyncEventSource = mock_create_source;
    m->ops.USBInterfaceOpen = mock_open;
    m->ops.USBInterfaceClose = mock_close;
    m->ops.GetInterfaceNumber = mock_intf_num;
    m->ops.GetInterfaceClass = mock_intf_cls;
    m->ops.GetInterfaceSubClass = mock_intf_sub;
    m->ops.GetInterfaceProtocol = mock_intf_proto;
    m->ops.GetDeviceVendor = mock_vendor;
    m->ops.GetDeviceProduct = mock_product;
    m->ops.GetNumEndpoints = mock_num_eps;
    m->ops.GetLocationID = mock_location;
    m->ops.GetPipeProperties = mock_pipe_props;
    m->ops.AbortPipe = mock_abort_pipe;
    m->ops.ReadPipeAsync = mock_read_async;
    m->ops.WritePipeAsync = mock_write_async;
    m->ops.ReadPipeTO = mock_forbidden_to;

    m->vendor = vendor;
    m->product = product;
    m->intf_number = 0;
    m->intf_class = 0xff;
    m->intf_sub = 0x47;
    m->intf_proto = 0xd0;
    m->num_endpoints = 2;
    m->location = 0x14100000;
    m->pipes[1] = (MockPipe){ kUSBIn, ep_num, kUSBInterrupt, 64 };
    m->pipes[2] = (MockPipe){ kUSBOut, ep_num, kUSBInterrupt, 64 };
}

static void mock_cleanup(MockPad *m)
{
    if (m->timer) {
        CFRunLoopTimerInvalidate(m->timer);
        CFRelease(m->timer);
        m->timer = NULL;
    }
    if (m->source) {
        assert(!CFRunLoopContainsSource(CFRunLoopGetCurrent(), m->source, CFSTR("winmac.gip.io")));
        CFRunLoopSourceInvalidate(m->source);
        CFRelease(m->source);
        assert(m->source_released);
        m->source = NULL;
    }
}

static void mock_add_pkt(MockPad *m, const uint8_t *bytes, UInt32 len, double delay_sec)
{
    assert(m->step_count < 16);
    MockStep *s = &m->steps[m->step_count++];
    s->result = kIOReturnSuccess;
    memcpy(s->data, bytes, len);
    s->length = len;
    s->delay_sec = delay_sec;
}

static void mock_add_err(MockPad *m, IOReturn rc)
{
    assert(m->step_count < 16);
    MockStep *s = &m->steps[m->step_count++];
    s->result = rc;
}

static void mock_add_stall(MockPad *m)
{
    assert(m->step_count < 16);
    MockStep *s = &m->steps[m->step_count++];
    s->stall = true;
}

static void test_decode(void)
{
    uint8_t bytes[36] = {0x20, 0, 1, 32};
    GipSample s = {0};
    assert(!gip_decode(NULL, 18, &s));
    assert(!gip_decode(bytes, 18, NULL));
    assert(!gip_decode(bytes, 35, &s));
    bytes[3] = 13;
    assert(!gip_decode(bytes, 18, &s));
    bytes[3] = 14;
    for (int n = 0; n < 18; ++n) assert(!gip_decode(bytes, n, &s));
    bytes[0] = 0x03;
    assert(!gip_decode(bytes, 18, &s));
    bytes[0] = 0x20;
    uint8_t bad_flags[] = { 0x01, 0x10, 0x20, 0x40, 0x80 };
    for (size_t i = 0; i < sizeof(bad_flags); ++i) {
        bytes[1] = bad_flags[i];
        assert(!gip_decode(bytes, 18, &s));
    }
    assert(!s.packet);
    bytes[1] = 0;

    for (int bit = 0; bit < 16; bit++) {
        bytes[4] = (uint8_t)(1u << bit);
        bytes[5] = (uint8_t)((1u << bit) >> 8);
        assert(gip_decode(bytes, 18, &s));
        assert(s.buttons == ((1u << bit) >> 2));
    }

    uint8_t axes[36] = {0x20,0,255,32, 0x14,0x21, 0xff,3,0,2, 0,0x80,0xff,0x7f,1,0,0xff,0xff};
    assert(gip_decode(axes, sizeof(axes), &s));
    assert(s.packet == 17 && s.buttons == (1 | 4 | 0x40 | 0x800));
    assert(s.triggers[0] == 1. && s.triggers[1] == 512./1023.);
    assert(s.sticks[0] == -1. && s.sticks[1] == 1.);
    assert(s.sticks[2] == 1./32767. && s.sticks[3] == -1./32767.);

    // Out-of-range trigger values must be rejected without mutating previous state.
    GipSample snapshot = s;
    uint8_t bad_lt[18] = {0x20, 0, 2, 14, 0xff, 0xff, 0x00, 0x04, 0, 0};
    uint8_t bad_rt[18] = {0x20, 0, 3, 14, 0xff, 0xff, 0, 0, 0x01, 0x04};
    assert(!gip_decode(bad_lt, sizeof(bad_lt), &s));
    assert(!gip_decode(bad_rt, sizeof(bad_rt), &s));
    assert(memcmp(&s, &snapshot, sizeof(s)) == 0);
}

static unsigned poll_launches;
static bool poll_last_mode;
static void test_launch_cb(bool experimental)
{
    ++poll_launches;
    poll_last_mode = experimental;
}

static void test_poll_mode_capture(void)
{
    mock_reset_globals();
    gip_started = false;
    poll_launches = 0;

    GipSample latest = { .connection = 7, .packet = 3, .buttons = 0x10 };
    gip_publish(latest);

    // First call in normal mode (buttons = 0).
    GipSample req = { .op = 13, .buttons = 0 };
    gip_poll_with(&req, test_launch_cb);
    assert(poll_launches == 1 && !poll_last_mode);
    assert(req.op == 0 && req.connection == 7 && req.packet == 3 && req.buttons == 0x10);

    // Later call trying buttons = 1 must not change captured mode or relaunch.
    req = (GipSample){ .op = 13, .buttons = 1 };
    gip_poll_with(&req, test_launch_cb);
    assert(poll_launches == 1 && req.op == 0 && req.buttons == 0x10);

    // Reset and verify experimental capture (buttons = 1) prior to overwrite.
    gip_started = false;
    poll_launches = 0;
    gip_publish((GipSample){0});
    req = (GipSample){ .op = 13, .buttons = 1 };
    gip_poll_with(&req, test_launch_cb);
    assert(poll_launches == 1 && poll_last_mode);
    assert(req.op == 0 && req.connection == 0 && req.buttons == 0);
}

static void test_detection_and_filters(void)
{
    mock_reset_globals();
    const UInt16 expected_vendors[] = {
        0x03f0, 0x044f, 0x045e, 0x0e6f, 0x0f0d, 0x10f5, 0x1532, 0x20d6, 0x24c6, 0x2dc8,
        0x2e24, 0x2e95, 0x3285, 0x3537, 0x0b05, 0x0738, 0x294b, 0x366c,
    };
    for (size_t i = 0; i < sizeof(expected_vendors) / sizeof(expected_vendors[0]); ++i) {
        assert(gip_is_known_vendor(expected_vendors[i]));
    }
    assert(!gip_is_known_vendor(0x1234));
    assert(!gip_is_known_vendor(0x054c));

    // Unlisted vendor blocked before open in normal mode.
    MockPad unlisted;
    mock_init(&unlisted, 0x1234, 0x5678, 1);
    assert(!gip_try_interface(&unlisted.vtable, 1001, true, false));
    assert(unlisted.opens == 0 && unlisted.writes == 0);
    mock_cleanup(&unlisted);

    // Non-zero interface or wrong class/subclass/protocol blocked before open even in experimental mode.
    MockPad wrong_intf;
    mock_init(&wrong_intf, 0x1234, 0x5678, 1);
    wrong_intf.intf_number = 1;
    assert(!gip_try_interface(&wrong_intf.vtable, 1002, false, true));
    assert(wrong_intf.opens == 0);
    wrong_intf.intf_number = 0;
    wrong_intf.intf_proto = 0x01;
    assert(!gip_try_interface(&wrong_intf.vtable, 1003, false, true));
    assert(wrong_intf.opens == 0);
    mock_cleanup(&wrong_intf);

    // Both modes skip accessories and unsupported startup protocols.
    const UInt16 excl[][2] = {
        { 0x0e6f, 0x0165 }, { 0x0f0d, 0x0067 }, { 0x24c6, 0x541a },
        { 0x24c6, 0x542a }, { 0x24c6, 0x543a }, { 0x0f0d, 0x01b2 },
        { 0x045e, 0x02e6 }, { 0x045e, 0x02fe }, { 0x045e, 0x091e },
    };
    for (size_t i = 0; i < sizeof(excl) / sizeof(excl[0]); ++i) {
        MockPad ex;
        mock_init(&ex, excl[i][0], excl[i][1], 1);
        assert(!gip_try_interface(&ex.vtable, 1100 + i, true, false));
        assert(!gip_try_interface(&ex.vtable, 1200 + i, true, true));
        assert(ex.opens == 0 && ex.writes == 0);
        mock_cleanup(&ex);
    }

    // Invalid endpoint layout rejected before any write and interface closed cleanly.
    MockPad bad_ep;
    mock_init(&bad_ep, 0x1234, 0x5678, 1);
    bad_ep.pipes[1].type = kUSBBulk;
    assert(!gip_try_interface(&bad_ep.vtable, 1300, false, true));
    assert(bad_ep.opens == 1 && bad_ep.closes == 1 && bad_ep.writes == 0);
    mock_cleanup(&bad_ep);

    // Duplicate IN endpoint rejected before any write.
    MockPad dup_in;
    mock_init(&dup_in, 0x1234, 0x5678, 1);
    dup_in.pipes[2].direction = kUSBIn;
    assert(!gip_try_interface(&dup_in.vtable, 1301, false, true));
    assert(dup_in.opens == 1 && dup_in.closes == 1 && dup_in.writes == 0);
    mock_cleanup(&dup_in);

    // Experimental vendor WITH strict interface 0 ff:47:d0 + 2 interrupt endpoints works.
    MockPad exp_ok;
    mock_init(&exp_ok, 0x1234, 0x9999, 3);
    uint8_t report[18] = {0x20, 0, 1, 14, 0x10, 0, 0, 0, 0, 0};
    mock_add_pkt(&exp_ok, report, sizeof(report), 0);
    mock_add_err(&exp_ok, kIOReturnNoDevice);
    assert(gip_try_interface(&exp_ok.vtable, 1302, false, true));
    assert(exp_ok.opens == 1 && exp_ok.closes == 1 && exp_ok.writes == 1);
    assert(pm_requests == 1 && pm_releases == 1 && gip_latest.connection == 0);
    mock_cleanup(&exp_ok);

    // Claimed device (kIOReturnExclusiveAccess) is not seized, not written, and backed off.
    mock_reset_globals();
    fake_now = 100.0;
    gip_clock = mock_clock_fn;
    MockPad claimed;
    mock_init(&claimed, 0x03f0, 0x08b6, 1);
    claimed.open_rc = kIOReturnExclusiveAccess;
    assert(!gip_try_interface(&claimed.vtable, 1400, true, false));
    assert(claimed.opens == 1 && claimed.closes == 0 && claimed.writes == 0);
    // Immediate retry within backoff must not re-open.
    fake_now = 102.0;
    assert(!gip_try_interface(&claimed.vtable, 1400, true, false));
    assert(claimed.opens == 1);
    mock_cleanup(&claimed);
}

static void test_hyperx_startup_display_and_idle_hold(bool denied)
{
    mock_reset_globals();
    pm_deny = denied;
    gip_hyperx_timeout = 0.05;

    MockPad hx;
    mock_init(&hx, 0x03f0, 0x08b6, 1);
    uint8_t status[18] = {0x03, 0, 1, 14};
    uint8_t announce[12] = {0x02, 0x20, 1, 8};
    uint8_t bad_report[18] = {0x20, 0, 2, 14, 0, 0, 0xff, 0x04, 0, 0};
    uint8_t report1[18] = {0x20, 0, 3, 14, 0x10, 0, 0, 0, 0, 0};
    uint8_t report2[18] = {0x20, 0, 4, 14, 0x20, 0, 0, 0, 0, 0};
    mock_add_pkt(&hx, status, sizeof(status), 0);
    mock_add_pkt(&hx, announce, sizeof(announce), 0);
    mock_add_pkt(&hx, bad_report, sizeof(bad_report), 0);
    mock_add_pkt(&hx, report1, sizeof(report1), 0);
    // Delay report2 longer than handshake timeout to verify idle hold after first valid report.
    mock_add_pkt(&hx, report2, sizeof(report2), 0.12);
    mock_add_err(&hx, kIOReturnNoDevice);

    assert(gip_try_interface(&hx.vtable, 2000 + denied, true, false));
    assert(hx.opens == 1 && hx.closes == 1 && hx.aborts == 0);
    assert(hx.writes == 2);
    const uint8_t want1[5] = { 0x05, 0x20, 1, 1, 0 };
    const uint8_t want2[5] = { 0x05, 0x20, 2, 1, 0 };
    assert(hx.written_len[0] == 5 && memcmp(hx.written[0], want1, 5) == 0);
    assert(hx.written_len[1] == 5 && memcmp(hx.written[1], want2, 5) == 0);
    assert(pm_requests == 1 && pm_releases == !denied && !gip_latest.connection);
    mock_cleanup(&hx);
}

static void test_announce_and_reboot(void)
{
    mock_reset_globals();
    MockPad pad;
    mock_init(&pad, 0x0e6f, 0x0161, 1);
    uint8_t announce[12] = {2, 0x20, 1, 8};
    uint8_t accessory[12] = {2, 0x21, 1, 8};
    uint8_t held[18] = {0x20, 0, 1, 14, 0x10};
    mock_add_pkt(&pad, announce, 4, 0);
    mock_add_pkt(&pad, accessory, sizeof(accessory), 0);
    mock_add_pkt(&pad, held, sizeof(held), 0);
    mock_add_pkt(&pad, announce, sizeof(announce), 0);
    mock_add_stall(&pad);
    assert(gip_try_interface(&pad.vtable, 6000, true, false));
    assert(pad.writes == 1 && pad.reads == 4 && pad.closes == 1);
    assert(!gip_latest.connection && pm_requests == 1 && pm_releases == 1);
    mock_cleanup(&pad);

    mock_init(&pad, 0x045e, 0x0b12, 1);
    for (unsigned i = 0; i < GIP_MAX_ANNOUNCE_RETRIES + 2; i++)
        mock_add_pkt(&pad, announce, sizeof(announce), 0);
    assert(!gip_try_interface(&pad.vtable, 6001, true, false));
    assert(pad.writes == 1 + GIP_MAX_ANNOUNCE_RETRIES && pad.closes == 1);
    mock_cleanup(&pad);
}

static void test_microsoft_extra_startup(UInt16 product)
{
    mock_reset_globals();
    MockPad ms;
    // Exercise a different interrupt endpoint number.
    mock_init(&ms, 0x045e, product, 2);
    uint8_t announce[12] = {0x02, 0x20, 1, 8};
    uint8_t report[18] = {0x20, 0, 1, 14, 0x10, 0, 0, 0, 0, 0};
    mock_add_pkt(&ms, announce, sizeof(announce), 0);
    mock_add_pkt(&ms, report, sizeof(report), 0);
    mock_add_err(&ms, kIOReturnNoDevice);

    assert(gip_try_interface(&ms.vtable, 3000 + product, true, false));
    assert(ms.opens == 1 && ms.closes == 1 && ms.aborts == 0);
    assert(ms.writes == 4);
    const uint8_t w0[5] = { 0x05, 0x20, 1, 0x01, 0x00 };
    const uint8_t w1[5] = { 0x05, 0x20, 2, 0x0f, 0x06 };
    const uint8_t w2[5] = { 0x05, 0x20, 3, 0x01, 0x00 };
    const uint8_t w3[5] = { 0x05, 0x20, 4, 0x0f, 0x06 };
    assert(ms.written_len[0] == 5 && memcmp(ms.written[0], w0, 5) == 0);
    assert(ms.written_len[1] == 5 && memcmp(ms.written[1], w1, 5) == 0);
    assert(ms.written_len[2] == 5 && memcmp(ms.written[2], w2, 5) == 0);
    assert(ms.written_len[3] == 5 && memcmp(ms.written[3], w3, 5) == 0);
    // Ensure no rumble (0x09) or auth (0x06) packets were ever sent.
    for (unsigned i = 0; i < ms.writes; ++i) {
        assert(ms.written[i][0] != 0x09 && ms.written[i][0] != 0x06);
    }
    assert(pm_requests == 1 && pm_releases == 1 && !gip_latest.connection);
    mock_cleanup(&ms);
}

static void test_cancel_lifetime(void)
{
    for (int i = 0; i < 4; ++i) {
        mock_reset_globals();
        MockPad pad;
        mock_init(&pad, 0x03f0, 0x08b6, 1);
        pad.abort_delay = 0.005;
        pad.complete_on_close = i != 0;
        pad.stall_write = i == 2;
        pad.drop_source = i == 3;
        mock_add_stall(&pad);
        assert(!gip_try_interface(&pad.vtable, 4100 + i, true, false));
        assert(pad.opens == 1 && pad.closes == 1 && pad.aborts == 1);
        assert(!pad.pending && !pad.timer && !gip_latest.connection);
        assert((bool)CFRunLoopSourceIsValid(pad.source) == !pad.complete_on_close);
        mock_cleanup(&pad);
    }
}

static void test_timeout_backoff_and_fallback(void)
{
    mock_reset_globals();
    gip_handshake_timeout = 0.04;
    gip_write_timeout = 0.03;

    // 1. Silent experimental device must time out, abort IN pipe, clean up, and not monopolize.
    MockPad silent;
    mock_init(&silent, 0x1234, 0x0001, 1);
    mock_add_stall(&silent);
    assert(!gip_try_interface(&silent.vtable, 4001, false, true));
    assert(silent.opens == 1 && silent.closes == 1 && silent.aborts == 1);
    assert(pm_requests == 0 && pm_releases == 0 && gip_latest.connection == 0);
    // Immediate retry must be suppressed by backoff.
    assert(!gip_try_interface(&silent.vtable, 4001, false, true));
    assert(silent.opens == 1);
    assert(gip_device_slot(4001, gip_now())->failures == 0);
    mock_cleanup(&silent);

    // 2. Fallback: a working HyperX pad immediately succeeds after the silent device timed out.
    MockPad fallback_hx;
    mock_init(&fallback_hx, 0x03f0, 0x08b6, 1);
    uint8_t ok_report[18] = {0x20, 0, 1, 14, 0x10, 0, 0, 0, 0, 0};
    mock_add_pkt(&fallback_hx, ok_report, sizeof(ok_report), 0);
    mock_add_err(&fallback_hx, kIOReturnNoDevice);
    assert(gip_try_interface(&fallback_hx.vtable, 4002, true, false));
    assert(fallback_hx.opens == 1 && fallback_hx.closes == 1 && fallback_hx.aborts == 0);
    assert(pm_requests == 1 && pm_releases == 1 && gip_latest.connection == 0);
    mock_cleanup(&fallback_hx);

    // 3. Stalled OUT pipe during startup must time out, abort OUT pipe, close cleanly, and back off.
    MockPad bad_out;
    mock_init(&bad_out, 0x1234, 0x0002, 1);
    bad_out.stall_write = true;
    assert(!gip_try_interface(&bad_out.vtable, 4003, false, true));
    assert(bad_out.opens == 1 && bad_out.closes == 1 && bad_out.aborts == 1);
    assert(!gip_try_interface(&bad_out.vtable, 4003, false, true));
    assert(bad_out.opens == 1);
    mock_cleanup(&bad_out);

    // 4. Verify exponential backoff intervals (5s -> 10s -> 20s) without hammering.
    mock_reset_globals();
    fake_now = 10.0;
    gip_clock = mock_clock_fn;
    MockPad flaky;
    mock_init(&flaky, 0x2dc8, 0x2000, 1);
    flaky.open_rc = kIOReturnExclusiveAccess;

    assert(!gip_try_interface(&flaky.vtable, 4004, true, false));
    assert(flaky.opens == 1);
    fake_now = 14.9;
    assert(!gip_try_interface(&flaky.vtable, 4004, true, false));
    assert(flaky.opens == 1);
    fake_now = 15.0;
    assert(!gip_try_interface(&flaky.vtable, 4004, true, false));
    assert(flaky.opens == 2);
    fake_now = 24.9;
    assert(!gip_try_interface(&flaky.vtable, 4004, true, false));
    assert(flaky.opens == 2);
    fake_now = 25.0;
    assert(!gip_try_interface(&flaky.vtable, 4004, true, false));
    assert(flaky.opens == 3);
    // Replugging yields a new entry_id and retries immediately.
    assert(!gip_try_interface(&flaky.vtable, 4005, true, false));
    assert(flaky.opens == 4);
    mock_cleanup(&flaky);
}

typedef struct {
    IOUSBDeviceInterface500 *vtable;
    IOUSBDeviceInterface500 ops;
    UInt16 vendor, product;
    UInt8 config;
    unsigned opens, closes, sets;
    bool busy, race;
    uint8_t descriptor[32];
} MockDevice;

static IOReturn dev_vendor(void *s, UInt16 *v) { *v = ((MockDevice *)s)->vendor; return 0; }
static IOReturn dev_product(void *s, UInt16 *v) { *v = ((MockDevice *)s)->product; return 0; }
static IOReturn dev_config(void *s, UInt8 *v) { *v = ((MockDevice *)s)->config; return 0; }

static IOReturn dev_desc(void *s, UInt8 i, IOUSBConfigurationDescriptorPtr *p)
{
    assert(!i);
    *p = (IOUSBConfigurationDescriptorPtr)((MockDevice *)s)->descriptor;
    return 0;
}

static IOReturn dev_open(void *s)
{
    MockDevice *d = s;
    ++d->opens;
    if (d->race) d->config = 1;
    return d->busy ? kIOReturnExclusiveAccess : 0;
}

static IOReturn dev_set(void *s, UInt8 v)
{
    MockDevice *d = s;
    assert(!d->config && v == 1 && d->opens > d->closes);
    ++d->sets;
    d->config = v;
    return 0;
}

static IOReturn dev_close(void *s) { ++((MockDevice *)s)->closes; return 0; }

static void test_fresh_plug(void)
{
    MockDevice d = {
        .ops = { .GetDeviceVendor = dev_vendor, .GetDeviceProduct = dev_product,
            .GetConfiguration = dev_config, .GetConfigurationDescriptorPtr = dev_desc,
            .USBDeviceOpen = dev_open, .USBDeviceClose = dev_close, .SetConfiguration = dev_set },
        .vendor = 0x03f0, .product = 0x08b6,
        .descriptor = {9, 2, 32, 0, 1, 1, 0, 0xa0, 250, 9, 4, 0, 0, 2, 0xff, 0x47, 0xd0, 0,
            7, 5, 0x81, 3, 64, 0, 4, 7, 5, 1, 3, 64, 0, 4},
    };
    d.vtable = &d.ops;
    GipDeviceState slot = {0};
    for (unsigned i = 0; i < 32; i++) assert(!gip_config_layout(d.descriptor, i));
    const uint8_t fields[] = {11, 16, 20, 21, 24, 27, 30};
    for (size_t i = 0; i < sizeof(fields); i++) {
        uint8_t copy[32];
        memcpy(copy, d.descriptor, sizeof(copy));
        unsigned field = fields[i];
        if (field == 24) copy[field] = 0;
        else copy[field] ^= field == 27 ? 0x80 : 0x40;
        assert(!gip_config_layout(copy, sizeof(copy)));
    }
    assert(gip_configure_device(&d.vtable, &slot, false));
    assert(d.config == 1 && d.sets == 1 && d.opens == 1 && d.closes == 1);
    assert(!gip_configure_device(&d.vtable, &slot, false));
    assert(d.opens == 1 && d.sets == 1);
    d.config = 0;
    d.race = true;
    assert(!gip_configure_device(&d.vtable, &slot, false));
    assert(d.sets == 1 && d.opens == 2 && d.closes == 2);
    d.config = 0;
    d.race = false;
    d.busy = true;
    assert(!gip_configure_device(&d.vtable, &slot, false));
    assert(!d.config && d.opens == 3 && d.closes == 2);
    d.busy = false;
    d.vendor = 0x1234;
    assert(!gip_configure_device(&d.vtable, &slot, false));
    assert(slot.skip && d.opens == 3);
    slot = (GipDeviceState){0};
    assert(gip_configure_device(&d.vtable, &slot, true));
    assert(d.config == 1 && d.sets == 2);
    d.config = 0;
    d.vendor = 0x045e;
    d.product = 0x02e6;
    assert(!gip_configure_device(&d.vtable, &slot, true));
    assert(slot.skip && !d.config && d.opens == 4);
}

int main(void)
{
    test_fresh_plug();
    test_decode();
    test_poll_mode_capture();
    test_detection_and_filters();
    test_hyperx_startup_display_and_idle_hold(false);
    test_hyperx_startup_display_and_idle_hold(true);
    test_announce_and_reboot();
    test_microsoft_extra_startup(0x02ea);
    test_microsoft_extra_startup(0x0b00);
    test_cancel_lifetime();
    test_timeout_backoff_and_fallback();
    puts("Wired GIP detection, startup, report, fallback and cleanup checks passed");
}
