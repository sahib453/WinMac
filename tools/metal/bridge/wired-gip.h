// Input-only Xbox Game Input Protocol (GIP) over USB. The worker owns every
// USB object. A game poll only copies the latest complete sample.
#pragma once
#import <Foundation/Foundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <IOKit/usb/IOUSBHostFamilyDefinitions.h>
#include <IOKit/usb/IOUSBLib.h>
#include <math.h>
#include <os/lock.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include "dualsense.h"

typedef IOUSBDeviceInterface500 **GipDevice;
typedef IOUSBInterfaceInterface500 **GipInterface;
typedef struct wm_dualsense GipSample;

enum {
    GIP_MAX_PACKET = 512,
    GIP_BACKOFF_SLOTS = 32,
    GIP_MAX_ANNOUNCE_RETRIES = 4,
};

static os_unfair_lock gip_lock = OS_UNFAIR_LOCK_INIT;
static GipSample gip_latest;
static bool gip_started;
static double gip_handshake_timeout = 10.0;
static double gip_hyperx_timeout = 60.0;
static double gip_write_timeout = 1.0;
static double gip_abort_drain_timeout = 0.25;
static double (*gip_clock)(void);

// Known Xbox GIP controller vendors enabled in normal mode.
static const UInt16 gip_known_vendors[] = {
    0x03f0, 0x044f, 0x045e, 0x0738, 0x0b05, 0x0e6f, 0x0f0d,
    0x10f5, 0x1532, 0x20d6, 0x24c6, 0x294b, 0x2dc8,
    0x2e24, 0x2e95, 0x3285, 0x3537, 0x366c,
};

typedef struct {
    UInt16 vendor, product;
    const char *reason;
} GipExcluded;

// Never send controller startup to known receivers or other accessories.
// Skip pads that need a separate handshake or a motor pulse to start.
static const GipExcluded gip_excluded_devices[] = {
    { 0x045e, 0x02e6, "wireless adapter" },
    { 0x045e, 0x02f9, "wireless adapter" },
    { 0x045e, 0x02fe, "wireless adapter" },
    { 0x045e, 0x091e, "wireless adapter" },
    { 0x0738, 0x4503, "wheel" },
    { 0x0f0d, 0x0151, "wheel" },
    { 0x0f0d, 0x0152, "wheel" },
    { 0x0f0d, 0x01b2, "drum" },
    { 0x0e6f, 0x0165, "requires identification handshake" },
    { 0x0f0d, 0x0067, "requires identification handshake" },
    { 0x24c6, 0x541a, "requires rumble startup" },
    { 0x24c6, 0x542a, "requires rumble startup" },
    { 0x24c6, 0x543a, "requires rumble startup" },
};

typedef struct {
    uint64_t key;
    double next_try;
    double last_seen;
    unsigned failures;
    bool used;
    bool skip;
    bool logged;
} GipDeviceState;

static GipDeviceState gip_devices[GIP_BACKOFF_SLOTS];

typedef struct {
    CFRunLoopRef loop;
    CFRunLoopSourceRef source;
    CFStringRef mode;
    uint8_t data[GIP_MAX_PACKET];
    IOReturn result;
    UInt32 bytes;
    bool done;
    bool input_timeout;
} GipAsyncIO;

static double gip_now(void)
{
    if (gip_clock) return gip_clock();
    struct timespec ts = {0};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static unsigned gip_word(const uint8_t *p)
{
    return (unsigned)p[0] | ((unsigned)p[1] << 8);
}

static bool gip_is_known_vendor(UInt16 vendor)
{
    for (size_t i = 0; i < sizeof(gip_known_vendors) / sizeof(gip_known_vendors[0]); ++i) {
        if (gip_known_vendors[i] == vendor) return true;
    }
    return false;
}

static const char *gip_exclusion_reason(UInt16 vendor, UInt16 product)
{
    for (size_t i = 0; i < sizeof(gip_excluded_devices) / sizeof(gip_excluded_devices[0]); ++i) {
        if (gip_excluded_devices[i].vendor == vendor && gip_excluded_devices[i].product == product)
            return gip_excluded_devices[i].reason;
    }
    return NULL;
}

static uint8_t gip_next_seq(uint8_t *seq)
{
    uint8_t current = *seq ? *seq : 1;
    *seq = current == 255 ? 1 : (uint8_t)(current + 1);
    return current;
}

static GipDeviceState *gip_device_slot(uint64_t key, double now)
{
    size_t victim = 0;
    for (size_t i = 0; i < GIP_BACKOFF_SLOTS; ++i) {
        if (gip_devices[i].used && gip_devices[i].key == key) {
            gip_devices[i].last_seen = now;
            return &gip_devices[i];
        }
        if (!gip_devices[i].used) {
            victim = i;
            break;
        }
        if (gip_devices[i].last_seen < gip_devices[victim].last_seen) victim = i;
    }
    GipDeviceState *slot = &gip_devices[victim];
    *slot = (GipDeviceState){ .key = key, .last_seen = now, .used = true };
    return slot;
}

static void gip_record_failure(GipDeviceState *slot, double now)
{
    slot->next_try = now + fmin(60., 5. * (1u << slot->failures));
    if (slot->failures < 4) ++slot->failures;
}

static void gip_record_success(GipDeviceState *slot)
{
    slot->failures = 0;
    slot->next_try = 0;
    slot->logged = false;
}

// The first 14 payload bytes are common to standard and extended gamepad
// reports. Ignore headset, guide, status, fragmented, out-of-range trigger
// and truncated packets.
static bool gip_decode(const uint8_t *p, size_t n, GipSample *s)
{
    if (!p || !s || n < 18 || p[0] != 0x20 || p[1] != 0 || p[3] < 14 || p[3] >= 128 || p[3] > n - 4)
        return false;
    unsigned lt = gip_word(p + 6), rt = gip_word(p + 8);
    if (lt > 1023 || rt > 1023) return false;
    // GIP bits 2..15 already follow GameInput button order.
    s->buttons = gip_word(p + 4) >> 2;
    s->triggers[0] = lt / 1023.;
    s->triggers[1] = rt / 1023.;
    for (int i = 0; i < 4; ++i) s->sticks[i] = fmax(-1., (int16_t)gip_word(p + 10 + i * 2) / 32767.);
    ++s->packet;
    return true;
}

static void gip_publish(GipSample sample)
{
    os_unfair_lock_lock(&gip_lock);
    gip_latest = sample;
    os_unfair_lock_unlock(&gip_lock);
}

static void **gip_plugin(io_service_t service, CFUUIDRef type, CFUUIDRef uuid)
{
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score;
    if (IOCreatePlugInInterfaceForService(service, type, kIOCFPlugInInterfaceID, &plugin, &score) || !plugin)
        return NULL;
    void **result = NULL;
    HRESULT status = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(uuid), (LPVOID *)&result);
    (*plugin)->Release(plugin);
    return status == S_OK ? result : NULL;
}

// Pre-open check on interface metadata. Never opens or modifies the device.
static bool gip_interface_header(GipInterface usb, UInt16 *vendor, UInt16 *product)
{
    UInt8 index, count, cls, sub, proto;
    if ((*usb)->GetInterfaceNumber(usb, &index) || index != 0 ||
        (*usb)->GetInterfaceClass(usb, &cls) || cls != 0xff ||
        (*usb)->GetInterfaceSubClass(usb, &sub) || sub != 0x47 ||
        (*usb)->GetInterfaceProtocol(usb, &proto) || proto != 0xd0 ||
        (*usb)->GetNumEndpoints(usb, &count) || count != 2 ||
        (*usb)->GetDeviceVendor(usb, vendor) ||
        (*usb)->GetDeviceProduct(usb, product)) return false;
    return true;
}

// Require one interrupt IN and one interrupt OUT on interface zero.
// Read the pipe properties instead of assuming an endpoint number.
static bool gip_pipes(GipInterface usb, UInt8 *in, UInt8 *out, UInt16 *in_size)
{
    UInt8 index, count, cls, sub, proto;
    if ((*usb)->GetInterfaceNumber(usb, &index) || index != 0 ||
        (*usb)->GetInterfaceClass(usb, &cls) || cls != 0xff ||
        (*usb)->GetInterfaceSubClass(usb, &sub) || sub != 0x47 ||
        (*usb)->GetInterfaceProtocol(usb, &proto) || proto != 0xd0 ||
        (*usb)->GetNumEndpoints(usb, &count) || count != 2) return false;
    *in = *out = 0;
    *in_size = 0;
    for (UInt8 pipe = 1; pipe <= count; ++pipe) {
        UInt8 direction, number, type, interval;
        UInt16 size;
        if ((*usb)->GetPipeProperties(usb, pipe, &direction, &number, &type, &size, &interval) ||
            type != kUSBInterrupt || number == 0 || size > GIP_MAX_PACKET) return false;
        if (direction == kUSBIn) {
            if (*in || size < 18) return false;
            *in = pipe;
            *in_size = size;
        } else if (direction == kUSBOut) {
            if (*out || size < 8) return false;
            *out = pipe;
        } else {
            return false;
        }
    }
    return *in && *out;
}

static void gip_io_done(void *refcon, IOReturn result, void *arg0)
{
    GipAsyncIO *io = refcon;
    io->result = result;
    io->bytes = (UInt32)(uintptr_t)arg0;
    io->done = true;
    CFRunLoopStop(io->loop);
}

// One transfer at a time on the worker's private run-loop mode. AbortPipe
// still posts a completion, so keep the callback and buffer alive through
// the drain and interface close even if removal interrupts notification.
static IOReturn gip_wait_async(GipInterface usb, UInt8 pipe, GipAsyncIO *io,
    bool has_deadline, double deadline)
{
    bool cancelling = false;
    while (!io->done) {
        double wait = has_deadline ? deadline - gip_now() : 60.0;
        if (wait <= 0) {
            if (cancelling) break;
            cancelling = true;
            (*usb)->AbortPipe(usb, pipe);
            deadline = gip_now() + gip_abort_drain_timeout;
            continue;
        }
        CFRunLoopRunResult rr = CFRunLoopRunInMode(io->mode, wait, true);
        if (rr == kCFRunLoopRunFinished && !io->done) {
            if (!cancelling) (*usb)->AbortPipe(usb, pipe);
            return kIOReturnAborted;
        }
    }
    return cancelling ? kIOReturnTimeout : io->result;
}

static IOReturn gip_write_timed(GipInterface usb, UInt8 out, GipAsyncIO *io,
    const uint8_t *bytes, UInt32 len, double deadline)
{
    if (len > sizeof(io->data)) return kIOReturnBadArgument;
    if (gip_now() >= deadline) return kIOReturnTimeout;
    memcpy(io->data, bytes, len);
    io->done = false;
    IOReturn rc = (*usb)->WritePipeAsync(usb, out, io->data, len, gip_io_done, io);
    if (rc) return rc;
    rc = gip_wait_async(usb, out, io, true, deadline);
    if (rc) return rc;
    return io->bytes == len ? kIOReturnSuccess : kIOReturnUnderrun;
}

static IOReturn gip_read_timed(GipInterface usb, UInt8 in, UInt16 in_size,
    GipAsyncIO *io, UInt32 *got, bool has_deadline, double deadline)
{
    if (in_size > sizeof(io->data)) return kIOReturnBadArgument;
    if (has_deadline && gip_now() >= deadline) return kIOReturnTimeout;
    io->done = false;
    IOReturn rc = (*usb)->ReadPipeAsync(usb, in, io->data, in_size, gip_io_done, io);
    if (rc) return rc;
    rc = gip_wait_async(usb, in, io, has_deadline, deadline);
    if (rc) return rc;
    if (io->bytes > in_size) return kIOReturnOverrun;
    *got = io->bytes;
    return kIOReturnSuccess;
}

static IOReturn gip_send_startup(GipInterface usb, UInt8 out, GipAsyncIO *io,
    UInt16 vendor, UInt16 product, uint8_t *seq, double deadline)
{
    // Standard GIP power-on; preserves tested HyperX 03f0:08b6 startup bytes.
    uint8_t power_on[5] = { 0x05, 0x20, gip_next_seq(seq), 0x01, 0x00 };
    IOReturn rc = gip_write_timed(usb, out, io, power_on, sizeof(power_on), deadline);
    if (rc) return rc;
    // Xbox One S and Elite Series 2 can retain their Bluetooth mode.
    if (vendor == 0x045e && (product == 0x02ea || product == 0x0b00)) {
        uint8_t wired[] = { 0x05, 0x20, gip_next_seq(seq), 0x0f, 0x06 };
        return gip_write_timed(usb, out, io, wired, sizeof(wired), deadline);
    }
    return kIOReturnSuccess;
}

// Returns true if the device produced at least one valid gamepad report.
static bool gip_read(GipInterface usb, UInt8 in, UInt8 out, UInt16 in_size,
    UInt16 vendor, UInt16 product, GipAsyncIO *io)
{
    io->loop = CFRunLoopGetCurrent();
    io->mode = CFSTR("winmac.gip.io");
    CFRunLoopSourceRef source = NULL;
    if ((*usb)->CreateInterfaceAsyncEventSource(usb, &source) || !source) return false;
    io->source = source;
    CFRunLoopAddSource(io->loop, source, io->mode);
    if (!CFRunLoopContainsSource(io->loop, source, io->mode)) return false;

    double start_time = gip_now();
    // The tested HyperX only reports changes. Give the player time to
    // press A during loading. Bound the probe for unfamiliar hardware.
    bool hyperx = vendor == 0x03f0 && product == 0x08b6;
    double handshake_deadline = start_time + (hyperx ? gip_hyperx_timeout : gip_handshake_timeout);
    double write_deadline = start_time + gip_write_timeout;
    if (write_deadline > handshake_deadline) write_deadline = handshake_deadline;

    uint8_t seq = 1;
    if (gip_send_startup(usb, out, io, vendor, product, &seq, write_deadline)) return false;

    static uint64_t generation;
    GipSample sample = { .connection = ++generation };
    IOPMAssertionID display = kIOPMNullAssertionID;
    unsigned announce_retries = 0;
    fprintf(stderr, "winmac: opened wired GIP %04x:%04x, waiting for input\n", vendor, product);

    for (;;) {
        const uint8_t *data = io->data;
        UInt32 n = 0;
        // Before the first valid report, bound the total handshake wait so an
        // unresponsive device cannot monopolize input. After the first valid
        // report, wait indefinitely so an idle stick stays held until removal.
        bool waiting_first = sample.packet == 0;
        IOReturn rc = gip_read_timed(usb, in, in_size, io, &n,
            waiting_first, handshake_deadline);
        if (rc) {
            if (waiting_first && rc == kIOReturnTimeout) {
                io->input_timeout = true;
                fprintf(stderr, "winmac: wired GIP %04x:%04x sent no valid gamepad report\n",
                    vendor, product);
            }
            break;
        }
        if (n >= 4 && data[0] == 2 && data[1] == 0x20 && data[3] && data[3] <= n - 4) {
            // A reboot invalidates held controls. Drop the connection and
            // let the next scan start a fresh bounded handshake.
            if (!waiting_first || announce_retries >= GIP_MAX_ANNOUNCE_RETRIES) break;
            ++announce_retries;
            double retry_deadline = gip_now() + gip_write_timeout;
            if (retry_deadline > handshake_deadline)
                retry_deadline = handshake_deadline;
            if (gip_send_startup(usb, out, io, vendor, product, &seq, retry_deadline))
                break;
        } else if (gip_decode(data, n, &sample)) {
            gip_publish(sample);
            // Raw USB reports do not reset the macOS display idle timer.
            // Request once per connection, outside the input lock.
            if (sample.packet == 1) {
                fprintf(stderr, "winmac: wired GIP %04x:%04x active\n", vendor, product);
                IOReturn pm = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleDisplaySleep,
                    kIOPMAssertionLevelOn, CFSTR("WinMac wired controller"), &display);
                if (pm != kIOReturnSuccess) {
                    display = kIOPMNullAssertionID;
                    fprintf(stderr, "winmac: cannot keep display awake (0x%x)\n", (unsigned)pm);
                }
            }
        }
    }

    if (sample.packet > 0) {
        gip_publish((GipSample){0});
        fprintf(stderr, "winmac: wired GIP %04x:%04x disconnected\n", vendor, product);
    }
    if (display != kIOPMNullAssertionID) IOPMAssertionRelease(display);
    return sample.packet > 0;
}

static bool gip_try_interface(GipInterface usb, uint64_t key, bool known_only, bool experimental)
{
    double now = gip_now();
    UInt16 vendor = 0, product = 0;
    if (!gip_interface_header(usb, &vendor, &product)) return false;

    if (!key) {
        UInt32 location = 0;
        if ((*usb)->GetLocationID) (*usb)->GetLocationID(usb, &location);
        key = ((uint64_t)location << 32) | ((uint64_t)vendor << 16) | product;
    }

    bool known = gip_is_known_vendor(vendor);
    if (!known && !experimental) {
        GipDeviceState *slot = gip_device_slot(key, now);
        slot->skip = true;
        if (!slot->logged) {
            slot->logged = true;
            fprintf(stderr, "winmac: skipping wired GIP %04x:%04x (unlisted vendor)\n",
                vendor, product);
        }
        return false;
    }
    if (known_only != known) return false;

    GipDeviceState *slot = gip_device_slot(key, now);
    if (slot->skip || now < slot->next_try) return false;

    const char *excluded = gip_exclusion_reason(vendor, product);
    if (excluded) {
        slot->skip = true;
        if (!slot->logged) {
            slot->logged = true;
            fprintf(stderr, "winmac: skipping unsupported wired GIP %04x:%04x (%s)\n",
                vendor, product, excluded);
        }
        return false;
    }

    // Never seize a claimed interface.
    IOReturn open_rc = (*usb)->USBInterfaceOpen(usb);
    if (open_rc) {
        gip_record_failure(slot, now);
        if (!slot->logged) {
            slot->logged = true;
            fprintf(stderr, "winmac: cannot open wired GIP %04x:%04x (0x%x)\n",
                vendor, product, (unsigned)open_rc);
        }
        return false;
    }

    UInt8 in = 0, out = 0;
    UInt16 in_size = 0;
    bool valid_pipes = gip_pipes(usb, &in, &out, &in_size);
    GipAsyncIO io = {0};
    bool active = false;
    if (!valid_pipes) {
        slot->skip = true;
        if (!slot->logged) {
            slot->logged = true;
            fprintf(stderr, "winmac: skipping wired GIP %04x:%04x (invalid endpoints)\n",
                vendor, product);
        }
    } else {
        active = gip_read(usb, in, out, in_size, vendor, product, &io);
        if (active) gip_record_success(slot);
        // Change-only pads can be idle for the whole probe. Give others
        // a turn, then retry without an increasing idle penalty.
        else if (io.input_timeout) slot->next_try = gip_now() + 2.0;
        else gip_record_failure(slot, gip_now());
    }
    if (io.source) {
        CFRunLoopRemoveSource(io.loop, io.source, io.mode);
        // An undelivered abort must never reach a subsequent session.
        if (!io.done) CFRunLoopSourceInvalidate(io.source);
        CFRelease(io.source); // Balance CreateInterfaceAsyncEventSource.
    }
    (*usb)->USBInterfaceClose(usb);
    return active;
}

// macOS can publish only the USB device on a fresh plug-in. Without a
// configuration there are no interfaces for the normal scan to discover.
// Only accept a single configuration starting with the standard GIP layout.
static bool gip_config_layout(const uint8_t *p, size_t n)
{
    if (!p || n < 32 || p[0] != 9 || p[1] != 2 || !p[4] || p[5] != 1 ||
        p[9] != 9 || p[10] != 4 || p[11] != 0 || p[12] != 0 || p[13] != 2 ||
        p[14] != 0xff || p[15] != 0x47 || p[16] != 0xd0) return false;
    bool in = false, out = false;
    for (size_t i = 18; i < 32; i += 7) {
        unsigned size = gip_word(p + i + 4);
        if (p[i] != 7 || p[i + 1] != 5 || !(p[i + 2] & 15) ||
            (p[i + 2] & 0x70) || p[i + 3] != kUSBInterrupt || size > GIP_MAX_PACKET || !p[i + 6]) return false;
        if (p[i + 2] & 0x80) in = size >= 18;
        else out = size >= 8;
    }
    return in && out;
}

static bool gip_configure_device(GipDevice d, GipDeviceState *slot, bool experimental)
{
    UInt16 vendor, product;
    UInt8 config;
    IOUSBConfigurationDescriptorPtr desc = NULL;
    if ((*d)->GetDeviceVendor(d, &vendor) || (*d)->GetDeviceProduct(d, &product)) return false;
    if ((!experimental && !gip_is_known_vendor(vendor)) || gip_exclusion_reason(vendor, product)) {
        slot->skip = true;
        return false;
    }
    if ((*d)->GetConfiguration(d, &config) || config ||
        (*d)->GetConfigurationDescriptorPtr(d, 0, &desc) || !desc) return false;
    const uint8_t *bytes = (const uint8_t *)desc;
    if (!gip_config_layout(bytes, gip_word(bytes + 2))) {
        slot->skip = true;
        return false;
    }
    // Recheck under exclusive access. Setting an active configuration
    // would tear down existing interfaces, including headset audio.
    if ((*d)->USBDeviceOpen(d)) return false;
    bool activated = !(*d)->GetConfiguration(d, &config) && !config && !(*d)->SetConfiguration(d, 1);
    if (activated) {
        gip_record_success(slot);
        fprintf(stderr, "winmac: configured wired GIP %04x:%04x\n", vendor, product);
    }
    (*d)->USBDeviceClose(d);
    return activated;
}

static bool gip_configure_pending(bool known_only)
{
    NSDictionary *match = @{
        @"IOProviderClass": @"IOUSBHostDevice",
        @"IOPropertyMatch": @{ @"bDeviceClass": @0xff, @"bDeviceSubClass": @0x47,
            @"bDeviceProtocol": @0xd0, @"bNumConfigurations": @1 },
    };
    io_iterator_t iter;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, (__bridge_retained CFDictionaryRef)match, &iter))
        return false;
    bool activated = false;
    io_service_t service;
    while (!activated && (service = IOIteratorNext(iter))) {
        NSNumber *current = CFBridgingRelease(IORegistryEntryCreateCFProperty(service,
            CFSTR(kUSBHostDevicePropertyCurrentConfiguration), kCFAllocatorDefault, 0));
        NSNumber *vendor = CFBridgingRelease(IORegistryEntryCreateCFProperty(service,
            CFSTR("idVendor"), kCFAllocatorDefault, 0));
        uint64_t key = 0;
        if (!current.unsignedIntValue && vendor && gip_is_known_vendor(vendor.unsignedShortValue) == known_only &&
            !IORegistryEntryGetRegistryEntryID(service, &key) && key) {
            double now = gip_now();
            GipDeviceState *slot = gip_device_slot(key, now);
            if (!slot->skip && now >= slot->next_try) {
                gip_record_failure(slot, now);
                GipDevice d = (GipDevice)gip_plugin(service, kIOUSBDeviceUserClientTypeID,
                    kIOUSBDeviceInterfaceID500);
                if (d) {
                    activated = gip_configure_device(d, slot, !known_only);
                    (*d)->Release(d);
                }
            }
        }
        IOObjectRelease(service);
    }
    IOObjectRelease(iter);
    return activated;
}

static bool gip_scan_pass(bool known_only, bool experimental)
{
    NSDictionary *properties = @{
        @kUSBHostMatchingPropertyInterfaceNumber: @0,
        @kUSBHostMatchingPropertyInterfaceClass: @0xff,
        @kUSBHostMatchingPropertyInterfaceSubClass: @0x47,
        @kUSBHostMatchingPropertyInterfaceProtocol: @0xd0,
        @kUSBHostInterfacePropertyNumEndpoints: @2,
    };
    NSDictionary *match = @{
        @kIOProviderClassKey: @kIOUSBHostInterfaceClassName,
        @kIOPropertyMatchKey: properties,
    };
    io_iterator_t iter;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, (__bridge_retained CFDictionaryRef)match, &iter))
        return false;
    bool active = false;
    io_service_t service;
    while (!active && (service = IOIteratorNext(iter))) {
        uint64_t entry_id = 0;
        IORegistryEntryGetRegistryEntryID(service, &entry_id);
        double now = gip_now();
        bool skip_early = false;
        if (entry_id) {
            for (size_t i = 0; i < GIP_BACKOFF_SLOTS; ++i) {
                if (gip_devices[i].used && gip_devices[i].key == entry_id) {
                    gip_devices[i].last_seen = now;
                    skip_early = gip_devices[i].skip || now < gip_devices[i].next_try;
                    break;
                }
            }
        }
        GipInterface usb = skip_early ? NULL : (GipInterface)gip_plugin(service,
            kIOUSBInterfaceUserClientTypeID, kIOUSBInterfaceInterfaceID500);
        IOObjectRelease(service);
        if (!usb) continue;
        active = gip_try_interface(usb, entry_id, known_only, experimental);
        (*usb)->Release(usb);
    }
    IOObjectRelease(iter);
    return active;
}

static void gip_scan(bool experimental)
{
    // Try ready interfaces before activating at most one device. Allow
    // macOS to publish its interfaces before considering another pad.
    if (gip_scan_pass(true, experimental) || gip_configure_pending(true)) return;
    if (experimental && !gip_scan_pass(false, true)) gip_configure_pending(false);
}

static void gip_poll_with(GipSample *s, void (*launch)(bool))
{
    bool experimental = s->buttons == 1;
    bool should_launch = false;
    os_unfair_lock_lock(&gip_lock);
    if (!gip_started) {
        gip_started = true;
        should_launch = true;
    }
    *s = gip_latest;
    os_unfair_lock_unlock(&gip_lock);
    if (should_launch && launch) launch(experimental);
}

static void gip_launch_worker(bool experimental)
{
    [NSThread detachNewThreadWithBlock:^{
        for (;;) {
            @autoreleasepool { gip_scan(experimental); }
            [NSThread sleepForTimeInterval:1.0];
        }
    }];
}

static void gip_poll(GipSample *s)
{
    gip_poll_with(s, gip_launch_worker);
}
