// Native macOS bridge & minimal adaptive popover UI for BlueFairy 1.1.
// Reads IOBluetooth, IOKit accessory power sources (same source as macOS Batteries widget),
// and CoreAudio output state, delegates merging/classification/formatting to Rust, and renders
// a single minimal menu bar icon (white circle with 3 transparent triangle dots).

#import <Cocoa/Cocoa.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreFoundation/CoreFoundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/ps/IOPSKeys.h>
#import <IOKit/ps/IOPowerSources.h>
#import <QuartzCore/QuartzCore.h>

#include <dlfcn.h>
#include <math.h>
#include <stdint.h>
#include <string.h>

#define BLUEFAIRY_VERSION @"1.3"
#define BLUEFAIRY_LAUNCH_AGENT_LABEL @"local.bluefairy.app"
#define BLUEFAIRY_DEFAULTS_INTERVAL_KEY @"BlueFairyRefreshInterval"
#define BLUEFAIRY_DEFAULTS_QUICK_ADDR_KEY @"BlueFairyQuickSwitchAddress"

#define BF_MAX_NAME_LEN 128
#define BF_MAX_ADDR_LEN 64
#define BF_MAX_GROUP_LEN 64
#define BF_MAX_CAT_LEN 48
#define BF_MAX_PART_LEN 32
#define BF_MAX_DEVICES 32

typedef enum {
    BFKindAirPods = 0,
    BFKindHeadphones = 1,
    BFKindMouse = 2,
    BFKindKeyboard = 3,
    BFKindTrackpad = 4,
    BFKindController = 5,
    BFKindSpeaker = 6,
    BFKindOther = 7
} BFDeviceKind;

typedef enum {
    BFBatteryUnknown = 0,
    BFBatteryNormal = 1,
    BFBatteryLow = 2,
    BFBatteryCritical = 3,
    BFBatteryCharging = 4
} BFBatteryLevel;

// Must match #[repr(C)] RawBtDevice in src/devices.rs.
typedef struct {
    uint8_t  name[BF_MAX_NAME_LEN];
    uint8_t  address[BF_MAX_ADDR_LEN];
    uint32_t major_class;
    uint32_t minor_class;
    uint32_t connected;
    uint32_t is_audio;
    uint32_t is_active_output;
    int32_t  battery_single;
    int32_t  battery_left;
    int32_t  battery_right;
    int32_t  battery_case;
    int32_t  rssi;
} BFRawBtDevice;

// Must match #[repr(C)] RawPowerAccessory in src/devices.rs.
typedef struct {
    uint8_t  name[BF_MAX_NAME_LEN];
    uint8_t  group_id[BF_MAX_GROUP_LEN];
    uint8_t  category[BF_MAX_CAT_LEN];
    uint8_t  part[BF_MAX_PART_LEN];
    uint8_t  address[BF_MAX_ADDR_LEN];
    int32_t  percent;
    uint32_t charging;
    uint32_t present;
} BFRawPowerAccessory;

// Must match #[repr(C)] UiDevice in src/devices.rs.
typedef struct {
    uint8_t  name[BF_MAX_NAME_LEN];
    uint8_t  address[BF_MAX_ADDR_LEN];
    uint8_t  detail_label[BF_MAX_NAME_LEN];
    uint8_t  battery_label[32];
    uint32_t kind;
    uint32_t battery_level;
    int32_t  battery_percent;
    int32_t  battery_left;
    int32_t  battery_right;
    int32_t  battery_case;
    uint32_t connected;
    uint32_t charging;
    uint32_t is_audio;
    uint32_t is_active_output;
    uint32_t is_quick_target;
} BFUiDevice;

// Exported from Rust (src/lib.rs).
extern size_t bluefairy_process_devices(
    const BFRawBtDevice *bt_ptr,
    size_t bt_len,
    const BFRawPowerAccessory *acc_ptr,
    size_t acc_len,
    const char *preferred_addr,
    BFUiDevice *out_devices,
    size_t out_capacity,
    int32_t *out_quick_index
);

// ---------------------------------------------------------------------------
// Utility Helpers
// ---------------------------------------------------------------------------

static void copy_nsstring_to_buf(NSString *str, uint8_t *buf, size_t buf_len) {
    if (!buf || buf_len == 0) return;
    buf[0] = 0;
    if (!str || str.length == 0) return;
    const char *utf8 = [str UTF8String];
    if (!utf8) return;
    size_t len = strlen(utf8);
    if (len >= buf_len) len = buf_len - 1;
    memcpy(buf, utf8, len);
    buf[len] = 0;
}

static NSString *normalize_mac(NSString *addr) {
    if (!addr) return @"";
    return [[[addr stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
        lowercaseString]
        stringByReplacingOccurrencesOfString:@"-" withString:@":"];
}

static NSString *normalize_name(NSString *name) {
    if (!name) return @"";
    NSString *s = [name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    s = [s stringByReplacingOccurrencesOfString:@"\u2019" withString:@"'"];
    s = [s stringByReplacingOccurrencesOfString:@"\u2018" withString:@"'"];
    return [s lowercaseString];
}

static BOOL looks_like_mac_address(NSString *s) {
    if (!s || s.length != 17) return NO;
    unichar c2 = [s characterAtIndex:2];
    unichar c5 = [s characterAtIndex:5];
    return (c2 == ':' && c5 == ':') || (c2 == '-' && c5 == '-');
}

// ---------------------------------------------------------------------------
// CoreAudio Default Output Helpers
// ---------------------------------------------------------------------------

static NSString *coreaudio_device_string_prop(AudioDeviceID devID, AudioObjectPropertySelector sel) {
    AudioObjectPropertyAddress addr = {
        sel,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    CFStringRef cfStr = NULL;
    UInt32 size = sizeof(cfStr);
    if (AudioObjectGetPropertyData(devID, &addr, 0, NULL, &size, &cfStr) == noErr && cfStr) {
        NSString *res = [(__bridge_transfer NSString *)cfStr copy];
        return res ?: @"";
    }
    return @"";
}

static BOOL coreaudio_device_has_output(AudioDeviceID devID) {
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyStreamConfiguration,
        kAudioDevicePropertyScopeOutput,
        kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(devID, &addr, 0, NULL, &size) != noErr || size == 0) {
        return NO;
    }
    AudioBufferList *list = (AudioBufferList *)malloc(size);
    if (!list) return NO;
    BOOL hasOutput = NO;
    if (AudioObjectGetPropertyData(devID, &addr, 0, NULL, &size, list) == noErr) {
        for (UInt32 i = 0; i < list->mNumberBuffers; i++) {
            if (list->mBuffers[i].mNumberChannels > 0) {
                hasOutput = YES;
                break;
            }
        }
    }
    free(list);
    return hasOutput;
}

static AudioDeviceID coreaudio_default_output_id(void) {
    AudioDeviceID devID = kAudioObjectUnknown;
    UInt32 size = sizeof(devID);
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, &devID) != noErr) {
        return kAudioObjectUnknown;
    }
    return devID;
}

static AudioDeviceID coreaudio_find_output_device(NSString *btAddress, NSString *btName) {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &size) != noErr || size == 0) {
        return kAudioObjectUnknown;
    }
    UInt32 count = size / sizeof(AudioDeviceID);
    AudioDeviceID *ids = (AudioDeviceID *)malloc(size);
    if (!ids) return kAudioObjectUnknown;

    AudioDeviceID match = kAudioObjectUnknown;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, ids) == noErr) {
        NSString *normAddrColon = normalize_mac(btAddress);
        NSString *normAddrDash = [normAddrColon stringByReplacingOccurrencesOfString:@":" withString:@"-"];
        NSString *normName = normalize_name(btName);

        for (UInt32 i = 0; i < count; i++) {
            if (!coreaudio_device_has_output(ids[i])) continue;
            NSString *uid = [coreaudio_device_string_prop(ids[i], kAudioDevicePropertyDeviceUID) lowercaseString];
            NSString *name = normalize_name(coreaudio_device_string_prop(ids[i], kAudioObjectPropertyName));

            if (normAddrColon.length > 0 &&
                ([uid containsString:normAddrColon] || [uid containsString:normAddrDash])) {
                match = ids[i];
                break;
            }
            if (normName.length > 0 && [name isEqualToString:normName]) {
                match = ids[i];
            }
        }
    }
    free(ids);
    return match;
}

static BOOL coreaudio_set_default_output(AudioDeviceID devID) {
    if (devID == kAudioObjectUnknown) return NO;
    UInt32 size = sizeof(devID);
    AudioObjectPropertyAddress outAddr = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    OSStatus s1 = AudioObjectSetPropertyData(kAudioObjectSystemObject, &outAddr, 0, NULL, size, &devID);

    AudioObjectPropertyAddress sysAddr = {
        kAudioHardwarePropertyDefaultSystemOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioObjectSetPropertyData(kAudioObjectSystemObject, &sysAddr, 0, NULL, size, &devID);
    return s1 == noErr;
}

// ---------------------------------------------------------------------------
// IOBluetooth & IOKit Accessory Power Source Readers
// ---------------------------------------------------------------------------

typedef CFTypeRef (*IOPSCopyPowerSourcesByTypeFn)(int32_t type);

// IOBluetoothDevice returns 0 for unsupported/unavailable battery fields,
// so only accept strictly positive values (1..100).
static int32_t read_bt_kvc_battery(IOBluetoothDevice *dev, NSString *key) {
    @try {
        id val = [dev valueForKey:key];
        if ([val isKindOfClass:[NSNumber class]]) {
            int32_t v = [val intValue];
            if (v > 0 && v <= 100) return v;
        }
    } @catch (NSException *ex) {
        (void)ex;
    }
    return -1;
}

static size_t read_raw_bluetooth_devices(BFRawBtDevice *out, size_t max_count) {
    NSArray *paired = [IOBluetoothDevice pairedDevices];
    if (!paired || paired.count == 0) return 0;

    AudioDeviceID defaultOut = coreaudio_default_output_id();
    NSString *defaultOutUID = defaultOut != kAudioObjectUnknown
        ? [coreaudio_device_string_prop(defaultOut, kAudioDevicePropertyDeviceUID) lowercaseString]
        : @"";
    NSString *defaultOutName = defaultOut != kAudioObjectUnknown
        ? normalize_name(coreaudio_device_string_prop(defaultOut, kAudioObjectPropertyName))
        : @"";

    size_t n = 0;
    for (IOBluetoothDevice *dev in paired) {
        if (n >= max_count) break;
        memset(&out[n], 0, sizeof(BFRawBtDevice));
        out[n].battery_single = -1;
        out[n].battery_left = -1;
        out[n].battery_right = -1;
        out[n].battery_case = -1;

        NSString *name = dev.name ?: @"";
        NSString *addr = dev.addressString ?: @"";
        copy_nsstring_to_buf(name, out[n].name, BF_MAX_NAME_LEN);
        copy_nsstring_to_buf(addr, out[n].address, BF_MAX_ADDR_LEN);

        out[n].major_class = (uint32_t)dev.deviceClassMajor;
        out[n].minor_class = (uint32_t)dev.deviceClassMinor;
        out[n].connected = [dev isConnected] ? 1u : 0u;
        out[n].rssi = (int32_t)dev.RSSI;

        BOOL isAudio = (dev.deviceClassMajor == kBluetoothDeviceClassMajorAudio)
            || [dev isHandsFreeAudioGateway]
            || [dev isHandsFreeDevice];
        NSString *lowerName = [name lowercaseString];
        if ([lowerName containsString:@"airpods"] || [lowerName containsString:@"beats"] ||
            [lowerName containsString:@"headphone"] || [lowerName containsString:@"buds"] ||
            [lowerName containsString:@"speaker"] || [lowerName containsString:@"wh-1000"]) {
            isAudio = YES;
        }
        out[n].is_audio = isAudio ? 1u : 0u;

        NSString *normAddrColon = normalize_mac(addr);
        NSString *normAddrDash = [normAddrColon stringByReplacingOccurrencesOfString:@":" withString:@"-"];
        NSString *normDevName = normalize_name(name);
        BOOL isActive = NO;
        if (out[n].connected && defaultOut != kAudioObjectUnknown) {
            if (normAddrColon.length > 0 &&
                ([defaultOutUID containsString:normAddrColon] || [defaultOutUID containsString:normAddrDash])) {
                isActive = YES;
            } else if (normDevName.length > 0 && [defaultOutName isEqualToString:normDevName]) {
                isActive = YES;
            }
        }
        out[n].is_active_output = isActive ? 1u : 0u;

        if (out[n].connected) {
            int32_t single = read_bt_kvc_battery(dev, @"batteryPercentSingle");
            if (single < 0) single = read_bt_kvc_battery(dev, @"batteryPercentCombined");
            out[n].battery_single = single;
            out[n].battery_left = read_bt_kvc_battery(dev, @"batteryPercentLeft");
            out[n].battery_right = read_bt_kvc_battery(dev, @"batteryPercentRight");
            out[n].battery_case = read_bt_kvc_battery(dev, @"batteryPercentCase");
        }

        n++;
    }
    return n;
}

static void append_power_dict(NSDictionary *dict, BFRawPowerAccessory *out, size_t *n, size_t max_count) {
    if (!dict || *n >= max_count) return;
    NSString *type = dict[@"Type"];
    if (type && [type isEqualToString:@"InternalBattery"]) return;

    BFRawPowerAccessory *dst = &out[*n];
    memset(dst, 0, sizeof(BFRawPowerAccessory));
    dst->percent = -1;
    dst->present = 1;

    copy_nsstring_to_buf(dict[@"Name"], dst->name, BF_MAX_NAME_LEN);
    copy_nsstring_to_buf(dict[@"Group Identifier"], dst->group_id, BF_MAX_GROUP_LEN);
    copy_nsstring_to_buf(dict[@"Accessory Category"], dst->category, BF_MAX_CAT_LEN);
    copy_nsstring_to_buf(dict[@"Part Identifier"], dst->part, BF_MAX_PART_LEN);

    NSString *accId = dict[@"Accessory Identifier"];
    if (looks_like_mac_address(accId)) {
        copy_nsstring_to_buf(accId, dst->address, BF_MAX_ADDR_LEN);
    }

    NSNumber *cur = dict[@"Current Capacity"];
    NSNumber *max = dict[@"Max Capacity"];
    if (cur) {
        int32_t curVal = [cur intValue];
        int32_t maxVal = max ? [max intValue] : 100;
        if (maxVal > 0 && maxVal != 100) {
            dst->percent = (curVal * 100 + maxVal / 2) / maxVal;
        } else {
            dst->percent = curVal;
        }
    }

    NSNumber *charging = dict[@"Is Charging"];
    if (charging && [charging boolValue]) {
        dst->charging = 1;
    }
    NSNumber *present = dict[@"Is Present"];
    if (present && ![present boolValue]) {
        dst->present = 0;
    }

    (*n)++;
}

static size_t read_raw_power_accessories(BFRawPowerAccessory *out, size_t max_count) {
    static IOPSCopyPowerSourcesByTypeFn copyByType = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
        if (handle) {
            copyByType = (IOPSCopyPowerSourcesByTypeFn)dlsym(handle, "IOPSCopyPowerSourcesByType");
        }
    });

    size_t n = 0;

    // 1. IOKit accessory power sources (type 4 = kIOPSSourceForAccessories)
    if (copyByType) {
        CFTypeRef info = copyByType(4);
        if (info) {
            CFArrayRef list = IOPSCopyPowerSourcesList(info);
            if (list) {
                CFIndex count = CFArrayGetCount(list);
                for (CFIndex i = 0; i < count && n < max_count; i++) {
                    CFDictionaryRef desc = IOPSGetPowerSourceDescription(info, CFArrayGetValueAtIndex(list, i));
                    if (!desc) continue;

                    NSDictionary *dict = (__bridge NSDictionary *)desc;
                    append_power_dict(dict, out, &n, max_count);

                    // Expand Combined Parts (e.g. AirPods Left / Right individual levels)
                    NSArray *parts = dict[@"Combined Parts"];
                    if ([parts isKindOfClass:[NSArray class]]) {
                        for (id partObj in parts) {
                            if ([partObj isKindOfClass:[NSDictionary class]] && n < max_count) {
                                append_power_dict((NSDictionary *)partObj, out, &n, max_count);
                            }
                        }
                    }
                }
                CFRelease(list);
            }
            CFRelease(info);
        }
    }

    // 2. Fallback: IOKit AppleDeviceManagementHIDEventService for Magic Keyboard/Mouse/Trackpad
    io_iterator_t iter = IO_OBJECT_NULL;
    CFMutableDictionaryRef matching = IOServiceMatching("AppleDeviceManagementHIDEventService");
    if (matching && IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS) {
        io_registry_entry_t entry;
        while ((entry = IOIteratorNext(iter)) != IO_OBJECT_NULL && n < max_count) {
            CFMutableDictionaryRef props = NULL;
            if (IORegistryEntryCreateCFProperties(entry, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) {
                NSDictionary *dict = (__bridge NSDictionary *)props;
                NSNumber *bat = dict[@"BatteryPercent"];
                NSString *addr = dict[@"DeviceAddress"];
                NSString *prod = dict[@"Product"];
                if (bat && (addr.length > 0 || prod.length > 0)) {
                    memset(&out[n], 0, sizeof(BFRawPowerAccessory));
                    copy_nsstring_to_buf(prod ?: @"", out[n].name, BF_MAX_NAME_LEN);
                    copy_nsstring_to_buf(addr ?: @"", out[n].address, BF_MAX_ADDR_LEN);
                    out[n].percent = [bat intValue];
                    out[n].present = 1;
                    n++;
                }
                CFRelease(props);
            }
            IOObjectRelease(entry);
        }
        IOObjectRelease(iter);
    }

    return n;
}

// ---------------------------------------------------------------------------
// One-Click Instant Bluetooth Audio Switcher (ToothFairy-style)
// ---------------------------------------------------------------------------

static IOBluetoothDevice *find_bt_device_by_address(NSString *targetAddr) {
    NSString *normTarget = normalize_mac(targetAddr);
    if (normTarget.length == 0) return nil;
    for (IOBluetoothDevice *dev in [IOBluetoothDevice pairedDevices]) {
        if ([normalize_mac(dev.addressString) isEqualToString:normTarget]) {
            return dev;
        }
    }
    return nil;
}

static void toggle_or_switch_device(NSString *targetAddr, NSString *fallbackName, void (^completion)(BOOL ok, NSString *statusText)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        IOBluetoothDevice *dev = find_bt_device_by_address(targetAddr);
        if (!dev) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(NO, @"Device not found");
            });
            return;
        }

        NSString *devName = dev.name.length > 0 ? dev.name : (fallbackName ?: @"Device");
        NSString *devAddr = dev.addressString ?: targetAddr;

        if ([dev isConnected]) {
            AudioDeviceID audioID = coreaudio_find_output_device(devAddr, devName);
            AudioDeviceID defaultID = coreaudio_default_output_id();

            if (audioID != kAudioObjectUnknown && audioID != defaultID) {
                BOOL routed = coreaudio_set_default_output(audioID);
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (completion) completion(routed, routed ? @"Switched output" : @"Connected");
                });
                return;
            }

            IOReturn kr = [dev closeConnection];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(kr == kIOReturnSuccess, @"Disconnected");
            });
            return;
        }

        IOReturn kr = kIOReturnError;
        for (int attempt = 0; attempt < 2; attempt++) {
            kr = [dev openConnection];
            if (kr == kIOReturnSuccess && [dev isConnected]) {
                break;
            }
            usleep(250000);
        }

        AudioDeviceID audioID = kAudioObjectUnknown;
        for (int wait = 0; wait < 16; wait++) {
            audioID = coreaudio_find_output_device(devAddr, devName);
            if (audioID != kAudioObjectUnknown) {
                coreaudio_set_default_output(audioID);
                break;
            }
            usleep(150000);
        }

        BOOL connected = [dev isConnected];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) {
                completion(connected, connected ? @"Connected to Mac" : @"Could not connect");
            }
        });
    });
}

// ---------------------------------------------------------------------------
// Launch at Login (User LaunchAgent plist)
// ---------------------------------------------------------------------------

static NSString *launch_agent_path(void) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents"];
    return [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.plist", BLUEFAIRY_LAUNCH_AGENT_LABEL]];
}

static BOOL is_launch_at_login_enabled(void) {
    return [[NSFileManager defaultManager] fileExistsAtPath:launch_agent_path()];
}

static BOOL set_launch_at_login_enabled(BOOL enabled) {
    NSString *path = launch_agent_path();
    NSFileManager *fm = [NSFileManager defaultManager];

    if (!enabled) {
        if ([fm fileExistsAtPath:path]) {
            return [fm removeItemAtPath:path error:nil];
        }
        return YES;
    }

    NSString *dir = [path stringByDeletingLastPathComponent];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];

    NSString *execPath = [[NSBundle mainBundle] executablePath];
    if (!execPath || execPath.length == 0) {
        NSString *appsExec = @"/Applications/BlueFairy.app/Contents/MacOS/BlueFairy";
        if ([fm isExecutableFileAtPath:appsExec]) execPath = appsExec;
    }
    if (!execPath || execPath.length == 0) return NO;

    NSDictionary *plist = @{
        @"Label": BLUEFAIRY_LAUNCH_AGENT_LABEL,
        @"ProgramArguments": @[ execPath ],
        @"RunAtLoad": @YES,
        @"KeepAlive": @NO,
        @"ProcessType": @"Interactive"
    };
    return [plist writeToFile:path atomically:YES];
}

// ---------------------------------------------------------------------------
// Adaptive Light/Dark Helpers & Circle-with-3-Triangle-Dots Icon
// ---------------------------------------------------------------------------

static BOOL is_dark_appearance(NSAppearance *appearance) {
    NSAppearanceName best = [appearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameAqua,
        NSAppearanceNameDarkAqua
    ]];
    return [best isEqualToString:NSAppearanceNameDarkAqua];
}

static NSColor *adaptive_color(NSColor *lightColor, NSColor *darkColor) {
    return [NSColor colorWithName:nil dynamicProvider:^NSColor *(NSAppearance *appearance) {
        return is_dark_appearance(appearance) ? darkColor : lightColor;
    }];
}

// Solid circle with 3 centered equilateral-triangle transparent dots punched out (Even-Odd rule).
static NSImage *make_bluefairy_icon(NSSize size) {
    NSImage *img = [NSImage imageWithSize:size flipped:NO drawingHandler:^BOOL(NSRect dstRect) {
        CGFloat side = fmin(dstRect.size.width, dstRect.size.height) - 2.0;
        NSRect circleRect = NSMakeRect(
            (dstRect.size.width - side) * 0.5,
            (dstRect.size.height - side) * 0.5,
            side,
            side
        );
        CGFloat cx = NSMidX(circleRect);
        CGFloat cy = NSMidY(circleRect);
        CGFloat R = side * 0.5;

        // Equilateral triangle centered visually inside the circle
        CGFloat triR = R * 0.44;
        CGFloat dotR = R * 0.16;
        CGFloat yOffset = -R * 0.04;

        NSPoint pts[3] = {
            NSMakePoint(cx, cy + triR + yOffset),                              // Top dot
            NSMakePoint(cx - triR * 0.8660254, cy - triR * 0.5 + yOffset),     // Bottom-left dot
            NSMakePoint(cx + triR * 0.8660254, cy - triR * 0.5 + yOffset)      // Bottom-right dot
        };

        NSBezierPath *path = [NSBezierPath bezierPathWithOvalInRect:circleRect];
        for (int i = 0; i < 3; i++) {
            NSRect dotRect = NSMakeRect(pts[i].x - dotR, pts[i].y - dotR, dotR * 2.0, dotR * 2.0);
            [path appendBezierPathWithOvalInRect:dotRect];
        }
        path.windingRule = NSWindingRuleEvenOdd;
        [[NSColor blackColor] setFill];
        [path fill];
        return YES;
    }];
    img.template = YES;
    return img;
}

// Low-battery (< 10%) doughnut icon: solid circle with a big centered transparent cutout.
static NSImage *make_bluefairy_low_battery_icon(NSSize size) {
    NSImage *img = [NSImage imageWithSize:size flipped:NO drawingHandler:^BOOL(NSRect dstRect) {
        CGFloat side = fmin(dstRect.size.width, dstRect.size.height) - 2.0;
        NSRect outerRect = NSMakeRect(
            (dstRect.size.width - side) * 0.5,
            (dstRect.size.height - side) * 0.5,
            side,
            side
        );
        CGFloat innerSide = side * 0.48;
        NSRect innerRect = NSMakeRect(
            (dstRect.size.width - innerSide) * 0.5,
            (dstRect.size.height - innerSide) * 0.5,
            innerSide,
            innerSide
        );

        NSBezierPath *path = [NSBezierPath bezierPathWithOvalInRect:outerRect];
        [path appendBezierPathWithOvalInRect:innerRect];
        path.windingRule = NSWindingRuleEvenOdd;
        [[NSColor blackColor] setFill];
        [path fill];
        return YES;
    }];
    img.template = YES;
    return img;
}

static BOOL has_critical_low_battery(const BFUiDevice *devices, size_t count) {
    for (size_t i = 0; i < count; i++) {
        const BFUiDevice *d = &devices[i];
        if (!d->connected || d->charging) continue;
        if (d->battery_percent >= 0 && d->battery_percent < 10) return YES;
        if (d->battery_left >= 0 && d->battery_left < 10) return YES;
        if (d->battery_right >= 0 && d->battery_right < 10) return YES;
        if (d->battery_case >= 0 && d->battery_case < 10) return YES;
    }
    return NO;
}

static NSString *symbol_for_kind(BFDeviceKind kind) {
    switch (kind) {
        case BFKindAirPods:    return @"airpodspro";
        case BFKindHeadphones: return @"headphones";
        case BFKindMouse:      return @"computermouse";
        case BFKindKeyboard:   return @"keyboard";
        case BFKindTrackpad:   return @"trackpad";
        case BFKindController: return @"gamecontroller";
        case BFKindSpeaker:    return @"hifispeaker";
        default:               return @"dot.radiowaves.left.and.right";
    }
}

static NSColor *color_for_battery_level(BFBatteryLevel level) {
    switch (level) {
        case BFBatteryCharging: return [NSColor systemBlueColor];
        case BFBatteryLow:      return [NSColor systemOrangeColor];
        case BFBatteryCritical: return [NSColor systemRedColor];
        case BFBatteryNormal:   return [NSColor systemBlueColor];
        default:                return [NSColor tertiaryLabelColor];
    }
}

// ---------------------------------------------------------------------------
// Minimal Adaptive Progress Bar (matches TelemetryMeterView)
// ---------------------------------------------------------------------------

@interface BlueFairyMeterView : NSView
@property (assign, nonatomic) CGFloat fraction;
@property (strong, nonatomic) NSColor *barColor;
@end

@implementation BlueFairyMeterView

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _fraction = 0.0;
        _barColor = [NSColor systemGreenColor];
    }
    return self;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect bounds = self.bounds;
    CGFloat radius = bounds.size.height * 0.5;

    NSColor *trackColor = adaptive_color(
        [NSColor colorWithWhite:0.0 alpha:0.12],
        [NSColor colorWithWhite:1.0 alpha:0.15]
    );
    NSBezierPath *track = [NSBezierPath bezierPathWithRoundedRect:bounds xRadius:radius yRadius:radius];
    [trackColor setFill];
    [track fill];

    CGFloat clamped = fmax(0.0, fmin(1.0, self.fraction));
    if (clamped > 0.005) {
        CGFloat fillW = fmax(bounds.size.height, bounds.size.width * clamped);
        if (fillW > bounds.size.width) fillW = bounds.size.width;
        NSRect fillRect = NSMakeRect(0, 0, fillW, bounds.size.height);
        NSBezierPath *fill = [NSBezierPath bezierPathWithRoundedRect:fillRect xRadius:radius yRadius:radius];
        [self.barColor setFill];
        [fill fill];
    }
}

@end

static NSTextField *make_label(NSRect frame, NSString *text, NSFont *font, NSColor *color, NSTextAlignment align) {
    NSTextField *tf = [[NSTextField alloc] initWithFrame:frame];
    tf.stringValue = text ?: @"";
    tf.font = font;
    tf.textColor = color;
    tf.alignment = align;
    tf.bezeled = NO;
    tf.drawsBackground = NO;
    tf.editable = NO;
    tf.selectable = NO;
    tf.lineBreakMode = NSLineBreakByTruncatingTail;
    return tf;
}

// ---------------------------------------------------------------------------
// Clickable Pill Action Button (for 1-Click Switch)
// ---------------------------------------------------------------------------

@interface BlueFairyPillButton : NSButton
@property (assign, nonatomic) BOOL activeStyle;
@property (assign, nonatomic) BOOL switchingStyle;
@property (copy, nonatomic) NSString *deviceAddress;
@property (copy, nonatomic) NSString *deviceName;
@end

@implementation BlueFairyPillButton

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect b = self.bounds;
    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:b xRadius:b.size.height * 0.5 yRadius:b.size.height * 0.5];
    NSColor *fill = nil;
    NSColor *textColor = nil;

    if (self.activeStyle) {
        fill = adaptive_color(
            [NSColor colorWithSRGBRed:0.04 green:0.45 blue:0.95 alpha:0.14],
            [NSColor colorWithSRGBRed:0.20 green:0.56 blue:1.00 alpha:0.24]
        );
        textColor = adaptive_color(
            [NSColor colorWithSRGBRed:0.02 green:0.38 blue:0.86 alpha:1.0],
            [NSColor colorWithSRGBRed:0.42 green:0.74 blue:1.00 alpha:1.0]
        );
    } else if (self.switchingStyle) {
        fill = [[NSColor systemBlueColor] colorWithAlphaComponent:0.18];
        textColor = [NSColor systemBlueColor];
    } else {
        fill = adaptive_color(
            [NSColor colorWithWhite:0.0 alpha:0.08],
            [NSColor colorWithWhite:1.0 alpha:0.12]
        );
        textColor = [NSColor labelColor];
    }

    [fill setFill];
    [bg fill];

    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:10.5 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: textColor
    };
    NSSize ts = [self.title sizeWithAttributes:attrs];

    if (self.activeStyle) {
        CGFloat dotSize = 6.0;
        CGFloat gap = 4.5;
        CGFloat totalW = dotSize + gap + ts.width;
        CGFloat startX = (b.size.width - totalW) * 0.5;
        NSRect dotRect = NSMakeRect(startX, (b.size.height - dotSize) * 0.5, dotSize, dotSize);
        [[NSColor systemBlueColor] setFill];
        [[NSBezierPath bezierPathWithOvalInRect:dotRect] fill];
        NSPoint pt = NSMakePoint(startX + dotSize + gap, (b.size.height - ts.height) * 0.5 + 0.5);
        [self.title drawAtPoint:pt withAttributes:attrs];
    } else {
        NSPoint pt = NSMakePoint((b.size.width - ts.width) * 0.5, (b.size.height - ts.height) * 0.5 + 0.5);
        [self.title drawAtPoint:pt withAttributes:attrs];
    }
}

@end

// Root view that fills the popover with a clean opaque background and keeps
// the 296pt content strictly centered inside NSPopover's bounds.
@interface BlueFairyRootView : NSView
@property (weak, nonatomic) NSView *centeredContent;
@end

@implementation BlueFairyRootView

- (BOOL)isOpaque {
    return YES;
}

- (void)drawRect:(NSRect)dirtyRect {
    NSColor *bg = adaptive_color(
        [NSColor colorWithSRGBRed:0.96 green:0.96 blue:0.97 alpha:1.0],
        [NSColor colorWithSRGBRed:0.11 green:0.11 blue:0.12 alpha:1.0]
    );
    [bg setFill];
    NSRectFill(dirtyRect);
}

- (void)layout {
    [super layout];
    if (self.centeredContent) {
        NSSize cs = self.centeredContent.frame.size;
        CGFloat x = floor((self.bounds.size.width - cs.width) * 0.5);
        CGFloat y = floor((self.bounds.size.height - cs.height) * 0.5);
        self.centeredContent.frame = NSMakeRect(x, y, cs.width, cs.height);
    }
}

@end

// ---------------------------------------------------------------------------
// Adaptive Popover View Controller (Devices + Minimal Settings)
// ---------------------------------------------------------------------------

@interface BlueFairyPopoverVC : NSViewController
@property (strong, nonatomic) NSView *contentHolder;
@property (strong, nonatomic) NSView *dashboardView;
@property (strong, nonatomic) NSView *settingsView;
@property (strong, nonatomic) NSView *deviceListContainer;

// Settings controls
@property (strong, nonatomic) NSPopUpButton *quickDevicePopup;
@property (strong, nonatomic) NSSwitch *loginSwitch;
@property (strong, nonatomic) NSTextField *loginStatusLabel;
@property (strong, nonatomic) NSSegmentedControl *intervalControl;

@property (assign, nonatomic) BOOL showingSettings;
@property (assign, nonatomic) BOOL isSwitching;
@property (copy, nonatomic) NSString *switchingAddress;

@property (copy, nonatomic) void (^onSwitchDevice)(NSString *address, NSString *name);
@property (copy, nonatomic) void (^onQuickDeviceSelected)(NSString *address);
@property (copy, nonatomic) void (^onIntervalChanged)(NSTimeInterval newInterval);
@property (copy, nonatomic) void (^onQuitRequested)(void);
@property (copy, nonatomic) void (^onSizeChanged)(NSSize newSize);

- (void)renderDevices:(const BFUiDevice *)devices count:(size_t)count quickIndex:(int32_t)quickIdx;
@end

@implementation BlueFairyPopoverVC {
    BFUiDevice _lastDevices[BF_MAX_DEVICES];
    size_t _lastCount;
    int32_t _lastQuickIdx;
}

- (void)loadView {
    const CGFloat W = 296.0;
    const CGFloat H = 256.0;

    BlueFairyRootView *root = [[BlueFairyRootView alloc] initWithFrame:NSMakeRect(0, 0, W, H)];
    self.view = root;

    NSColor *textPrimary = [NSColor labelColor];
    NSColor *textSecondary = [NSColor secondaryLabelColor];
    NSColor *textMuted = [NSColor tertiaryLabelColor];
    NSFont *fontRow = [NSFont systemFontOfSize:12.0 weight:NSFontWeightRegular];

    self.contentHolder = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, W, H)];
    [root addSubview:self.contentHolder];
    root.centeredContent = self.contentHolder;

    self.dashboardView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, W, H)];
    self.settingsView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, W, 256.0)];
    self.settingsView.hidden = YES;
    [self.contentHolder addSubview:self.dashboardView];
    [self.contentHolder addSubview:self.settingsView];

    self.deviceListContainer = [[NSView alloc] initWithFrame:self.dashboardView.bounds];
    [self.dashboardView addSubview:self.deviceListContainer];

    // ==================== SETTINGS VIEW ====================
    CGFloat pad = 18.0;
    CGFloat innerW = W - pad * 2.0;

    [self.settingsView addSubview:make_label(
        NSMakeRect(pad, 224, innerW, 14),
        @"QUICK-SWITCH",
        [NSFont systemFontOfSize:10.0 weight:NSFontWeightSemibold],
        textMuted,
        NSTextAlignmentLeft
    )];

    [self.settingsView addSubview:make_label(NSMakeRect(pad, 198, 96, 16), @"Audio Device", fontRow, textSecondary, NSTextAlignmentLeft)];
    self.quickDevicePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(pad + 94, 193, innerW - 94, 24) pullsDown:NO];
    self.quickDevicePopup.controlSize = NSControlSizeSmall;
    self.quickDevicePopup.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    self.quickDevicePopup.target = self;
    self.quickDevicePopup.action = @selector(quickDeviceChanged:);
    [self.settingsView addSubview:self.quickDevicePopup];

    [self.settingsView addSubview:make_label(
        NSMakeRect(pad, 160, innerW, 14),
        @"PREFERENCES",
        [NSFont systemFontOfSize:10.0 weight:NSFontWeightSemibold],
        textMuted,
        NSTextAlignmentLeft
    )];

    [self.settingsView addSubview:make_label(NSMakeRect(pad, 132, 140, 17), @"Launch at Login", fontRow, textPrimary, NSTextAlignmentLeft)];
    self.loginSwitch = [[NSSwitch alloc] initWithFrame:NSMakeRect(W - pad - 42, 128, 42, 24)];
    self.loginSwitch.state = is_launch_at_login_enabled() ? NSControlStateValueOn : NSControlStateValueOff;
    self.loginSwitch.target = self;
    self.loginSwitch.action = @selector(toggleLaunchAtLogin:);
    [self.settingsView addSubview:self.loginSwitch];

    self.loginStatusLabel = make_label(
        NSMakeRect(pad, 114, innerW, 14),
        self.loginSwitch.state == NSControlStateValueOn ? @"Starts automatically on login" : @"Off — launch from Applications",
        [NSFont systemFontOfSize:10.5 weight:NSFontWeightRegular],
        textSecondary,
        NSTextAlignmentLeft
    );
    [self.settingsView addSubview:self.loginStatusLabel];

    [self.settingsView addSubview:make_label(NSMakeRect(pad, 76, 110, 16), @"Refresh Rate", fontRow, textPrimary, NSTextAlignmentLeft)];
    self.intervalControl = [NSSegmentedControl segmentedControlWithLabels:@[@"2s", @"5s", @"15s", @"30s"]
                                                             trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                   target:self
                                                                   action:@selector(intervalChanged:)];
    self.intervalControl.frame = NSMakeRect(W - pad - 156, 71, 156, 24);
    self.intervalControl.controlSize = NSControlSizeSmall;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    double savedInterval = [ud doubleForKey:BLUEFAIRY_DEFAULTS_INTERVAL_KEY];
    NSInteger seg = 1;
    if (savedInterval <= 2.5 && savedInterval > 0) seg = 0;
    else if (savedInterval >= 25.0) seg = 3;
    else if (savedInterval >= 10.0) seg = 2;
    self.intervalControl.selectedSegment = seg;
    [self.settingsView addSubview:self.intervalControl];

    [self.settingsView addSubview:make_label(
        NSMakeRect(pad, 16, 110, 15),
        [NSString stringWithFormat:@"BlueFairy %@", BLUEFAIRY_VERSION],
        [NSFont monospacedDigitSystemFontOfSize:11.0 weight:NSFontWeightRegular],
        textMuted,
        NSTextAlignmentLeft
    )];

    NSButton *backBtn = [[NSButton alloc] initWithFrame:NSMakeRect(W - pad - 44, 13, 44, 20)];
    backBtn.title = @"Done";
    backBtn.bordered = NO;
    backBtn.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    backBtn.contentTintColor = [NSColor systemBlueColor];
    backBtn.target = self;
    backBtn.action = @selector(showDashboard);
    [self.settingsView addSubview:backBtn];
}

- (void)applyLayoutHeight:(CGFloat)totalH {
    const CGFloat W = 296.0;
    self.contentHolder.frame = NSMakeRect(0, 0, W, totalH);
    self.dashboardView.frame = NSMakeRect(0, 0, W, totalH);
    self.settingsView.frame = NSMakeRect(0, 0, W, 256.0);
    self.deviceListContainer.frame = self.dashboardView.bounds;
    self.preferredContentSize = NSMakeSize(W, totalH);
    if (self.onSizeChanged) {
        self.onSizeChanged(NSMakeSize(W, totalH));
    }
    [self.view setNeedsLayout:YES];
    [self.view layoutSubtreeIfNeeded];
}

- (void)showDashboard {
    self.showingSettings = NO;
    self.dashboardView.hidden = NO;
    self.settingsView.hidden = YES;
    [self renderDevices:_lastDevices count:_lastCount quickIndex:_lastQuickIdx];
}

- (void)showSettings {
    self.showingSettings = YES;
    self.dashboardView.hidden = YES;
    self.settingsView.hidden = NO;
    self.loginSwitch.state = is_launch_at_login_enabled() ? NSControlStateValueOn : NSControlStateValueOff;
    [self refreshQuickDevicePopup];
    [self applyLayoutHeight:256.0];
}

- (void)refreshQuickDevicePopup {
    [self.quickDevicePopup removeAllItems];
    NSMenuItem *autoItem = [[NSMenuItem alloc] initWithTitle:@"Auto (AirPods)" action:nil keyEquivalent:@""];
    autoItem.representedObject = @"";
    [self.quickDevicePopup.menu addItem:autoItem];

    NSString *savedAddr = normalize_mac([[NSUserDefaults standardUserDefaults] stringForKey:BLUEFAIRY_DEFAULTS_QUICK_ADDR_KEY] ?: @"");
    NSInteger selectedIdx = 0;

    for (size_t i = 0; i < _lastCount; i++) {
        if (!_lastDevices[i].is_audio) continue;
        NSString *name = [NSString stringWithUTF8String:(const char *)_lastDevices[i].name] ?: @"Audio";
        NSString *addr = [NSString stringWithUTF8String:(const char *)_lastDevices[i].address] ?: @"";
        if (addr.length == 0) continue;
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:name action:nil keyEquivalent:@""];
        item.representedObject = addr;
        [self.quickDevicePopup.menu addItem:item];
        if (savedAddr.length > 0 && [normalize_mac(addr) isEqualToString:savedAddr]) {
            selectedIdx = self.quickDevicePopup.numberOfItems - 1;
        }
    }
    [self.quickDevicePopup selectItemAtIndex:selectedIdx];
}

- (void)quickDeviceChanged:(id)sender {
    (void)sender;
    NSString *addr = self.quickDevicePopup.selectedItem.representedObject ?: @"";
    [[NSUserDefaults standardUserDefaults] setObject:addr forKey:BLUEFAIRY_DEFAULTS_QUICK_ADDR_KEY];
    if (self.onQuickDeviceSelected) self.onQuickDeviceSelected(addr);
}

- (void)toggleLaunchAtLogin:(id)sender {
    (void)sender;
    BOOL enabled = (self.loginSwitch.state == NSControlStateValueOn);
    BOOL ok = set_launch_at_login_enabled(enabled);
    if (!ok) {
        self.loginSwitch.state = enabled ? NSControlStateValueOff : NSControlStateValueOn;
        enabled = !enabled;
    }
    self.loginStatusLabel.stringValue = enabled
        ? @"Starts automatically on login"
        : @"Off — launch from Applications";
}

- (void)intervalChanged:(id)sender {
    (void)sender;
    const NSTimeInterval intervals[4] = { 2.0, 5.0, 15.0, 30.0 };
    NSInteger idx = self.intervalControl.selectedSegment;
    if (idx < 0 || idx > 3) idx = 1;
    [[NSUserDefaults standardUserDefaults] setDouble:intervals[idx] forKey:BLUEFAIRY_DEFAULTS_INTERVAL_KEY];
    if (self.onIntervalChanged) self.onIntervalChanged(intervals[idx]);
}

- (void)quitClicked:(id)sender {
    (void)sender;
    if (self.onQuitRequested) self.onQuitRequested();
}

- (void)switchButtonClicked:(BlueFairyPillButton *)sender {
    if (self.onSwitchDevice && sender.deviceAddress.length > 0) {
        self.onSwitchDevice(sender.deviceAddress, sender.deviceName ?: @"Device");
    }
}

- (void)renderDevices:(const BFUiDevice *)devices count:(size_t)count quickIndex:(int32_t)quickIdx {
    _lastCount = count < BF_MAX_DEVICES ? count : BF_MAX_DEVICES;
    _lastQuickIdx = quickIdx;
    if (_lastCount > 0 && devices) {
        memcpy(_lastDevices, devices, sizeof(BFUiDevice) * _lastCount);
    }

    if (self.showingSettings) {
        [self refreshQuickDevicePopup];
        return;
    }

    for (NSView *sub in [self.deviceListContainer.subviews copy]) {
        [sub removeFromSuperview];
    }

    const CGFloat W = 296.0;
    const CGFloat pad = 18.0;
    const CGFloat innerW = W - pad * 2.0;
    const CGFloat rowH = 52.0;
    const CGFloat rowGap = 12.0;
    const CGFloat topPad = 18.0;
    const CGFloat botPad = 18.0;

    CGFloat totalH = _lastCount == 0
        ? 100.0
        : topPad + (CGFloat)_lastCount * rowH + (CGFloat)(_lastCount - 1) * rowGap + botPad;
    if (totalH > 480.0) totalH = 480.0;

    [self applyLayoutHeight:totalH];

    NSColor *textPrimary = [NSColor labelColor];
    NSColor *textSecondary = [NSColor secondaryLabelColor];
    NSColor *textMuted = [NSColor tertiaryLabelColor];
    NSFont *fontName = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
    NSFont *fontDetail = [NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightRegular];
    NSFont *fontPct = [NSFont monospacedDigitSystemFontOfSize:12.0 weight:NSFontWeightSemibold];

    if (_lastCount == 0) {
        NSTextField *empty = make_label(
            NSMakeRect(pad, (totalH - 20.0) * 0.5 + 8.0, innerW, 20.0),
            @"No Bluetooth devices detected",
            [NSFont systemFontOfSize:12.0 weight:NSFontWeightRegular],
            textSecondary,
            NSTextAlignmentCenter
        );
        [self.deviceListContainer addSubview:empty];
        return;
    }

    CGFloat y = self.deviceListContainer.bounds.size.height - topPad;
    for (size_t i = 0; i < _lastCount; i++) {
        const BFUiDevice *d = &_lastDevices[i];
        y -= rowH;
        if (y < 4.0) break;

        NSString *name = [NSString stringWithUTF8String:(const char *)d->name] ?: @"Bluetooth Device";
        NSString *addr = [NSString stringWithUTF8String:(const char *)d->address] ?: @"";
        NSString *detail = [NSString stringWithUTF8String:(const char *)d->detail_label] ?: @"";
        NSString *batLabel = [NSString stringWithUTF8String:(const char *)d->battery_label] ?: @"--";

        // Device icon
        NSImageView *iconView = [[NSImageView alloc] initWithFrame:NSMakeRect(pad, y + 26.0, 18.0, 18.0)];
        NSImage *symImg = [NSImage imageWithSystemSymbolName:symbol_for_kind((BFDeviceKind)d->kind) accessibilityDescription:name];
        if (symImg) {
            NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:13.0 weight:NSFontWeightMedium];
            iconView.image = [symImg imageWithSymbolConfiguration:cfg] ?: symImg;
        }
        iconView.contentTintColor = d->connected ? textPrimary : textMuted;
        [self.deviceListContainer addSubview:iconView];

        BOOL showSwitchBtn = (d->is_audio != 0 && addr.length > 0);
        CGFloat pillW = 60.0;
        CGFloat rightReserve = showSwitchBtn ? (pillW + 48.0) : 46.0;

        // Name
        NSTextField *nameLbl = make_label(
            NSMakeRect(pad + 24.0, y + 27.0, innerW - 24.0 - rightReserve, 17.0),
            name,
            fontName,
            d->connected ? textPrimary : textSecondary,
            NSTextAlignmentLeft
        );
        [self.deviceListContainer addSubview:nameLbl];

        // Battery % label
        CGFloat pctX = showSwitchBtn ? (W - pad - pillW - 46.0) : (W - pad - 44.0);
        NSTextField *pctLbl = make_label(
            NSMakeRect(pctX, y + 27.0, 40.0, 17.0),
            batLabel,
            fontPct,
            d->connected ? textPrimary : textMuted,
            NSTextAlignmentRight
        );
        [self.deviceListContainer addSubview:pctLbl];

        // 1-click Switch/Active pill inside the menu for audio devices
        if (showSwitchBtn) {
            BlueFairyPillButton *btn = [[BlueFairyPillButton alloc] initWithFrame:NSMakeRect(W - pad - pillW, y + 26.0, pillW, 19.0)];
            btn.bordered = NO;
            btn.deviceAddress = addr;
            btn.deviceName = name;
            btn.target = self;
            btn.action = @selector(switchButtonClicked:);

            BOOL thisSwitching = self.isSwitching && [normalize_mac(self.switchingAddress) isEqualToString:normalize_mac(addr)];
            if (thisSwitching) {
                btn.title = @"...";
                btn.activeStyle = NO;
                btn.switchingStyle = YES;
            } else if (d->is_active_output) {
                btn.title = @"Active";
                btn.activeStyle = YES;
                btn.switchingStyle = NO;
            } else if (d->connected) {
                btn.title = @"Route";
                btn.activeStyle = NO;
                btn.switchingStyle = NO;
            } else {
                btn.title = @"Switch";
                btn.activeStyle = NO;
                btn.switchingStyle = NO;
            }
            [self.deviceListContainer addSubview:btn];
        }

        // Thin rounded battery meter (Telemetry style)
        BlueFairyMeterView *bar = [[BlueFairyMeterView alloc] initWithFrame:NSMakeRect(pad + 24.0, y + 17.0, innerW - 24.0, 5.0)];
        bar.fraction = (d->battery_percent >= 0) ? ((CGFloat)d->battery_percent / 100.0) : 0.0;
        bar.barColor = d->connected ? color_for_battery_level((BFBatteryLevel)d->battery_level) : textMuted;
        [self.deviceListContainer addSubview:bar];

        // Detail subtitle (e.g. "L 73% · R 74% · Case 79%" or "Mouse")
        NSTextField *detLbl = make_label(
            NSMakeRect(pad + 24.0, y + 1.0, innerW - 24.0, 14.0),
            detail,
            fontDetail,
            textSecondary,
            NSTextAlignmentLeft
        );
        [self.deviceListContainer addSubview:detLbl];

        y -= rowGap;
    }
}

@end

// ---------------------------------------------------------------------------
// App Delegate (Single Menu Bar Item, Event Listeners, Popover Lifecycle)
// ---------------------------------------------------------------------------

@interface BlueFairyAppDelegate : NSObject <NSApplicationDelegate, NSPopoverDelegate>
@property (strong, nonatomic) NSStatusItem *mainStatusItem;
@property (strong, nonatomic) NSPopover *popover;
@property (strong, nonatomic) BlueFairyPopoverVC *popoverVC;
@property (strong, nonatomic) NSTimer *pollTimer;
@property (strong, nonatomic) id globalEventMonitor;
@property (assign, nonatomic) NSTimeInterval refreshInterval;
@property (assign, nonatomic) BOOL isSwitching;
@property (copy, nonatomic) NSString *quickTargetAddr;
@property (copy, nonatomic) NSString *quickTargetName;
@property (assign, nonatomic) BOOL quickTargetActive;
@property (strong, nonatomic) id btConnectNotification;
- (void)refreshNow;
@end

static void power_source_callback(void *context) {
    BlueFairyAppDelegate *delegate = (__bridge BlueFairyAppDelegate *)context;
    dispatch_async(dispatch_get_main_queue(), ^{
        [delegate refreshNow];
    });
}

@implementation BlueFairyAppDelegate {
    CFRunLoopSourceRef _psRunLoopSource;
    BFUiDevice _devices[BF_MAX_DEVICES];
    size_t _deviceCount;
    int32_t _quickIndex;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    double saved = [ud doubleForKey:BLUEFAIRY_DEFAULTS_INTERVAL_KEY];
    self.refreshInterval = (saved >= 2.0 && saved <= 30.0) ? saved : 5.0;

    // Single minimal menu bar status item (white circle with 3 transparent triangle dots)
    self.mainStatusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
    NSStatusBarButton *mainBtn = self.mainStatusItem.button;
    mainBtn.image = make_bluefairy_icon(NSMakeSize(16.0, 16.0));
    mainBtn.imagePosition = NSImageOnly;
    mainBtn.toolTip = @"BlueFairy";
    mainBtn.target = self;
    mainBtn.action = @selector(mainStatusClicked:);
    [mainBtn sendActionOn:(NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp)];

    // Popover
    self.popoverVC = [[BlueFairyPopoverVC alloc] init];
    __weak typeof(self) weakSelf = self;
    self.popoverVC.onSwitchDevice = ^(NSString *address, NSString *name) {
        [weakSelf triggerSwitchForAddress:address name:name];
    };
    self.popoverVC.onQuickDeviceSelected = ^(NSString *address) {
        (void)address;
        [weakSelf refreshNow];
    };
    self.popoverVC.onIntervalChanged = ^(NSTimeInterval newInterval) {
        weakSelf.refreshInterval = newInterval;
        [weakSelf restartTimer];
    };
    self.popoverVC.onQuitRequested = ^{
        [NSApp terminate:nil];
    };
    self.popoverVC.onSizeChanged = ^(NSSize newSize) {
        weakSelf.popover.contentSize = newSize;
    };

    self.popover = [[NSPopover alloc] init];
    self.popover.contentViewController = self.popoverVC;
    self.popover.behavior = NSPopoverBehaviorTransient;
    self.popover.animates = YES;
    self.popover.delegate = self;

    // Event-driven Bluetooth & IOKit power source notifications
    self.btConnectNotification = [IOBluetoothDevice registerForConnectNotifications:self selector:@selector(bluetoothConnected:device:)];
    _psRunLoopSource = IOPSNotificationCreateRunLoopSource(power_source_callback, (__bridge void *)self);
    if (_psRunLoopSource) {
        CFRunLoopAddSource(CFRunLoopGetMain(), _psRunLoopSource, kCFRunLoopDefaultMode);
    }

    [self refreshNow];
    [self restartTimer];
}

- (void)bluetoothConnected:(IOBluetoothUserNotification *)note device:(IOBluetoothDevice *)device {
    (void)note;
    [device registerForDisconnectNotification:self selector:@selector(bluetoothDisconnected:device:)];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self refreshNow];
    });
}

- (void)bluetoothDisconnected:(IOBluetoothUserNotification *)note device:(IOBluetoothDevice *)device {
    (void)note;
    (void)device;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self refreshNow];
    });
}

- (void)restartTimer {
    [self.pollTimer invalidate];
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:self.refreshInterval
                                                      target:self
                                                    selector:@selector(refreshNow)
                                                    userInfo:nil
                                                     repeats:YES];
    self.pollTimer.tolerance = self.refreshInterval * 0.25;
}

- (void)refreshNow {
    BFRawBtDevice rawBt[BF_MAX_DEVICES];
    BFRawPowerAccessory rawAcc[BF_MAX_DEVICES];

    size_t btCount = read_raw_bluetooth_devices(rawBt, BF_MAX_DEVICES);
    size_t accCount = read_raw_power_accessories(rawAcc, BF_MAX_DEVICES);

    NSString *prefAddr = [[NSUserDefaults standardUserDefaults] stringForKey:BLUEFAIRY_DEFAULTS_QUICK_ADDR_KEY] ?: @"";
    int32_t quickIdx = -1;
    size_t outCount = bluefairy_process_devices(
        rawBt,
        btCount,
        rawAcc,
        accCount,
        [prefAddr UTF8String],
        _devices,
        BF_MAX_DEVICES,
        &quickIdx
    );

    _deviceCount = outCount;
    _quickIndex = quickIdx;

    if (quickIdx >= 0 && (size_t)quickIdx < outCount) {
        const BFUiDevice *q = &_devices[quickIdx];
        self.quickTargetAddr = [NSString stringWithUTF8String:(const char *)q->address] ?: @"";
        self.quickTargetName = [NSString stringWithUTF8String:(const char *)q->name] ?: @"AirPods";
        self.quickTargetActive = (q->is_active_output != 0);
    } else {
        self.quickTargetAddr = @"";
        self.quickTargetName = @"AirPods";
        self.quickTargetActive = NO;
    }

    // Switch menu bar icon to doughnut ring if any connected device is below 10%
    BOOL lowBat = has_critical_low_battery(_devices, _deviceCount);
    if (self.mainStatusItem.button) {
        self.mainStatusItem.button.image = lowBat
            ? make_bluefairy_low_battery_icon(NSMakeSize(16.0, 16.0))
            : make_bluefairy_icon(NSMakeSize(16.0, 16.0));
        self.mainStatusItem.button.toolTip = lowBat ? @"BlueFairy — Low battery (<10%)" : @"BlueFairy";
    }

    if (self.popover.isShown) {
        [self.popoverVC renderDevices:_devices count:_deviceCount quickIndex:_quickIndex];
    }
}

- (void)triggerSwitchForAddress:(NSString *)address name:(NSString *)name {
    if (self.isSwitching || address.length == 0) return;
    self.isSwitching = YES;
    self.popoverVC.isSwitching = YES;
    self.popoverVC.switchingAddress = address;
    // Switch menu bar icon to doughnut ring if any connected device is below 10%
    BOOL lowBat = has_critical_low_battery(_devices, _deviceCount);
    if (self.mainStatusItem.button) {
        self.mainStatusItem.button.image = lowBat
            ? make_bluefairy_low_battery_icon(NSMakeSize(16.0, 16.0))
            : make_bluefairy_icon(NSMakeSize(16.0, 16.0));
        self.mainStatusItem.button.toolTip = lowBat ? @"BlueFairy — Low battery (<10%)" : @"BlueFairy";
    }

    if (self.popover.isShown) {
        [self.popoverVC renderDevices:_devices count:_deviceCount quickIndex:_quickIndex];
    }

    __weak typeof(self) weakSelf = self;
    toggle_or_switch_device(address, name, ^(BOOL ok, NSString *statusText) {
        (void)ok;
        (void)statusText;
        weakSelf.isSwitching = NO;
        weakSelf.popoverVC.isSwitching = NO;
        weakSelf.popoverVC.switchingAddress = nil;
        [weakSelf refreshNow];
    });
}

- (void)showContextMenu {
    [self closePopover];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"BlueFairy"];
    if (self.quickTargetAddr.length > 0) {
        NSString *actionTitle = self.quickTargetActive
            ? [NSString stringWithFormat:@"Disconnect %@", self.quickTargetName]
            : [NSString stringWithFormat:@"Switch %@ to Mac", self.quickTargetName];
        NSMenuItem *sw = [[NSMenuItem alloc] initWithTitle:actionTitle action:@selector(menuQuickSwitch:) keyEquivalent:@""];
        sw.target = self;
        [menu addItem:sw];
        [menu addItem:[NSMenuItem separatorItem]];
    }
    NSMenuItem *settingsItem = [[NSMenuItem alloc] initWithTitle:@"Settings…" action:@selector(openSettingsFromMenu:) keyEquivalent:@""];
    settingsItem.target = self;
    [menu addItem:settingsItem];

    NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"Quit BlueFairy" action:@selector(terminate:) keyEquivalent:@"q"];
    quit.target = NSApp;
    [menu addItem:quit];

    [menu popUpMenuPositioningItem:nil
                        atLocation:NSMakePoint(0, self.mainStatusItem.button.bounds.size.height + 4.0)
                            inView:self.mainStatusItem.button];
}

- (void)menuQuickSwitch:(id)sender {
    (void)sender;
    [self triggerSwitchForAddress:self.quickTargetAddr name:self.quickTargetName];
}

- (void)openSettingsFromMenu:(id)sender {
    (void)sender;
    [self.popoverVC showSettings];
    [self openPopover];
}

- (void)openPopover {
    if (!self.mainStatusItem.button) return;
    [self refreshNow];
    if (!self.popoverVC.showingSettings) {
        [self.popoverVC renderDevices:_devices count:_deviceCount quickIndex:_quickIndex];
    }
    [NSApp activateIgnoringOtherApps:YES];
    [self.popover showRelativeToRect:self.mainStatusItem.button.bounds
                              ofView:self.mainStatusItem.button
                       preferredEdge:NSRectEdgeMinY];
    [self startOutsideClickMonitor];
}

- (void)closePopover {
    [self.popover performClose:nil];
    if (self.globalEventMonitor) {
        [NSEvent removeMonitor:self.globalEventMonitor];
        self.globalEventMonitor = nil;
    }
}

- (void)popoverDidClose:(NSNotification *)notification {
    (void)notification;
    if (self.globalEventMonitor) {
        [NSEvent removeMonitor:self.globalEventMonitor];
        self.globalEventMonitor = nil;
    }
}

- (void)startOutsideClickMonitor {
    if (self.globalEventMonitor) return;
    __weak typeof(self) weakSelf = self;
    self.globalEventMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown)
                                                                     handler:^(NSEvent *event) {
        (void)event;
        if (weakSelf.popover.isShown) {
            [weakSelf closePopover];
        }
    }];
}

- (void)mainStatusClicked:(id)sender {
    (void)sender;
    NSEvent *event = [NSApp currentEvent];
    if (event.type == NSEventTypeRightMouseUp || (event.modifierFlags & NSEventModifierFlagControl)) {
        [self showContextMenu];
        return;
    }

    if (self.popover.isShown) {
        [self closePopover];
    } else {
        [self.popoverVC showDashboard];
        [self openPopover];
    }
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    if (_psRunLoopSource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), _psRunLoopSource, kCFRunLoopDefaultMode);
        CFRelease(_psRunLoopSource);
        _psRunLoopSource = NULL;
    }
}

@end

// Entry point called by Rust main.rs
int32_t bluefairy_run_app(void) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        BlueFairyAppDelegate *delegate = [[BlueFairyAppDelegate alloc] init];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
