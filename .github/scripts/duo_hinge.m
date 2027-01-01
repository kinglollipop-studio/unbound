// Runs inside an iPhone Duo simulator and moves its hinge with the same
// vendor-defined HID event Xcode's Device Hub sends. Test-only simulator helper.
// Hinge dispatch and sweep adapted from the MIT-licensed duoctl helper:
// https://github.com/skarol/duoctl/blob/c6ff3e961a9858fb061907448e702d7d1617dc4a/skills/duoctl/scripts/duoctl-helper.m
// See duo_hinge.LICENSE for the original notice. No duoctl binary is run.
#import <Foundation/Foundation.h>
#import <mach/mach_time.h>
#import <stdio.h>
#import <stdlib.h>
#import <unistd.h>

typedef struct __IOHIDEvent *IOHIDEventRef;
typedef struct __IOHIDEventSystemClient *IOHIDEventSystemClientRef;

extern IOHIDEventSystemClientRef IOHIDEventSystemClientCreateWithType(CFAllocatorRef, int, CFDictionaryRef);
extern void IOHIDEventSystemClientDispatchEvent(IOHIDEventSystemClientRef, IOHIDEventRef);
extern CFDataRef IOCFSerialize(CFTypeRef, CFOptionFlags);
extern IOHIDEventRef IOHIDEventCreateVendorDefinedEvent(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t,
                                                        const uint8_t *, CFIndex, uint32_t);

static void sendHinge(IOHIDEventSystemClientRef client, double degrees) {
    NSArray *providers = @[ @"com.apple.Virtualization.VirtualMachines", @"com.apple.Virtualization" ];
    for (NSString *provider in providers) {
        NSDictionary *payload = @{
            @"provider": provider,
            @"source": @"hinge-slider-control",
            @"type": @"range",
            @"value": @(degrees),
        };
        NSData *data = CFBridgingRelease(IOCFSerialize((__bridge CFTypeRef)payload, 1));
        IOHIDEventRef event = IOHIDEventCreateVendorDefinedEvent(NULL, mach_absolute_time(), 0xFF61, 0x5B, 0,
                                                                 data.bytes, (CFIndex)data.length, 0);
        if (event) {
            IOHIDEventSystemClientDispatchEvent(client, event);
            CFRelease(event);
        }
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        double target = argc > 1 ? atof(argv[1]) : 180.0;
        double start = argc > 2 ? atof(argv[2]) : 0.0;
        double seconds = argc > 3 ? atof(argv[3]) : 0.6;
        if (target < 0) target = 0;
        if (target > 180) target = 180;
        if (start < 0) start = 0;
        if (start > 180) start = 180;
        if (seconds < 0.4) seconds = 0.4;
        IOHIDEventSystemClientRef client = IOHIDEventSystemClientCreateWithType(NULL, 4, NULL);
        if (!client) {
            fprintf(stderr, "Could not create a HID event system client\n");
            return 1;
        }
        int steps = (int)(seconds * 60.0);
        if (steps < 1) steps = 1;
        for (int step = 1; step <= steps; step++) {
            double t = (double)step / steps;
            double eased = t * t * (3 - 2 * t);
            sendHinge(client, start + (target - start) * eased);
            if (step < steps) usleep(1000000 / 60);
        }
        usleep(150000);
        CFRelease(client);
        return 0;
    }
}
