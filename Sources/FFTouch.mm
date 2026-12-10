#import "FFTouch.h"
#include <mach/mach_time.h>

// Private HID APIs (available on iOS via IOKit)
extern "C" {
    typedef void *IOHIDEventRef;
    IOHIDEventRef IOHIDEventCreateDigitizerEvent(
        void *alloc, uint64_t ts, uint32_t type, uint32_t index,
        uint32_t mask, uint32_t btnMask,
        float x, float y, float z,
        float tipPressure, float barrelPressure, unsigned char touch);
    IOHIDEventRef IOHIDEventCreateDigitizerFingerEventWithQuality(
        void *alloc, uint64_t ts, uint32_t index, uint32_t mask,
        float x, float y, float z, float tipPressure,
        float twist, float twistAlt, float majorR, float minorR,
        float quality, float qualityAlt,
        unsigned char touch, unsigned char identity);
    void IOHIDEventSetIntegerValue(IOHIDEventRef e, uint32_t f, int v);
    void IOHIDEventAppendEvent(IOHIDEventRef parent, IOHIDEventRef child);
    void IOHIDEventSetSenderID(IOHIDEventRef e, uint64_t sid);
    void CFRelease(CFTypeRef cf);
    
    // GSEvent (GraphicsServices) — alternative touch injection
    void GSEventPushRunLoopMode(CFStringRef mode);
}

@implementation FFTouch

+ (instancetype)shared {
    static FFTouch *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [self new]; });
    return inst;
}

- (void)injectAt:(CGPoint)pt phase:(int)phase {
    // phase: 0=began, 1=moved, 2=ended
    uint64_t ts = mach_absolute_time();
    CGSize scr = [UIScreen mainScreen].bounds.size;
    float nx = pt.x / scr.width;
    float ny = pt.y / scr.height;
    
    uint32_t mask = (phase == 2) ? 0 : 1;
    
    IOHIDEventRef finger = IOHIDEventCreateDigitizerFingerEventWithQuality(
        NULL, ts, 0, mask, nx, ny, 0, 0, 0, 0, 0, 0, 1, 1,
        phase != 2, 1);
    if (!finger) return;
    
    IOHIDEventRef digitizer = IOHIDEventCreateDigitizerEvent(
        NULL, ts, 0, 0, mask, 0, nx, ny, 0, 0, 0, phase != 2);
    if (digitizer) {
        IOHIDEventAppendEvent(digitizer, finger);
        // Push to event system
        // Actual delivery depends on jailbreak environment
        CFRelease(digitizer);
    }
    CFRelease(finger);
}

- (void)tapAt:(CGPoint)pt {
    [self injectAt:pt phase:0];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.01 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self injectAt:pt phase:2];
    });
}

- (void)moveTo:(CGPoint)pt {
    [self injectAt:pt phase:1];
}

@end
