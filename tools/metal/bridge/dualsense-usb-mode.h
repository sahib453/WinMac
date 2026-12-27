// Nonexclusive access to one gamepad for audio playback, wired or Bluetooth.
#pragma once
#import <IOKit/hid/IOHIDLib.h>

// Require one USB gamepad in the Sony DualSense family. Never match by
// name alone, or send raw reports to a Bluetooth or composite sibling.
static bool pad_matches(int vendor, int product, int page, int usage, NSString *transport)
{
    return vendor == 0x054c && (product == 0x0ce6 || product == 0x0df2) &&
        page == 1 && usage == 5 && [transport isEqualToString:@"USB"];
}

static IOHIDDeviceRef find_pad(NSString *transport)
{
    io_iterator_t devices = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDDevice"),
                                     &devices) != KERN_SUCCESS) return NULL;
    IOHIDDeviceRef pad = NULL;
    unsigned count = 0;
    io_service_t entry;
    while ((entry = IOIteratorNext(devices))) {
        CFMutableDictionaryRef props = NULL;
        if (IORegistryEntryCreateCFProperties(entry, &props, NULL, 0) == KERN_SUCCESS && props) {
            NSDictionary *p = CFBridgingRelease(props);
            if ([p[@"Transport"] isEqual:transport] &&
                pad_matches([p[@"VendorID"] intValue], [p[@"ProductID"] intValue],
                            [p[@"PrimaryUsagePage"] intValue], [p[@"PrimaryUsage"] intValue], @"USB")) {
                if (++count == 1) pad = IOHIDDeviceCreate(NULL, entry);
            }
        }
        IOObjectRelease(entry);
    }
    IOObjectRelease(devices);
    if (count > 1 && pad) { CFRelease(pad); pad = NULL; }
    return pad;
}

static inline IOHIDDeviceRef wired_pad(void) { return find_pad(@"USB"); }

static inline bool no_headphones(const uint8_t *data, CFIndex size)
{
    return size >= 55 && data[0] == 1 && !(data[54] & 1);
}

// Bluetooth inserts one byte after the report ID.
static inline bool no_headphones_bt(const uint8_t *data, CFIndex size)
{
    return size >= 56 && data[0] == 0x31 && !(data[55] & 1);
}

// The neutral USB output report has no rumble-selection flags set.
// No valid bits for triggers, LEDs, speaker, mic or power controls.
// Compare SDL HIDAPI_DriverPS5_UpdateEffects.
static void neutral_report(uint8_t report[48])
{
    memset(report, 0, 48);
    report[0] = 0x02;
}

enum { BT_STATE = 78, BT_REPORT = 547 };

// Every Bluetooth output report carries a sequence number and ends in a
// CRC-32 that also covers the transport's own 0xa2 header byte.
static uint32_t bt_crc(const uint8_t *data, unsigned size)
{
    uint32_t crc = ~0u;
    for (unsigned i = 0; i <= size; i++) {
        crc ^= i ? data[i-1] : 0xa2;
        for (unsigned bit = 0; bit < 8; bit++) crc = crc >> 1 ^ (crc & 1 ? 0xedb88320u : 0);
    }
    return ~crc;
}

static IOReturn bt_send(IOHIDDeviceRef pad, uint8_t *report, unsigned size)
{
    static atomic_uint sequence;
    report[1] = (atomic_fetch_add(&sequence, 1) & 15) << 4;
    uint32_t crc = bt_crc(report, size - 4);
    memcpy(report + size - 4, &crc, sizeof(crc));
    return IOHIDDeviceSetReport(pad, kIOHIDReportTypeOutput, report[0], report, size);
}

// The same 47 state bytes as the USB report, in the Bluetooth envelope.
static IOReturn send_state(IOHIDDeviceRef pad, uint8_t usb[48], bool wireless)
{
    if (!wireless) return IOHIDDeviceSetReport(pad, kIOHIDReportTypeOutput, usb[0], usb, 48);
    uint8_t report[BT_STATE] = {0x31, 0, 0x10};
    memcpy(report + 3, usb + 1, 47);
    return bt_send(pad, report, sizeof(report));
}

// No device means the Bluetooth pad.
static bool select_audio(AudioDeviceID id, const atomic_uint *generation, unsigned expected)
{
    if (id != usb_find(false)) return false;
    IOHIDDeviceRef pad = id ? wired_pad() : find_pad(@"Bluetooth");
    if (!pad) { puts("Skipped mode request: no unique HID gamepad."); return false; }
    IOReturn rc = IOHIDDeviceOpen(pad, kIOHIDOptionsTypeNone);
    if (rc == kIOReturnSuccess) {
        uint8_t report[48];
        neutral_report(report);
        if (generation && atomic_load(generation) != expected) rc = kIOReturnAborted;
        else rc = send_state(pad, report, !id);
        IOHIDDeviceClose(pad, kIOHIDOptionsTypeNone);
    }
    CFRelease(pad);
    fprintf(stderr, "winmac_metal: DualSense %s audio mode request: 0x%08x\n", id ? "USB" : "Bluetooth", rc);
    return rc == kIOReturnSuccess;
}
